#!/usr/bin/env bash
set -euo pipefail

if [[ "${DEBUG_SCRIPT:-}" == [Tt][Rr][Uu][Ee] ]]; then
  set -x
fi

export LC_ALL=C

# renovate: datasource=docker depName=ghcr.io/sigstore/cosign/cosign versioning=docker
COSIGN_IMAGE_VERSION=v3.1.7@sha256:14c59b6bf8c81a92558aef3628978860e0ca4997797cff8d1bb363d61266134d

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

RELEASE_REPOSITORY=${RELEASE_REPOSITORY:-busybeaver-homelab/services}
RELEASE_TARGET=${RELEASE_TARGET:-homelab}
[[ "${RELEASE_REPOSITORY}" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] ||
  die "Invalid release repository: ${RELEASE_REPOSITORY}"
[[ "${RELEASE_TARGET}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid release target: ${RELEASE_TARGET}"
release_url="https://github.com/${RELEASE_REPOSITORY}/releases"
compose_file="docker-compose.${RELEASE_TARGET}.yaml"

CDPATH='' cd -P -- "${CHECKOUT_DIRECTORY:-.}"
PUBLIC_KEY_DIRECTORY=${PUBLIC_KEY_DIRECTORY:-${PWD}/public_key}
[[ -s "${PUBLIC_KEY_DIRECTORY}/cosign.pub" ]] || die "public key not found or empty: ${PUBLIC_KEY_DIRECTORY}/cosign.pub"
PUBLIC_KEY_DIRECTORY=$(CDPATH='' cd -- "${PUBLIC_KEY_DIRECTORY}" && pwd -P)

marker=.deployed-release
if [[ "${RELEASE_REPOSITORY}/${RELEASE_TARGET}" != busybeaver-homelab/services/homelab ]]; then
  marker=".deployed-releases/${RELEASE_REPOSITORY}/${RELEASE_TARGET}"
fi
for file in "${marker}" "${compose_file}" "${compose_file}.previous"; do
  [[ ! -L "${file}" && (! -e "${file}" || -f "${file}") ]] || die "Expected a regular file: ${file}"
done

lock=.compose-deploy-lock
mkdir -- "${lock}" || die "Cannot acquire deployment lock: ${PWD}/${lock}"
stage=
cleanup() {
  local status=$? restore_failed=0
  if [[ -n "${stage}" ]]; then
    # The candidate was published, but Compose did not finish and commit the release marker.
    if [[ -f "${stage}/next-release" && ! -f "${stage}/${compose_file}" ]]; then
      if [[ -f "${stage}/previous" ]]; then
        mv -f -- "${stage}/previous" "${compose_file}" || restore_failed=1
      else
        rm -f -- "${compose_file}" || restore_failed=1
      fi
      if ((restore_failed)); then
        printf 'Could not restore the Compose file. Inspect %s before removing %s\n' "${stage}" "${lock}" >&2
        return 1
      fi
      printf 'Restored Compose configuration on disk. Check the stack for partial changes.\n' >&2
    fi
    rm -rf -- "${stage}"
  fi
  rmdir -- "${lock}"
  return "${status}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

download() {
  curl -q --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 10 --max-time 60 --retry 2 "$@"
}

latest_url=$(download --head --output /dev/null --write-out '%{url_effective}' "${release_url}/latest")
tag=${latest_url##*/}
tag_pattern='^v[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]+$'
[[ "${tag}" =~ ${tag_pattern} && "${latest_url}" == "${release_url}/tag/${tag}" ]] ||
  die "invalid release tag or URL: ${latest_url}"

prior_marker=${marker}
if [[ "${marker}" != .deployed-release && ! -e "${marker}" && -f "${compose_file}" && -f .deployed-release ]]; then
  # A legacy checkout had one unscoped marker. Keep it as a rollback floor
  # until the first successful deployment records this repository and target.
  [[ ! -L .deployed-release ]] || die "Expected a regular file: .deployed-release"
  prior_marker=.deployed-release
fi
if [[ -f "${prior_marker}" ]]; then
  deployed_tag=$(<"${prior_marker}")
  [[ "${deployed_tag}" =~ ${tag_pattern} ]] || die "Invalid deployment marker: ${prior_marker}"
  if [[ "${prior_marker}" == "${marker}" && "${deployed_tag}" == "${tag}" && -s "${compose_file}" ]]; then
    printf 'Release %s is already deployed\n' "${tag}"
    exit 0
  fi
  newest=$(printf '%s\n' "${deployed_tag}" "${tag}" | sort -V | tail -n 1)
  [[ "${newest}" == "${tag}" ]] || die "Release ${tag} is older than the deployed release ${deployed_tag}"
fi

TRUSTED_ROOT_DIRECTORY=${TRUSTED_ROOT_DIRECTORY:-${PWD}/.sigstore-trust}
[[ "${TRUSTED_ROOT_DIRECTORY}" = /* ]] || TRUSTED_ROOT_DIRECTORY="${PWD}/${TRUSTED_ROOT_DIRECTORY}"
trusted_root="${TRUSTED_ROOT_DIRECTORY}/trusted_root.json"
[[ -s "${trusted_root}" ]] ||
  die "Sigstore trusted root not found or empty: ${trusted_root}. Run refresh_sigstore_trusted_root.sh first."

if command -v docker-compose >/dev/null; then
  compose=(docker-compose)
elif docker compose version >/dev/null 2>&1; then
  compose=(docker compose)
else
  die "Docker Compose is required (docker-compose or docker compose)"
fi

stage=$(mktemp -d "${PWD}/.compose-release.XXXXXXXX")
printf 'Downloading release %s of %s\n' "${tag}" "${RELEASE_REPOSITORY}"
for asset in SHA256SUMS SHA256SUMS.sigstore.json RELEASE "${compose_file}"; do
  download --output "${stage}/${asset}" "${release_url}/download/${tag}/${asset}"
done

# Cosign runs as an unprivileged user. Mount individual public inputs so the
# staging directory can stay private, and use one trust snapshot throughout.
cp -- "${PUBLIC_KEY_DIRECTORY}/cosign.pub" "${stage}/cosign.pub"
cp -- "${trusted_root}" "${stage}/trusted_root.json"
chmod 0644 "${stage}/"{cosign.pub,trusted_root.json,SHA256SUMS,SHA256SUMS.sigstore.json}
cosign=(docker run --rm --security-opt=no-new-privileges --cap-drop all
  --volume "${stage}/cosign.pub:/cosign.pub:ro"
  --volume "${stage}/trusted_root.json:/trusted_root.json:ro")
cosign_image="ghcr.io/sigstore/cosign/cosign@${COSIGN_IMAGE_VERSION#*@}"
verify_options=(--offline --key /cosign.pub --trusted-root /trusted_root.json)
image_network=${COSIGN_IMAGE_NETWORK:-bridge}
"${cosign[@]}" --network none \
  --volume "${stage}/SHA256SUMS:/SHA256SUMS:ro" \
  --volume "${stage}/SHA256SUMS.sigstore.json:/SHA256SUMS.sigstore.json:ro" \
  "${cosign_image}" verify-blob "${verify_options[@]}" --bundle /SHA256SUMS.sigstore.json /SHA256SUMS

# Select exactly one checksum per required asset, then verify the signed tag binding.
awk -v compose="${compose_file}" '
  length($1) == 64 && $1 ~ /^[0-9a-f]+$/ && $0 == ($1 "  " $2) {
    if ($2 == "RELEASE") { release++; print }
    if ($2 == compose) { compose_file++; print }
  }
  END { if (release != 1 || compose_file != 1) exit 1 }
' "${stage}/SHA256SUMS" >"${stage}/required-checksums" ||
  die "SHA256SUMS does not list RELEASE and ${compose_file} exactly once"
(cd -- "${stage}" && sha256sum -c required-checksums)
printf '%s\n' "${tag}" | cmp -s - "${stage}/RELEASE" || die "RELEASE does not match the tag ${tag}"

images=$("${compose[@]}" --project-directory "${PWD}" --file "${stage}/${compose_file}" config --images)
image_pattern='^([^@]+)@sha256:[0-9a-f]{64}$'
printf '%s\n' "${images}" | sort -u >"${stage}/images"
while IFS= read -r image; do
  case "${image}" in
  ghcr.io/busybeaver/homelab-packages/*)
    [[ "${image}" =~ ${image_pattern} ]] || die "A digest is required for HomeLab image: ${image}"
    name=${BASH_REMATCH[1]}
    reference="${name%:*}@${image##*@}"
    printf 'Verifying image %s\n' "${reference}"
    "${cosign[@]}" --network "${image_network}" "${cosign_image}" verify "${verify_options[@]}" \
      --annotations repo=busybeaver/homelab-packages --output text "${reference}"
    docker manifest inspect "${reference}" >/dev/null
    ;;
  esac
done <"${stage}/images"

mkdir -p -- "$(dirname -- "${marker}")"
if [[ -f "${compose_file}" ]]; then
  cp -p -- "${compose_file}" "${stage}/previous"
fi
printf '%s\n' "${tag}" >"${stage}/next-release"
mv -f -- "${stage}/${compose_file}" "${compose_file}"
"${compose[@]}" --file "${compose_file}" up --no-color --detach --remove-orphans
if [[ -f "${stage}/previous" ]]; then
  cp -p -- "${stage}/previous" "${stage}/backup"
  mv -f -- "${stage}/backup" "${compose_file}.previous"
fi
mv -f -- "${stage}/next-release" "${marker}"

printf 'Deployed release %s\n' "${tag}"
if [[ "${SHOW_COMPOSE_LOGS:-}" == TRUE ]]; then
  "${compose[@]}" --file "${compose_file}" logs --no-color --tail=25 ||
    printf 'Could not read Compose logs\n' >&2
fi
