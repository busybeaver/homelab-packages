#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

LC_ALL=C

shopt -s nocasematch
if [[ "${DEBUG_SCRIPT:-}" == "TRUE" ]]; then
  set -x
fi
shopt -u nocasematch

echo "download_scripts.sh script started at $(date)"

# renovate: datasource=docker depName=ghcr.io/sigstore/cosign/cosign versioning=docker
COSIGN_IMAGE_VERSION=v3.1.7@sha256:14c59b6bf8c81a92558aef3628978860e0ca4997797cff8d1bb363d61266134d

cd "${CHECKOUT_DIRECTORY:-.}" || exit 1

rm -rf ./tmp
git clone --branch main --single-branch --depth 1 --filter=blob:limit=1m "https://github.com/busybeaver/${GIT_REPOSITORY:-homelab-packages}.git" ./tmp
cd ./tmp || exit 1

if [[ "${SKIP_VERIFICATION:-}" != "TRUE" ]]; then
  # The detached .sig files contain no Rekor proof. Verify them offline with the public key.
  echo "Verify the public sign key: public_key/cosign.pub"
  docker run \
    --rm \
    --interactive \
    --security-opt=no-new-privileges \
    --cap-drop all \
    --network none \
    --volume "${PUBLIC_KEY_DIRECTORY:-$(pwd)/public_key}":/public_key:ro \
    "ghcr.io/sigstore/cosign/cosign@${COSIGN_IMAGE_VERSION#*@}" verify-blob \
    --rekor-threshold=0 --key /public_key/cosign.pub --signature /public_key/cosign.pub.sig /public_key/cosign.pub

  echo "Verify the checksum file: scripts/scripts.sha256"
  docker run \
    --rm \
    --interactive \
    --security-opt=no-new-privileges \
    --cap-drop all \
    --network none \
    --volume "${PUBLIC_KEY_DIRECTORY:-$(pwd)/public_key}":/public_key:ro \
    --volume "${SCRIPTS_DIRECTORY:-$(pwd)/scripts}":/scripts:ro \
    "ghcr.io/sigstore/cosign/cosign@${COSIGN_IMAGE_VERSION#*@}" verify-blob \
    --rekor-threshold=0 --key /public_key/cosign.pub --signature /scripts/scripts.sha256.sig /scripts/scripts.sha256

  echo "Check the script checksums"
  (cd ./scripts && sha256sum -c scripts.sha256)

  echo "Verification finished and succeeded"
else
  echo "SKIPPED Verification. Use with caution!"
fi

echo "Replacing old script files"
cd .. || exit 1
rm -rf ./scripts
mv ./tmp/scripts ./scripts
rm -rf ./public_key
mv ./tmp/public_key ./public_key
rm -rf ./tmp

echo "download_scripts.sh script finished successfully at $(date)"
