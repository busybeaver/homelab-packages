#!/bin/bash
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

network=homelab-services_postgres_internal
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

metadata=$(docker network inspect --format '{{.Driver}} {{.Internal}} {{(index .IPAM.Config 0).Subnet}}' "$network")
read -r driver internal subnet <<<"$metadata"
if [[ $driver != bridge || $internal != true || ! $subnet =~ ^[0-9.]+/[0-9]+$ ]]; then
  printf 'Expected an IPv4 internal bridge for %s.\n' "$network" >&2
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
  -p tcp --dport 5432 -m state --state NEW
  -m comment --comment homelab-postgres-internal -j ACCEPT)

iptables -w 5 -S "$chain" >/dev/null
if iptables -w 5 -C "$chain" "${rule[@]}" 2>/dev/null; then
  if [[ $operation == remove ]]; then
    iptables -w 5 -D "$chain" "${rule[@]}"
    printf 'Removed PostgreSQL forwarding rule for %s.\n' "$bridge"
  fi
elif [[ $operation == apply ]]; then
  iptables -w 5 -I "$chain" 1 "${rule[@]}"
  printf 'Allowed same-bridge PostgreSQL traffic on %s (%s).\n' "$bridge" "$subnet"
fi
