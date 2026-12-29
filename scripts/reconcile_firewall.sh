#!/bin/bash
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

chain=FORWARD_FIREWALL
node_red_chain=HOMELAB_NODE_RED
node_red_network=homelab-services_node-red_bridge
# Keep the original lock so an older invocation and its replacement cannot overlap.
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

resolve_bridge() {
  local network=$1 expected_internal=$2
  local metadata driver internal subnet bridge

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

  printf '%s %s\n' "$bridge" "$subnet"
}

reconcile_same_bridge() {
  local network=$1 expected_internal=$2 port=$3
  local metadata bridge subnet
  local -a rule

  metadata=$(resolve_bridge "$network" "$expected_internal")
  read -r bridge subnet <<<"$metadata"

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

remove_node_red_rules() {
  if iptables -w 5 -C "$chain" -j "$node_red_chain" 2>/dev/null; then
    iptables -w 5 -D "$chain" -j "$node_red_chain"
  fi
  if iptables -w 5 -S "$node_red_chain" >/dev/null 2>&1; then
    iptables -w 5 -F "$node_red_chain"
    iptables -w 5 -X "$node_red_chain"
  fi
}

reconcile_node_red() {
  local networks endpoints app_ip sidecar_ip resolver metadata bridge uplink rules drop_line insert_jump=true
  local ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
  local -a backend dns

  networks=$(docker network ls --format '{{.Name}}')
  if ! grep -qxF -- "$node_red_network" <<<"$networks"; then
    remove_node_red_rules
    return
  fi
  endpoints=$(docker network inspect --format '{{range .Containers}}{{println .Name .IPv4Address}}{{end}}' "$node_red_network")
  app_ip=$(awk '$1 == "node-red" {sub(/\/.*/, "", $2); print $2}' <<<"$endpoints")
  sidecar_ip=$(awk '$1 == "node-red-ts" {sub(/\/.*/, "", $2); print $2}' <<<"$endpoints")
  if [[ -z $app_ip || -z $sidecar_ip ]]; then
    remove_node_red_rules
    return
  fi

  resolver=$(docker inspect --format '{{if eq (len .HostConfig.Dns) 1}}{{index .HostConfig.Dns 0}}{{end}}' node-red-ts)
  if [[ ! $app_ip =~ $ipv4 || ! $sidecar_ip =~ $ipv4 || ! $resolver =~ $ipv4 ||
    $app_ip == "$sidecar_ip" || $resolver == "$app_ip" || $resolver == "$sidecar_ip" ]]; then
    printf 'Expected distinct Node-RED container addresses and one IPv4 resolver.\n' >&2
    return 1
  fi

  metadata=$(resolve_bridge "$node_red_network" false)
  read -r bridge _ <<<"$metadata"
  uplink=$(ip -4 route get "$resolver" from "$sidecar_ip" iif "$bridge" | awk '
    NR == 1 {for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}
  ')
  if [[ ! $uplink =~ ^[a-zA-Z0-9_.-]+$ || $uplink == "$bridge" || $uplink == lo ]]; then
    printf 'Could not identify the Node-RED sidecar resolver uplink.\n' >&2
    return 1
  fi

  backend=(-i "$bridge" -o "$bridge" -s "$sidecar_ip/32" -d "$app_ip/32" -p tcp --dport 1880 -j ACCEPT)
  dns=(-i "$bridge" -o "$uplink" -s "$sidecar_ip/32" -d "$resolver/32" -p udp --dport 53 -j ACCEPT)
  if iptables -w 5 -C "$chain" -j "$node_red_chain" 2>/dev/null; then
    insert_jump=false
    if iptables -w 5 -C "$node_red_chain" "${backend[@]}" 2>/dev/null &&
      iptables -w 5 -C "$node_red_chain" "${dns[@]}" 2>/dev/null; then
      return 0
    fi
  else
    rules=$(iptables -w 5 -S "$chain")
    drop_line=$(awk -v chain="$chain" '
      /^-A / { n++ }
      $0 == "-A " chain " -j DROP" { print n; exit }
    ' <<<"$rules")
    if [[ -z $drop_line ]]; then
      printf 'Could not find the default DROP in %s.\n' "$chain" >&2
      return 1
    fi
  fi

  # Replace the dedicated chain on address changes while retaining all unrelated rules.
  {
    printf '*filter\n:%s - [0:0]\n' "$node_red_chain"
    printf -- '-A %s %s\n' "$node_red_chain" "${backend[*]}" "$node_red_chain" "${dns[*]}"
    printf 'COMMIT\n'
  } | iptables-restore --noflush --wait=5
  if [[ $insert_jump == true ]]; then
    iptables -w 5 -I "$chain" "$drop_line" -j "$node_red_chain"
  fi
  printf 'Allowed the Node-RED sidecar to reach its HTTP backend and DNS resolver.\n'
}

iptables -w 5 -S "$chain" >/dev/null
if [[ $operation == remove ]]; then
  remove_node_red_rules
fi
reconcile_same_bridge homelab-services_postgres_internal true 5432
if [[ ${ALLOW_LITELLM_FORWARDING:-} == TRUE ]]; then
  reconcile_same_bridge homelab-services_ai_network false 4000
fi
if [[ $operation == apply ]]; then
  reconcile_node_red
fi
