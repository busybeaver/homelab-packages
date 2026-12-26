#!/usr/bin/env bash
set -euo pipefail

cd "${CHECKOUT_DIRECTORY:-.}"

TRUSTED_ROOT_DIRECTORY="${TRUSTED_ROOT_DIRECTORY:-$(pwd)/.sigstore-trust}"
COSIGN_BIN="${COSIGN_BIN:-cosign}"

mkdir -p -- "${TRUSTED_ROOT_DIRECTORY}"
staged_root=$(mktemp "${TRUSTED_ROOT_DIRECTORY}/.trusted_root.XXXXXXXX")
trap 'rm -f -- "${staged_root}"' EXIT

# Fetch and authenticate Sigstore's production trust material through TUF.
"${COSIGN_BIN}" trusted-root create --with-default-services --out "${staged_root}"
if [[ ! -s "${staged_root}" ]]; then
  echo "Cosign did not write a trusted root" >&2
  exit 1
fi

# Publish on the same filesystem so a running verifier sees a complete file.
chmod 0644 "${staged_root}"
mv -f -- "${staged_root}" "${TRUSTED_ROOT_DIRECTORY}/trusted_root.json"
echo "Refreshed Sigstore trusted root in ${TRUSTED_ROOT_DIRECTORY}/trusted_root.json"
