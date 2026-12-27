#!/usr/bin/env bash
set -euo pipefail

CDPATH='' cd -P -- "${CHECKOUT_DIRECTORY:-.}"

TRUSTED_ROOT_DIRECTORY="${TRUSTED_ROOT_DIRECTORY:-${PWD}/.sigstore-trust}"
# renovate: datasource=docker depName=ghcr.io/sigstore/cosign/cosign versioning=docker
COSIGN_IMAGE_VERSION=v3.1.7@sha256:14c59b6bf8c81a92558aef3628978860e0ca4997797cff8d1bb363d61266134d

mkdir -p -- "${TRUSTED_ROOT_DIRECTORY}"
trusted_root="${TRUSTED_ROOT_DIRECTORY}/trusted_root.json"
if [[ -L "${trusted_root}" || (-e "${trusted_root}" && ! -f "${trusted_root}") ]]; then
  printf 'Expected a regular trusted root file at %s\n' "${trusted_root}" >&2
  exit 1
fi
staged_root=$(mktemp "${TRUSTED_ROOT_DIRECTORY}/.trusted_root.XXXXXXXX")
trap 'rm -f -- "${staged_root}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Fetch and authenticate Sigstore's production trust material through TUF.
# Use the NAS network for TUF only. The container has no host mounts or release inputs.
docker run \
  --rm \
  --network host \
  --security-opt=no-new-privileges \
  --cap-drop all \
  "ghcr.io/sigstore/cosign/cosign@${COSIGN_IMAGE_VERSION#*@}" \
  trusted-root create --with-default-services >"${staged_root}"
if [[ ! -s "${staged_root}" ]]; then
  echo "Cosign did not write a trusted root" >&2
  exit 1
fi

# Publish on the same filesystem so a running verifier sees a complete file.
chmod 0644 "${staged_root}"
mv -f -- "${staged_root}" "${trusted_root}"
printf 'Refreshed Sigstore trusted root in %s\n' "${trusted_root}"
