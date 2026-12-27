#!/usr/bin/env bash
# Tests scripts/download_docker_compose.sh with stubbed curl, docker and Docker Compose.
set -euo pipefail

script="$(cd "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/scripts/download_docker_compose.sh"
work="$(mktemp -d)"
work="$(cd -- "${work}" && pwd -P)"
trap 'rm -rf -- "${work}"' EXIT
tests=0
failures=0

# usage: assert <name> <condition...>
assert() {
  local name="$1"
  shift
  tests=$((tests + 1))
  if "$@"; then
    echo "ok   ${name}"
  else
    failures=$((failures + 1))
    echo "FAIL ${name}"
    [[ ! -s "${work}/log" ]] || while IFS= read -r line; do echo "    ${line}"; done <"${work}/log"
  fi
}

# --- stubs ---
mkdir -p "${work}/bin"
# curl: resolves releases/latest to STUB_LATEST_TAG and serves assets from ${work}/server/<tag>/
cat >"${work}/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" write="" url=""
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    -o | --output) out="$2"; shift 2 ;;
    -w | --write-out) write="$2"; shift 2 ;;
    --proto | --proto-redir | --connect-timeout | --max-time | --retry) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "curl ${url}" >>"${STUB_CALLS}"
if [[ "${url}" == */releases/latest ]]; then
  [[ "${write}" == "%{url_effective}" ]] && printf '%s' "${url%/latest}/tag/${STUB_LATEST_TAG}"
  exit 0
fi
file="${STUB_SERVER}/${url#*/releases/download/}"
[[ -f "${file}" ]] || exit 22
cp "${file}" "${out}"
EOF
# docker: Cosign and manifest inspection
cat >"${work}/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"${STUB_CALLS}"
case " $* " in
  *" verify-blob "*) exit "${STUB_BLOB_STATUS:-0}" ;;
  *" verify "*) exit "${STUB_IMAGE_STATUS:-0}" ;;
  *" manifest inspect "*) exit 0 ;;
esac
EOF
cat >"${work}/bin/docker-compose" <<'EOF'
#!/usr/bin/env bash
echo "docker-compose $*" >>"${STUB_CALLS}"
case " $* " in
  *" config --images "*)
    [[ "${STUB_CONFIG_STATUS:-0}" == 0 ]] || exit "${STUB_CONFIG_STATUS}"
    while [[ "$1" != --file ]]; do shift; done
    awk '$1 == "image:" {print $2}' "$2"
    ;;
  *" up "*) exit "${STUB_UP_STATUS:-0}" ;;
esac
EOF
chmod +x "${work}/bin/"*

# usage: release <tag> ; publishes a consistent release of target homelab under ${work}/server/<tag>/
release() {
  local dir="${work}/server/$1"
  mkdir -p "${dir}"
  printf '%s\n' "$1" >"${dir}/RELEASE"
  printf 'services:\n  own:\n    image: ghcr.io/busybeaver/homelab-packages/node-red:latest@sha256:%064d\n  other:\n    image: docker.io/library/postgres:18@sha256:%064d\n' 1 2 >"${dir}/docker-compose.homelab.yaml"
  cat >>"${dir}/docker-compose.homelab.yaml" <<'YAML'
  own_duplicate:
    image: ghcr.io/busybeaver/homelab-packages/node-red@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  own_digest:
    image: ghcr.io/busybeaver/homelab-packages/node-red@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
YAML
  printf '# release %s\n' "$1" >>"${dir}/docker-compose.homelab.yaml"
  printf 'services: {}\n' >"${dir}/docker-compose.cloud-a.yaml"
  (cd "${dir}" && sha256sum RELEASE docker-compose.cloud-a.yaml docker-compose.homelab.yaml >SHA256SUMS)
  printf '{}\n' >"${dir}/SHA256SUMS.sigstore.json"
}

# usage: deploy_dir ; fresh deployment directory with a public key and a running v2026.01.01-1 stack
deploy_dir() {
  rm -rf -- "${work}/deploy" "${work}/server" "${work}/calls"
  mkdir -p "${work}/deploy/public_key" "${work}/deploy/.sigstore-trust"
  printf '{}\n' >"${work}/deploy/.sigstore-trust/trusted_root.json"
  printf 'PUBLIC KEY\n' >"${work}/deploy/public_key/cosign.pub"
  printf 'services: {}\n# release v2026.01.01-1\n' >"${work}/deploy/docker-compose.homelab.yaml"
  printf 'v2026.01.01-1\n' >"${work}/deploy/.deployed-release"
  : >"${work}/calls"
}

# usage: run_script [VAR=value...] ; sets $status
run_script() {
  status=0
  env "$@" PATH="${work}/bin:${PATH}" STUB_CALLS="${work}/calls" STUB_SERVER="${work}/server" \
    CHECKOUT_DIRECTORY="${work}/deploy" bash "${script}" >"${work}/log" 2>&1 || status=$?
}
called() { grep -qF -- "$1" "${work}/calls"; }
deployed() { grep -qx "# release $1" "${work}/deploy/docker-compose.homelab.yaml" && grep -qx "$1" "${work}/deploy/.deployed-release"; }
# the running stack stays untouched and nothing is started
unchanged() { [[ "${status}" -ne 0 ]] && deployed v2026.01.01-1 && ! called " up --no-color" && clean; }
failed_with() { unchanged && grep -qF -- "$1" "${work}/log"; }

clean() (
  shopt -s nullglob
  local stage=("${work}/deploy/".compose-release.*)
  [[ ! -e "${work}/deploy/.compose-deploy-lock" && ${#stage[@]} == 0 ]]
)

# --- tests ---
deploy_dir
release v2026.01.02-1
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "deploys the latest release" [ "${status}" -eq 0 ]
assert "replaces the compose file and records the release" deployed v2026.01.02-1
assert "keeps the previous compose file" grep -qx "# release v2026.01.01-1" "${work}/deploy/docker-compose.homelab.yaml.previous"
assert "resolves the release from busybeaver-homelab/services" called "curl https://github.com/busybeaver-homelab/services/releases/latest"
assert "downloads the target from the resolved tag" called "curl https://github.com/busybeaver-homelab/services/releases/download/v2026.01.02-1/docker-compose.homelab.yaml"
assert "verifies the SHA256SUMS bundle with the local key and trusted root" called "verify-blob --offline --key /cosign.pub --trusted-root /trusted_root.json --bundle /SHA256SUMS.sigstore.json /SHA256SUMS"
assert "disables networking for bundle verification" called "--network none --volume ${work}/deploy/.compose-release."
assert "mounts the root read-only" called "/trusted_root.json:/trusted_root.json:ro"
assert "mounts the local public key read-only" called "/cosign.pub:/cosign.pub:ro"
assert "mounts the local trusted root read-only for image verification" called "/trusted_root.json:/trusted_root.json:ro --network bridge ghcr.io/sigstore/cosign/cosign@sha256:"
assert "verifies own images with the local root and repository annotation" called "verify --offline --key /cosign.pub --trusted-root /trusted_root.json --annotations repo=busybeaver/homelab-packages --output text ghcr.io/busybeaver/homelab-packages/node-red"
assert "checks a tagged digest using the digest alone" called "docker manifest inspect ghcr.io/busybeaver/homelab-packages/node-red@sha256:$(printf '%064d' 1)"
assert "inspects each repeated image reference only once" test "$(grep -cF "manifest inspect ghcr.io/busybeaver/homelab-packages/node-red@sha256:bbbb" "${work}/calls")" -eq 1
assert "checks a digest-only reference as specified" called "docker manifest inspect ghcr.io/busybeaver/homelab-packages/node-red@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
assert "does not inspect the original tagged digest" bash -c "! grep -qF 'docker manifest inspect ghcr.io/busybeaver/homelab-packages/node-red:latest@' '${work}/calls'"
assert "does not verify foreign images" bash -c "! grep -F 'verify --offline --key' '${work}/calls' | grep -qF 'postgres'"
assert "starts the stack with the release file" called "docker-compose --file docker-compose.homelab.yaml up --no-color --detach --remove-orphans"
assert "removes the download directory and lock" clean

deploy_dir
release v2026.01.02-1
run_script STUB_LATEST_TAG=v2026.01.02-1 COSIGN_IMAGE_NETWORK=host
assert "allows host networking for registry image verification" [ "${status}" -eq 0 ]
assert "runs the image verifier on the selected network" called "--network host ghcr.io/sigstore/cosign/cosign@sha256:"
assert "keeps release bundle verification isolated with host networking enabled" called "--network none --volume ${work}/deploy/.compose-release."

deploy_dir
release v2026.01.01-1
run_script STUB_LATEST_TAG=v2026.01.01-1
assert "already deployed release is a no-op" bash -c "[ ${status} -eq 0 ] && ! grep -qF 'docker-compose --file' '${work}/calls' && ! grep -qF 'releases/download' '${work}/calls'"

deploy_dir
release v2025.12.31-9
run_script STUB_LATEST_TAG=v2025.12.31-9
assert "older release than the deployed one fails" failed_with "older than the deployed release"

deploy_dir
run_script STUB_LATEST_TAG=latest
assert "invalid tag fails" failed_with "invalid release tag"

deploy_dir
release v2026.01.02-1
run_script STUB_LATEST_TAG=v2026.01.02-1 STUB_BLOB_STATUS=1
assert "invalid release signature fails" unchanged

deploy_dir
release v2026.01.02-1
printf 'tampered\n' >>"${work}/server/v2026.01.02-1/docker-compose.homelab.yaml"
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "checksum mismatch of the target fails" unchanged

deploy_dir
release v2026.01.02-1
sed -i.bak '/docker-compose.homelab.yaml/d' "${work}/server/v2026.01.02-1/SHA256SUMS"
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "SHA256SUMS without the target fails" failed_with "SHA256SUMS does not list"

deploy_dir
release v2026.01.02-1
release v2026.01.03-1
cp "${work}/server/v2026.01.03-1/"* "${work}/server/v2026.01.02-1/"
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "RELEASE of another tag fails" failed_with "does not match"

deploy_dir
release v2026.01.02-1
run_script STUB_LATEST_TAG=v2026.01.02-1 STUB_IMAGE_STATUS=1
assert "invalid image signature fails" unchanged

deploy_dir
release v2026.01.02-1
rm "${work}/deploy/public_key/cosign.pub"
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "missing public key fails before downloading" bash -c "[ ${status} -ne 0 ] && ! grep -qF 'curl' '${work}/calls' && grep -qF 'public key' '${work}/log'"

deploy_dir
release v2026.01.02-1
rm "${work}/deploy/.sigstore-trust/trusted_root.json"
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "missing trusted root leaves the running stack untouched" failed_with "Sigstore trusted root not found or empty"
assert "missing trusted root fails before downloading assets" bash -c "! grep -qF 'releases/download' '${work}/calls'"

deploy_dir
rm "${work}/deploy/.deployed-release"
release v2026.01.02-1
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "first deployment without a recorded release succeeds" bash -c "[ ${status} -eq 0 ] && grep -qx v2026.01.02-1 '${work}/deploy/.deployed-release'"

deploy_dir
run_script STUB_LATEST_TAG=v2026.01.02-1 RELEASE_TARGET=Bad
assert "invalid target fails" failed_with "invalid release target"

deploy_dir
release v2026.01.02-1
asset_dir="${work}/server/v2026.01.02-1"
(cd "${asset_dir}" && sha256sum RELEASE RELEASE >SHA256SUMS)
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "rejects a duplicated RELEASE checksum even if there are two manifest lines" failed_with "exactly once"

deploy_dir
release v2026.01.02-1
asset_dir="${work}/server/v2026.01.02-1"
printf '    image: ghcr.io/busybeaver/homelab-packages/node-red:stable\n' >>"${asset_dir}/docker-compose.homelab.yaml"
(cd "${asset_dir}" && sha256sum RELEASE docker-compose.homelab.yaml >SHA256SUMS)
run_script STUB_LATEST_TAG=v2026.01.02-1
assert "rejects a mutable HomeLab image tag before deployment" failed_with "A digest is required"

deploy_dir
release v2026.01.02-1
run_script STUB_LATEST_TAG=v2026.01.02-1 STUB_CONFIG_STATUS=1
assert "Compose config errors leave the deployed stack untouched" unchanged

deploy_dir
release v2026.01.02-1
printf 'older backup\n' >"${work}/deploy/docker-compose.homelab.yaml.previous"
run_script STUB_LATEST_TAG=v2026.01.02-1 STUB_UP_STATUS=9
assert "restores the original file and marker when up fails" deployed v2026.01.01-1
assert "preserves the earlier backup when up fails" grep -qx "older backup" "${work}/deploy/docker-compose.homelab.yaml.previous"
assert "reports deployment failure and clears its lock" bash -c "[ ${status} -eq 9 ] && ! test -e '${work}/deploy/.compose-deploy-lock'"

deploy_dir
release v2026.01.02-1
rm "${work}/deploy/.deployed-release" "${work}/deploy/docker-compose.homelab.yaml"
run_script STUB_LATEST_TAG=v2026.01.02-1 STUB_UP_STATUS=1
assert "failed first deployment leaves no Compose file or release marker" bash -c "! test -e '${work}/deploy/.deployed-release' && ! test -e '${work}/deploy/docker-compose.homelab.yaml'"

deploy_dir
release v2026.01.01-1
rm "${work}/deploy/docker-compose.homelab.yaml"
run_script STUB_LATEST_TAG=v2026.01.01-1
assert "recovers a missing Compose file even when the marker is current" deployed v2026.01.01-1

deploy_dir
release v2026.01.01-1
mkdir "${work}/deploy/.compose-deploy-lock"
run_script STUB_LATEST_TAG=v2026.01.01-1
assert "overlapping runs fail before fetching the release" bash -c "[ ${status} -ne 0 ] && ! test -s '${work}/calls'"

deploy_dir
release v2026.01.01-1
run_script STUB_LATEST_TAG=v2026.01.01-1 RELEASE_TARGET=cloud-a
assert "keeps release markers per target" grep -qx v2026.01.01-1 "${work}/deploy/.deployed-releases/busybeaver-homelab/services/cloud-a"
assert "leaves the default target intact" deployed v2026.01.01-1

deploy_dir
release v2025.12.31-9
cp "${work}/deploy/docker-compose.homelab.yaml" "${work}/deploy/docker-compose.cloud-a.yaml"
run_script STUB_LATEST_TAG=v2025.12.31-9 RELEASE_TARGET=cloud-a
assert "preserves the rollback floor when migrating an existing custom target" failed_with "older than the deployed release"

run_script STUB_LATEST_TAG=v2026.01.01-1 RELEASE_TARGET=cloud-a
assert "checks a matching legacy tag before writing the scoped marker" failed_with "Downloading release v2026.01.01-1"
release v2026.01.01-1
run_script STUB_LATEST_TAG=v2026.01.01-1 RELEASE_TARGET=cloud-a
assert "records a scoped marker after migrating the existing custom target" grep -qx v2026.01.01-1 "${work}/deploy/.deployed-releases/busybeaver-homelab/services/cloud-a"

echo "${tests} tests, ${failures} failures"
[[ "${failures}" -eq 0 ]]
