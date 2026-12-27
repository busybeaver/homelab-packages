#!/usr/bin/env bash
set -euo pipefail

if [[ "${DEBUG_SCRIPT:-}" == [Tt][Rr][Uu][Ee] ]]; then
  set -x
fi

export LC_ALL=C

# Adapted from revision 14 of https://gist.github.com/hjbotha/f64ef2e0cd1e8ba5ec526dcd6e937dd7
# Run as root on DSM. Keep a separate backup of /usr/syno/share/nginx before the first run.
HTTP_PORT=${HTTP_PORT:-81}
HTTPS_PORT=${HTTPS_PORT:-444}
BACKUP_FILES=${BACKUP_FILES:-true}
BACKUP_DIR=${BACKUP_DIR:-/volume1/apps/free_ports/backup}
DELETE_OLD_BACKUPS=${DELETE_OLD_BACKUPS:-false}
KEEP_BACKUP_DAYS=${KEEP_BACKUP_DAYS:-30}
NGINX_MUSTACHE_DIR=/usr/syno/share/nginx

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (($1 <= 65535)); }
valid_port "${HTTP_PORT}" && valid_port "${HTTPS_PORT}" && [[ "${HTTP_PORT}" != "${HTTPS_PORT}" ]] ||
  die "HTTP_PORT and HTTPS_PORT must be distinct integers from 1 to 65535"
for port in "${HTTP_PORT}" "${HTTPS_PORT}"; do
  [[ "${port}" != 80 && "${port}" != 443 ]] || die "Choose ports other than 80 and 443"
done
[[ "${KEEP_BACKUP_DAYS}" =~ ^[0-9]{1,6}$ ]] || die "KEEP_BACKUP_DAYS must be a nonnegative integer"
for setting in "${BACKUP_FILES}" "${DELETE_OLD_BACKUPS}"; do
  [[ "${setting}" == true || "${setting}" == false ]] || die "Backup flags must be true or false"
done

((EUID == 0)) || die "This script must run as root on Synology DSM"
[[ -d "${NGINX_MUSTACHE_DIR}" ]] || die "DSM nginx templates not found: ${NGINX_MUSTACHE_DIR}"
if command -v synoservicecfg >/dev/null; then
  restart=(synoservicecfg --restart nginx)
elif command -v synosystemctl >/dev/null; then
  restart=(synosystemctl restart nginx)
else
  die "No DSM service restart command found"
fi

shopt -s nullglob
templates=("${NGINX_MUSTACHE_DIR}"/*.mustache)
((${#templates[@]})) || die "No DSM nginx templates found"
lock="${NGINX_MUSTACHE_DIR}/.free-port-lock"
mkdir -- "${lock}" || die "Cannot acquire nginx template lock: ${lock}"
stage=
restoring=0
cleanup() {
  local status=$? original name restored=0 failed=0
  if [[ -n "${stage}" ]]; then
    if ((restoring)); then
      for original in "${stage}/original/"*.mustache; do
        name=${original##*/}
        if [[ ! -e "${stage}/updated/${name}" ]]; then
          mv -f -- "${original}" "${NGINX_MUSTACHE_DIR}/${name}" || failed=1
          restored=1
        fi
      done
      if ((restored)); then
        "${restart[@]}" || printf 'Could not restart nginx after restoring templates\n' >&2
      fi
    fi
    if ((failed)); then
      printf 'Could not restore every template. Recover the remaining files from %s/original\n' "${stage}" >&2
      status=1
    else
      rm -rf -- "${stage}"
    fi
  fi
  rmdir -- "${lock}"
  return "${status}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
stage=$(mktemp -d "${NGINX_MUSTACHE_DIR}/.free-port.XXXXXXXX")
mkdir -- "${stage}/original" "${stage}/updated"

listener='^([[:blank:]]*listen[[:blank:]]+(\[::\]:|0\.0\.0\.0:|\*:)?)'
for template in "${templates[@]}"; do
  [[ -f "${template}" && ! -L "${template}" ]] || die "Expected a regular template: ${template}"
  file=${template##*/}
  cp -p -- "${template}" "${stage}/updated/${file}"
  sed -E -e "s/${listener}80([[:space:];]|$)/\1${HTTP_PORT}\3/" \
    -e "s/${listener}443([[:space:];]|$)/\1${HTTPS_PORT}\3/" "${template}" >"${stage}/updated/${file}"
  if cmp -s -- "${template}" "${stage}/updated/${file}"; then
    rm -- "${stage}/updated/${file}"
  else
    cp -p -- "${template}" "${stage}/original/${file}"
  fi
done

updates=("${stage}/updated/"*.mustache)
if ((${#updates[@]})); then
  if [[ "${BACKUP_FILES}" == true ]]; then
    mkdir -p -- "${BACKUP_DIR}"
    backup=$(mktemp -d "${BACKUP_DIR}/nginx-$(date +%Y-%m-%d-%H-%M-%S).XXXXXXXX")
    cp -p -- "${templates[@]}" "${backup}/"
    for updated in "${updates[@]}"; do
      diff_status=0
      diff -u -- "${backup}/${updated##*/}" "${updated}" || diff_status=$?
      ((diff_status <= 1)) || die "Could not log the template diff"
    done >"${backup}/changes.log"
    printf 'Backed up nginx templates to %s\n' "${backup}"
  fi

  restoring=1
  for updated in "${updates[@]}"; do
    mv -f -- "${updated}" "${NGINX_MUSTACHE_DIR}/${updated##*/}"
  done
  "${restart[@]}"
  restoring=0
  printf 'Updated nginx HTTP port to %s and HTTPS port to %s\n' "${HTTP_PORT}" "${HTTPS_PORT}"
else
  printf 'No nginx template changes needed\n'
fi

if [[ "${DELETE_OLD_BACKUPS}" == true && -d "${BACKUP_DIR}" ]]; then
  find "${BACKUP_DIR}" -mindepth 1 -maxdepth 1 -type d \
    -name 'nginx-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9].????????' \
    -mtime +"${KEEP_BACKUP_DAYS}" -exec rm -rf -- {} +
fi
