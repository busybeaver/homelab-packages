#!/usr/bin/env bash
set -euo pipefail

script=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd -P)/reconcile_firewall.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Exercise only the reconciler against synthetic Docker and firewall metadata.
awk '$0 == "reconcile_magpie() {" { capture=1 } capture { print; if ($0 == "}") exit }' "$script" >"$work/function.sh"
# shellcheck disable=SC1091
source "$work/function.sh"
# These variables are consumed by the sourced reconciler.
export magpie_chain=HOMELAB_MAGPIE
export ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
fixture_containers=$'litellm\nmagpie\nmagpie-ts'
missing_attachment=
sidecar_dns=192.0.2.53

docker() {
  test "$1" = ps
  printf '%s\n' "$fixture_containers"
}

container_resolver() {
  if [[ $1 == magpie-ts ]]; then
    printf '%s\n' "$sidecar_dns"
  else
    printf '%s\n' 192.0.2.53
  fi
}

container_bridge_ip() {
  case "$1/$2" in
  "$missing_attachment") ;;
  litellm/homelab-services_magpie_internal) printf '%s\n' 198.51.100.2 ;;
  magpie/homelab-services_magpie_internal) printf '%s\n' 198.51.100.3 ;;
  magpie/homelab-services_magpie_bridge) printf '%s\n' 203.0.113.2 ;;
  magpie-ts/homelab-services_magpie_bridge) printf '%s\n' 203.0.113.3 ;;
  *) return 1 ;;
  esac
}

resolve_bridge() {
  case "$1/$2" in
  homelab-services_magpie_internal/true) printf '%s\n' 'br-api 198.51.100.0/24' ;;
  homelab-services_magpie_bridge/false) printf '%s\n' 'br-web 203.0.113.0/24' ;;
  *) return 1 ;;
  esac
}

docker_bridge_dns_rule() {
  test "$1" = homelab-services_magpie_bridge
  printf 'dns %s %s\n' "$2" "$3"
}

reconcile_managed_chain() { printf '%s\n' "$@"; }
remove_managed_chain() { printf 'remove %s\n' "$1"; }

expected='HOMELAB_MAGPIE
-i br-api -o br-api -s 198.51.100.2/32 -d 198.51.100.3/32 -p tcp --dport 3425 -j ACCEPT
-i br-web -o br-web -s 203.0.113.3/32 -d 203.0.113.2/32 -p tcp --dport 3430 -j ACCEPT
dns 203.0.113.2 192.0.2.53
dns 203.0.113.3 192.0.2.53'
actual=$(reconcile_magpie)
printf '%s\n' "$expected" >"$work/expected"
printf '%s\n' "$actual" >"$work/actual"
diff -u "$work/expected" "$work/actual"

missing_attachment=litellm/homelab-services_magpie_internal
test "$(reconcile_magpie)" = "remove $magpie_chain"
missing_attachment=
sidecar_dns=192.0.2.54
if reconcile_magpie >/dev/null 2>&1; then
  printf '%s\n' 'Expected mismatched resolvers to be rejected.' >&2
  exit 1
fi
sidecar_dns=192.0.2.53
fixture_containers=litellm
test "$(reconcile_magpie)" = "remove $magpie_chain"
printf '%s\n' 'Magpie forwarding tests passed.'
