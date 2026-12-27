#!/usr/bin/env bash
set -euo pipefail

if [[ "${DEBUG_SCRIPT:-}" == [Tt][Rr][Uu][Ee] ]]; then
  set -x
fi

# renovate: datasource=github-releases depName=DopplerHQ/cli versioning=loose
DOPPLER_VERSION="3.77.1"
DOPPLER_KEY_FINGERPRINT=B70BD7FCA460C4A3D0EEB965D3D593D50EE79DEC

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

case "$(uname -s):$(uname -m)" in
Linux:x86_64) arch=amd64 ;;
Linux:aarch64 | Linux:arm64) arch=arm64 ;;
*) die "This installer supports Linux on x86-64 and ARM64" ;;
esac
for tool in curl gpg gpgv tar install; do
  command -v "${tool}" >/dev/null || die "Required command missing: ${tool}"
done
as_root() {
  if ((EUID == 0)); then "$@"; else sudo -- "$@"; fi
}

work=$(mktemp -d)
staged_binary=
cleanup() {
  if [[ -n "${staged_binary}" ]]; then
    as_root rm -f -- "${staged_binary}" || true
  fi
  rm -rf -- "${work}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

download() {
  curl -q --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 10 --max-time 120 --retry 3 "$@"
}
asset="doppler_${DOPPLER_VERSION}_linux_${arch}.tar.gz"
url="https://github.com/DopplerHQ/cli/releases/download/${DOPPLER_VERSION}/${asset}"
printf 'Downloading Doppler CLI %s (%s)\n' "${DOPPLER_VERSION}" "${arch}"
download -o "${work}/${asset}" "${url}"
download -o "${work}/${asset}.sig" "${url}.sig"
download -o "${work}/signing-key" https://cli.doppler.com/keys/public

mkdir -m 700 -- "${work}/gnupg"
gpg --no-options --batch --homedir "${work}/gnupg" --dearmor \
  --output "${work}/trusted.gpg" "${work}/signing-key"
# The keyring must contain exactly one primary key, with the expected fingerprint.
gpg --no-options --batch --homedir "${work}/gnupg" --with-colons --show-keys "${work}/trusted.gpg" |
  awk -F: -v expected="${DOPPLER_KEY_FINGERPRINT}" '
    $1 == "pub" { keys++; primary = 1 }
    $1 == "fpr" && primary { if ($10 == expected) matches++; primary = 0 }
    END { exit !(keys == 1 && matches == 1) }
  ' || die "Doppler's pinned signing key was not found or the keyring contains additional keys"
gpgv --homedir "${work}/gnupg" --keyring "${work}/trusted.gpg" "${work}/${asset}.sig" "${work}/${asset}"
tar -xOzf "${work}/${asset}" doppler >"${work}/doppler"
[[ -s "${work}/doppler" ]] || die "The verified archive did not contain a Doppler executable"

# Stage on the destination filesystem so readers see a complete old or new executable.
staged_binary=$(as_root mktemp /usr/local/bin/.doppler.XXXXXXXX)
as_root install -o root -g root -m 0755 -- "${work}/doppler" "${staged_binary}"
as_root mv -fT -- "${staged_binary}" /usr/local/bin/doppler
staged_binary=
printf 'Installed Doppler CLI %s at /usr/local/bin/doppler\n' "${DOPPLER_VERSION}"
