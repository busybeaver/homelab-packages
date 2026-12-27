#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config=${HOMELAB_PACKAGES_CONFIG_FOLDER:-${HOME}/homelab-packages-config}
config=${config/#\~\//"${HOME}/"}
export ACME_HOME="${config}/acme.sh"
export GLOBAL_ENV_FILE="${config}/env_files/cf.env"

die() {
  printf '%s\n' "$*" >&2
  exit 1
}
enabled() { [[ "$1" == [Tt][Rr][Uu][Ee] ]]; }

# Keep legacy whitespace-separated options and accept exact arguments via argv.
extra_args=()
IFS=$' \t\n' read -r -d '' -a extra_args < <(printf '%s\0' "${ADDITIONAL_ARGUMENTS:-}")
extra_args+=("$@")

issue() {
  local status=0
  bash "${script_dir}/acme_run.sh" --issue --dns dns_cf --server letsencrypt \
    "$@" ${extra_args[@]+"${extra_args[@]}"} || status=$?
  # acme.sh returns 2 when the existing certificate is still current.
  [[ "${status}" == 0 || "${status}" == 2 ]] || exit "${status}"
  issue_status=${status}
}

configure_service() {
  local service=$1 action=$2 user=$3 primary=$4
  shift 4
  local domain="${primary}.${ROOT_DOMAIN}" alias hook=
  local -a arguments=(--domain "${domain}") deploy_options=(--domain "${domain}")
  for alias; do
    arguments+=(--domain "${alias}.${ROOT_DOMAIN}")
  done

  if [[ "${action}" == fritzbox ]]; then
    arguments+=(--keylength 4096)
  elif [[ "${action}" == local ]]; then
    local owner_pattern='^[A-Za-z0-9_][A-Za-z0-9_.-]*$'
    [[ "${user}" =~ ${owner_pattern} && "${DOCKER_USER_GROUP:-}" =~ ${owner_pattern} ]] ||
      die "Set a valid certificate user and DOCKER_USER_GROUP for ${service}"
    hook=$(
      printf 'cert_dir="/volume_base_directory/%s/cert"\nowner="%s:%s"\n' "${service}" "${user}" "${DOCKER_USER_GROUP}"
      cat <<'HOOK'
set -eu
mkdir -p -- "$cert_dir"
stage=$(mktemp -d "$cert_dir/.certificate.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
install -m 0600 -o "${owner%:*}" -g "${owner#*:}" -- "$CERT_KEY_PATH" "$stage/cert.key"
install -m 0644 -o "${owner%:*}" -g "${owner#*:}" -- "$CERT_PATH" "$stage/cert.cer"
mv -fT -- "$stage/cert.key" "$cert_dir/cert.key"
mv -fT -- "$stage/cert.cer" "$cert_dir/cert.cer"
HOOK
    )
    arguments+=(--post-hook : --reloadcmd "${hook}")
  fi

  printf 'Configuring certificate renewal for %s\n' "${domain}"
  export ENV_FILE="${config}/env_files/${service}.env"
  issue "${arguments[@]}"

  case "${action}" in
  synology_dsm | fritzbox)
    if [[ "${action}" == synology_dsm ]] && enabled "${ACME_DEPLOY_INSECURE:-}"; then
      deploy_options+=(--insecure)
    fi
    bash "${script_dir}/acme_run.sh" --deploy "${deploy_options[@]}" --deploy-hook "${action}"
    ;;
  local)
    # Update the saved hook even when no new certificate was issued.
    if [[ "${issue_status}" == 2 ]]; then
      bash "${script_dir}/acme_run.sh" --install-cert --domain "${domain}" --post-hook no --reloadcmd "${hook}"
    fi
    ;;
  esac
}

if ! enabled "${INIT_SYNOLOGY:-}" && ! enabled "${INIT_FRITZ_BOX:-}" && ! enabled "${INIT_ADGUARD:-}" &&
  ! enabled "${INIT_UPTIME_KUMA:-}" && ! enabled "${INIT_HOMEBRIDGE:-}" && ! enabled "${INIT_N8N:-}" &&
  ! enabled "${INIT_NODE_RED:-}"; then
  printf 'No certificates selected. Set one or more INIT_* flags to TRUE.\n'
  exit 0
fi
root_pattern='^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$'
[[ "${ROOT_DOMAIN:-}" =~ ${root_pattern} ]] || die "Set ROOT_DOMAIN to the DNS suffix for these certificates"

if enabled "${INIT_SYNOLOGY:-}"; then configure_service syno synology_dsm "" nas1 synology1; fi
if enabled "${INIT_FRITZ_BOX:-}"; then configure_service fritz-box fritzbox "" fritz-box router; fi
if enabled "${INIT_ADGUARD:-}"; then configure_service adguard local "${ADGUARD_USER:-}" adguard1 dns1; fi
if enabled "${INIT_UPTIME_KUMA:-}"; then configure_service uptime-kuma local "${UPTIME_KUMA_USER:-}" uptime status health; fi
if enabled "${INIT_HOMEBRIDGE:-}"; then configure_service homebridge issue "" homebridge; fi
if enabled "${INIT_N8N:-}"; then configure_service n8n issue "" n8n; fi
if enabled "${INIT_NODE_RED:-}"; then configure_service node-red local "${NODE_RED_USER:-}" node-red automation; fi
