#!/usr/bin/env bash
set -euo pipefail

scripts=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd -P)
work=$(mktemp -d)
work=$(cd -- "${work}" && pwd -P)
trap 'rm -rf -- "${work}"' EXIT

mkdir -p "${work}/bin" "${work}/origin/scripts" "${work}/deploy/scripts" "${work}/deploy/public_key"
export PATH="${work}/bin:${PATH}"
export STUB_ORIGIN="${work}/origin" STUB_CALLS="${work}/calls"
export CHECKOUT_DIRECTORY="${work}/deploy"

cat >"${work}/bin/git" <<'STUB'
#!/usr/bin/env bash
set -eu
printf '%s\n' git >>"${STUB_CALLS}"
if [[ "$1" == -C ]]; then
  cp -R -- "${STUB_ORIGIN}/scripts" "$2/"
else
  for dest; do :; done
  mkdir -- "${dest}"
fi
STUB
cat >"${work}/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' '--- docker ---' "$@" >>"${STUB_CALLS}"
case " $* " in
  *" verify-blob "*)
    for arg; do
      case "${arg}" in
        */cosign.pub:/cosign.pub:ro) cat -- "${arg%:/cosign.pub:ro}" >>"${STUB_CALLS}" ;;
      esac
    done
    exit "${STUB_VERIFY_STATUS:-0}"
    ;;
  *" --issue "*) exit "${STUB_ISSUE_STATUS:-0}" ;;
  *" trusted-root create "*) printf '%s' "${STUB_ROOT:-}"; exit "${STUB_ROOT_STATUS:-0}" ;;
esac
STUB
cat >"${work}/bin/mv" <<'STUB'
#!/usr/bin/env bash
if [[ "${STUB_PUBLISH_FAILURE:-}" == 1 && "$*" == *'/verified '* ]]; then
  exit 1
fi
exec /bin/mv "$@"
STUB
chmod +x "${work}/bin/"*

assert() {
  local name=$1
  shift
  if "$@"; then
    printf 'ok   %s\n' "${name}"
  else
    printf 'FAIL %s\n' "${name}" >&2
    cat "${work}/output" >&2
    exit 1
  fi
}
run() {
  status=0
  "$@" >"${work}/output" 2>&1 || status=$?
}

printf 'remote key\n' >"${work}/origin/cosign.pub"
printf 'current\n' >"${work}/deploy/scripts/current.sh"
printf 'new script\n' >"${work}/origin/scripts/signed.sh"
cp -- "${scripts}/reconcile_firewall.sh" "${scripts}/reconcile_postgres_firewall.sh" "${work}/origin/scripts/"
printf 'unsigned script\n' >"${work}/origin/scripts/unlisted.sh"
printf 'signature\n' >"${work}/origin/scripts/scripts.sha256.sig"
(cd "${work}/origin/scripts" && sha256sum ./signed.sh ./reconcile_firewall.sh ./reconcile_postgres_firewall.sh >scripts.sha256)

: >"${STUB_CALLS}"
run bash "${scripts}/download_scripts.sh"
assert "script updates require a provisioned key before network access" test "${status}" -ne 0
assert "missing key does not start a checkout" test ! -s "${STUB_CALLS}"

printf 'local key\n' >"${work}/deploy/public_key/cosign.pub"
run env STUB_VERIFY_STATUS=1 bash "${scripts}/download_scripts.sh"
assert "a failed signature check aborts the update" test "${status}" -ne 0
assert "a failed signature check keeps the previous scripts" grep -qx current "${work}/deploy/scripts/current.sh"

run env STUB_PUBLISH_FAILURE=1 bash "${scripts}/download_scripts.sh"
assert "publication failure aborts the update" test "${status}" -ne 0
assert "publication failure restores the previous scripts" grep -qx current "${work}/deploy/scripts/current.sh"

: >"${STUB_CALLS}"
run bash "${scripts}/download_scripts.sh"
assert "installs a verified update" test "${status}" -eq 0
assert "installs the listed script" grep -qx 'new script' "${work}/deploy/scripts/signed.sh"
assert "installs the signed firewall reconciler" cmp -s \
  "${scripts}/reconcile_firewall.sh" "${work}/deploy/scripts/reconcile_firewall.sh"
assert "installs the legacy scheduled-task entry point" cmp -s \
  "${scripts}/reconcile_postgres_firewall.sh" "${work}/deploy/scripts/reconcile_postgres_firewall.sh"
assert "omits unsigned files" test ! -e "${work}/deploy/scripts/unlisted.sh"
assert "binds the locally provisioned key" grep -qxF "local key" "${STUB_CALLS}"
assert "leaves the local key intact" grep -qx 'local key' "${work}/deploy/public_key/cosign.pub"

# Run the installed compatibility wrapper from another directory with a harmless stand-in.
cat >"${work}/deploy/scripts/reconcile_firewall.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${ALLOW_LITELLM_FORWARDING:-}" "$@" >"${STUB_CALLS}"
exit 7
STUB
(
  cd "${work}" && run env ALLOW_LITELLM_FORWARDING=TRUE bash "${work}/deploy/scripts/reconcile_postgres_firewall.sh" remove
  assert "legacy entry point returns the reconciler exit status" test "${status}" -eq 7
)
printf 'TRUE\nremove\n' >"${work}/expected"
assert "legacy entry point passes options and arguments" cmp -s "${work}/expected" "${STUB_CALLS}"

rm -- "${work}/origin/scripts/signed.sh"
ln -s -- unlisted.sh "${work}/origin/scripts/signed.sh"
run bash "${scripts}/download_scripts.sh"
assert "rejects a symlink listed in the manifest" test "${status}" -ne 0
assert "keeps the previous file after an invalid update" grep -qx 'new script' "${work}/deploy/scripts/signed.sh"

export HOMELAB_PACKAGES_CONFIG_FOLDER="${work}/ACME configuration"
export VOLUME_BASE_DIRECTORY="${work}/volume data"
mkdir -p "${HOMELAB_PACKAGES_CONFIG_FOLDER}/env_files"
touch "${HOMELAB_PACKAGES_CONFIG_FOLDER}/env_files/"{cf,syno,adguard}.env

cd "${work}"
: >"${STUB_CALLS}"
run env INIT_SYNOLOGY=true ROOT_DOMAIN=example.net STUB_ISSUE_STATUS=2 \
  bash "${scripts}/acme_init.sh" --accountemail 'argument with spaces'
assert "ACME init works outside the repository and accepts an issuance skip" test "${status}" -eq 0
assert "initializes only the selected service" grep -qx nas1.example.net "${STUB_CALLS}"
assert "preserves a CLI argument containing spaces" grep -qx 'argument with spaces' "${STUB_CALLS}"
assert "deploys the current Synology certificate" grep -qx -- --deploy "${STUB_CALLS}"
assert "keeps TLS verification on by default" test "$(grep -cx -- --insecure "${STUB_CALLS}" || true)" -eq 0

: >"${STUB_CALLS}"
run env INIT_ADGUARD=true ROOT_DOMAIN=example.net ADGUARD_USER=1000 DOCKER_USER_GROUP=1000 STUB_ISSUE_STATUS=2 \
  bash "${scripts}/acme_init.sh"
assert "updates saved local certificate hooks for a current certificate" test "${status}" -eq 0
assert "runs install-cert for the migration" grep -qx -- --install-cert "${STUB_CALLS}"
assert "limits permissions on the certificate key" grep -qF 'install -m 0600' "${STUB_CALLS}"

: >"${STUB_CALLS}"
run bash "${scripts}/acme_cron.sh"
assert "ACME cron runs outside the repository without a service env file" test "${status}" -eq 0
assert "ACME cron passes the renewal command" grep -qx -- --cron "${STUB_CALLS}"
assert "ACME cron prevents the pinned client from upgrading itself" grep -qx 'ACME_PACKAGED=1' "${STUB_CALLS}"

mkdir "${work}/deploy/.sigstore-trust"
printf 'old root\n' >"${work}/deploy/.sigstore-trust/trusted_root.json"
run env STUB_ROOT_STATUS=1 STUB_ROOT='partial root' bash "${scripts}/refresh_sigstore_trusted_root.sh"
assert "failed Sigstore refresh returns an error" test "${status}" -ne 0
assert "failed Sigstore refresh preserves trust material" grep -qx 'old root' "${work}/deploy/.sigstore-trust/trusted_root.json"
run env STUB_ROOT='new root' bash "${scripts}/refresh_sigstore_trusted_root.sh"
assert "successful Sigstore refresh publishes the new file" test "${status}" -eq 0
assert "installs the complete refreshed root" grep -qx 'new root' "${work}/deploy/.sigstore-trust/trusted_root.json"
