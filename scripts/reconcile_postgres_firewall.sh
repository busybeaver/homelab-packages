#!/bin/bash
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

chain=FORWARD_FIREWALL
lock=/var/run/homelab-postgres-firewall.lock

if [[ $EUID -ne 0 ]]; then
  printf 'Run this helper as root.\n' >&2
  exit 1
fi

operation=${1:-apply}
case "$operation" in
apply | remove) ;;
*)
  printf 'Usage: %s [apply|remove]\n' "$0" >&2
  exit 2
  ;;
esac

if ! mkdir "$lock" 2>/dev/null; then
  printf 'Could not acquire %s\n' "$lock" >&2
  exit 1
fi
trap 'rmdir "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

reconcile_rule() {
  local network=$1 expected_internal=$2 port=$3
  local metadata driver internal subnet bridge
  local -a rule

  metadata=$(docker network inspect --format '{{.Driver}} {{.Internal}} {{(index .IPAM.Config 0).Subnet}}' "$network")
  read -r driver internal subnet <<<"$metadata"
  if [[ $driver != bridge || $internal != "$expected_internal" || ! $subnet =~ ^[0-9.]+/[0-9]+$ ]]; then
    printf 'Expected an IPv4 bridge for %s with internal=%s.\n' "$network" "$expected_internal" >&2
    exit 1
  fi

  bridge=$(ip -4 route show | awk -v subnet="$subnet" '
    $1 == subnet {
      for (field = 2; field < NF; field++)
        if ($field == "dev") print $(field + 1)
    }
  ' | sort -u)
  if [[ ! $bridge =~ ^[a-zA-Z0-9_.-]+$ || ! -d /sys/class/net/$bridge/bridge ]]; then
    printf 'Could not identify one Linux bridge for %s (%s).\n' "$network" "$subnet" >&2
    exit 1
  fi

  rule=(-i "$bridge" -o "$bridge" -s "$subnet" -d "$subnet"
    -p tcp --dport "$port" -m state --state NEW -j ACCEPT)

  if iptables -w 5 -C "$chain" "${rule[@]}" 2>/dev/null; then
    if [[ $operation == remove ]]; then
      iptables -w 5 -D "$chain" "${rule[@]}"
      printf 'Removed TCP port %s forwarding rule for %s.\n' "$port" "$bridge"
    fi
  elif [[ $operation == apply ]]; then
    iptables -w 5 -I "$chain" 1 "${rule[@]}"
    printf 'Allowed same-bridge TCP port %s on %s (%s).\n' "$port" "$bridge" "$subnet"
  fi
}

iptables -w 5 -S "$chain" >/dev/null
reconcile_rule homelab-services_postgres_internal true 5432
if [[ ${ALLOW_LITELLM_FORWARDING:-} == TRUE ]]; then
  reconcile_rule homelab-services_ai_network false 4000
fi
