#!/usr/bin/env bash
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config=${HOMELAB_PACKAGES_CONFIG_FOLDER:-${HOME}/homelab-packages-config}
config=${config/#\~\//"${HOME}/"}
export ACME_HOME="${config}/acme.sh"

if [[ -z "${GLOBAL_ENV_FILE:-}" && -r "${config}/env_files/cf.env" ]]; then
  export GLOBAL_ENV_FILE="${config}/env_files/cf.env"
fi

exec bash "${script_dir}/acme_run.sh" --cron
