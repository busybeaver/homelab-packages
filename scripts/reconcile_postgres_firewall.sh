#!/bin/bash
set -euo pipefail

# Keep existing DSM Task Scheduler commands working after the signed update.
script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
exec /bin/bash "${script_dir}/reconcile_firewall.sh" "$@"
