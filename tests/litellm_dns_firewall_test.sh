#!/usr/bin/env bash
set -euo pipefail

script=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd -P)/reconcile_firewall.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
awk '
  /^docker_bridge_dns_rule\(\) \{$|^reconcile_litellm_app_dns\(\) \{$/ { capture=1 }
  capture { print; if ($0 == "}") capture=0 }
' "$script" >"$work/function.sh"
# shellcheck disable=SC1091
source "$work/function.sh"
declare -F reconcile_litellm_app_dns >/dev/null || {
  echo 'Missing LiteLLM app DNS reconciler.' >&2
  exit 1
}

export litellm_app_dns_chain=HOMELAB_LITELLM_APP_DNS
export ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
fixture_containers=litellm
fixture_resolver=192.0.2.53
fixture_app_ip=198.51.100.3

docker() {
  test "$1" = ps || return 1
  printf '%s\n' "$fixture_containers"
}

container_resolver() {
  test "$1" = litellm || return 1
  printf '%s\n' "$fixture_resolver"
}

container_bridge_ip() {
  test "$1/$2" = litellm/homelab-services_ai_network || return 1
  printf '%s\n' "$fixture_app_ip"
}

resolve_bridge() {
  test "$1/$2" = homelab-services_ai_network/false || return 1
  printf '%s\n' 'br-ai 198.51.100.0/24'
}

resolve_uplink() {
  test "$1/$2/$3" = "$fixture_resolver/$fixture_app_ip/br-ai" || return 1
  printf '%s\n' eth0
}

reconcile_managed_chain() { printf '%s\n' "$@"; }
remove_managed_chain() { printf 'remove %s\n' "$1"; }

test "$(reconcile_litellm_app_dns)" = "$litellm_app_dns_chain
-i br-ai -o eth0 -s 198.51.100.3/32 -d 192.0.2.53/32 -p udp --dport 53 -j ACCEPT
-i br-ai -o eth0 -s 198.51.100.3/32 -d 192.0.2.53/32 -p tcp --dport 53 -j ACCEPT"
fixture_app_ip=198.51.100.7
test "$(reconcile_litellm_app_dns)" = "$litellm_app_dns_chain
-i br-ai -o eth0 -s 198.51.100.7/32 -d 192.0.2.53/32 -p udp --dport 53 -j ACCEPT
-i br-ai -o eth0 -s 198.51.100.7/32 -d 192.0.2.53/32 -p tcp --dport 53 -j ACCEPT"
fixture_app_ip=
test "$(reconcile_litellm_app_dns)" = "remove $litellm_app_dns_chain"
fixture_app_ip=198.51.100.7
fixture_resolver=
test "$(reconcile_litellm_app_dns)" = "remove $litellm_app_dns_chain"
fixture_resolver=invalid
if reconcile_litellm_app_dns >/dev/null 2>&1; then
  echo 'Expected an invalid resolver to be rejected.' >&2
  exit 1
fi
fixture_containers=litellm-ts
test "$(reconcile_litellm_app_dns)" = "remove $litellm_app_dns_chain"
printf '%s\n' 'LiteLLM app DNS forwarding tests passed.'
