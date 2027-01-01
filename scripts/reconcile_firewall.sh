#!/bin/bash
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

chain=FORWARD_FIREWALL
node_red_chain=HOMELAB_NODE_RED
litellm_dns_chain=HOMELAB_LITELLM_DNS
litellm_app_dns_chain=HOMELAB_LITELLM_APP_DNS
open_webui_chain=HOMELAB_OPEN_WEBUI
beszel_chain=HOMELAB_BESZEL
magpie_chain=HOMELAB_MAGPIE
node_red_network=homelab-services_node-red_bridge
ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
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

remove_managed_chain() {
  local managed_chain=$1

  if iptables -w 5 -C "$chain" -j "$managed_chain" 2>/dev/null; then
    iptables -w 5 -D "$chain" -j "$managed_chain"
  fi
  if iptables -w 5 -S "$managed_chain" >/dev/null 2>&1; then
    iptables -w 5 -F "$managed_chain"
    iptables -w 5 -X "$managed_chain"
  fi
}

reconcile_managed_chain() {
  local managed_chain=$1 rule_spec rules drop_line insert_jump=true all_present=true
  local -a rule
  shift

  if iptables -w 5 -C "$chain" -j "$managed_chain" 2>/dev/null; then
    insert_jump=false
    for rule_spec; do
      read -r -a rule <<<"$rule_spec"
      if ! iptables -w 5 -C "$managed_chain" "${rule[@]}" 2>/dev/null; then
        all_present=false
        break
      fi
    done
    if [[ $all_present == true ]]; then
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
    printf '*filter\n:%s - [0:0]\n' "$managed_chain"
    for rule_spec; do
      printf -- '-A %s %s\n' "$managed_chain" "$rule_spec"
    done
    printf 'COMMIT\n'
  } | iptables-restore --noflush --wait=5
  if [[ $insert_jump == true ]]; then
    iptables -w 5 -I "$chain" "$drop_line" -j "$managed_chain"
  fi
  printf 'Reconciled rules in %s.\n' "$managed_chain"
}

container_resolver() {
  # Docker can report null when a container inherits the host's resolvers.
  docker inspect --format '{{with .HostConfig.Dns}}{{if eq (len .) 1}}{{index . 0}}{{end}}{{end}}' "$1"
}

resolve_uplink() {
  local resolver=$1 source_ip=$2 bridge=$3 uplink
  uplink=$(ip -4 route get "$resolver" from "$source_ip" iif "$bridge" | awk '
    NR == 1 {for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}
  ')
  if [[ ! $uplink =~ ^[a-zA-Z0-9_.-]+$ || $uplink == "$bridge" || $uplink == lo ]]; then
    printf 'Could not identify the DNS resolver uplink.\n' >&2
    return 1
  fi
  printf '%s\n' "$uplink"
}

docker_bridge_dns_rule() {
  local network=$1 source_ip=$2 resolver=$3 protocol=${4:-udp} metadata bridge uplink
  metadata=$(resolve_bridge "$network" false)
  read -r bridge _ <<<"$metadata"
  uplink=$(resolve_uplink "$resolver" "$source_ip" "$bridge")
  printf -- '-i %s -o %s -s %s/32 -d %s/32 -p %s --dport 53 -j ACCEPT\n' \
    "$bridge" "$uplink" "$source_ip" "$resolver" "$protocol"
}

container_bridge_ip() {
  docker inspect --format "{{with index .NetworkSettings.Networks \"$2\"}}{{.IPAddress}}{{end}}" "$1"
}

reconcile_node_red() {
  local networks endpoints app_ip sidecar_ip resolver metadata bridge uplink

  networks=$(docker network ls --format '{{.Name}}')
  if ! grep -qxF -- "$node_red_network" <<<"$networks"; then
    remove_managed_chain "$node_red_chain"
    return
  fi
  endpoints=$(docker network inspect --format '{{range .Containers}}{{println .Name .IPv4Address}}{{end}}' "$node_red_network")
  app_ip=$(awk '$1 == "node-red" {sub(/\/.*/, "", $2); print $2}' <<<"$endpoints")
  sidecar_ip=$(awk '$1 == "node-red-ts" {sub(/\/.*/, "", $2); print $2}' <<<"$endpoints")
  if [[ -z $app_ip || -z $sidecar_ip ]]; then
    remove_managed_chain "$node_red_chain"
    return
  fi

  resolver=$(container_resolver node-red-ts)
  if [[ ! $app_ip =~ $ipv4 || ! $sidecar_ip =~ $ipv4 || ! $resolver =~ $ipv4 ||
    $app_ip == "$sidecar_ip" || $resolver == "$app_ip" || $resolver == "$sidecar_ip" ]]; then
    printf 'Expected distinct Node-RED container addresses and one IPv4 resolver.\n' >&2
    return 1
  fi

  metadata=$(resolve_bridge "$node_red_network" false)
  read -r bridge _ <<<"$metadata"
  uplink=$(resolve_uplink "$resolver" "$sidecar_ip" "$bridge")
  reconcile_managed_chain "$node_red_chain" \
    "-i $bridge -o $bridge -s $sidecar_ip/32 -d $app_ip/32 -p tcp --dport 1880 -j ACCEPT" \
    "-i $bridge -o $uplink -s $sidecar_ip/32 -d $resolver/32 -p udp --dport 53 -j ACCEPT"
}

reconcile_litellm_dns() {
  local containers resolver sidecar_ip attachments network dns_rule

  containers=$(docker ps --format '{{.Names}}')
  if ! grep -qxF -- litellm-ts <<<"$containers"; then
    remove_managed_chain "$litellm_dns_chain"
    return
  fi

  # Before the updated Compose release, the sidecar inherits Docker's upstream resolvers.
  resolver=$(container_resolver litellm-ts)
  if [[ -z $resolver ]]; then
    remove_managed_chain "$litellm_dns_chain"
    return
  fi
  if [[ ! $resolver =~ $ipv4 ]]; then
    printf 'Expected an IPv4 DNS resolver for litellm-ts.\n' >&2
    return 1
  fi

  # Docker may choose either bridge as the default gateway after container recreation.
  sidecar_ip=$(docker exec litellm-ts ip -4 route get "$resolver" | awk '
    NR == 1 {for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}
  ')
  attachments=$(docker inspect --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name $network.IPAddress}}{{end}}' litellm-ts)
  network=$(awk -v ip="$sidecar_ip" 'NF == 2 && $2 == ip {print $1}' <<<"$attachments")
  if [[ ! $sidecar_ip =~ $ipv4 || $sidecar_ip == "$resolver" ||
    ($network != homelab-services_ai_network && $network != homelab-services_ts_egress) ]]; then
    printf 'Expected the LiteLLM sidecar DNS route to use one of its Compose bridges.\n' >&2
    return 1
  fi

  dns_rule=$(docker_bridge_dns_rule "$network" "$sidecar_ip" "$resolver")
  reconcile_managed_chain "$litellm_dns_chain" "$dns_rule"
}

reconcile_litellm_app_dns() {
  local network=homelab-services_ai_network
  local containers resolver app_ip udp_rule tcp_rule

  containers=$(docker ps --format '{{.Names}}')
  if ! grep -qxF -- litellm <<<"$containers"; then
    remove_managed_chain "$litellm_app_dns_chain"
    return
  fi

  resolver=$(container_resolver litellm)
  app_ip=$(container_bridge_ip litellm "$network")
  if [[ -z $resolver || -z $app_ip ]]; then
    remove_managed_chain "$litellm_app_dns_chain"
    return
  fi
  if [[ ! $resolver =~ $ipv4 || ! $app_ip =~ $ipv4 || $resolver == "$app_ip" ]]; then
    printf 'Expected distinct IPv4 addresses for LiteLLM and its resolver.\n' >&2
    return 1
  fi

  udp_rule=$(docker_bridge_dns_rule "$network" "$app_ip" "$resolver")
  tcp_rule=$(docker_bridge_dns_rule "$network" "$app_ip" "$resolver" tcp)
  reconcile_managed_chain "$litellm_app_dns_chain" "$udp_rule" "$tcp_rule"
}

reconcile_open_webui() {
  local backend_network=homelab-services_open-webui_internal
  local app_network=homelab-services_ai_network sidecar_network=homelab-services_ts_egress
  local containers resolver app_resolver app_ip sidecar_ip app_dns_ip sidecar_dns_ip
  local address metadata backend_bridge app_dns_rule sidecar_dns_rule

  containers=$(docker ps --format '{{.Names}}')
  if ! grep -qxF -- open-webui <<<"$containers" || ! grep -qxF -- open-webui-ts <<<"$containers"; then
    remove_managed_chain "$open_webui_chain"
    return
  fi

  # The bridge-only Compose release explicitly configures DNS on both containers.
  resolver=$(container_resolver open-webui-ts)
  if [[ -z $resolver ]]; then
    remove_managed_chain "$open_webui_chain"
    return
  fi
  app_resolver=$(container_resolver open-webui)
  if [[ ! $resolver =~ $ipv4 || $resolver != "$app_resolver" ]]; then
    printf 'Expected the same IPv4 DNS resolver for Open WebUI and its sidecar.\n' >&2
    return 1
  fi

  app_ip=$(container_bridge_ip open-webui "$backend_network")
  sidecar_ip=$(container_bridge_ip open-webui-ts "$backend_network")
  app_dns_ip=$(container_bridge_ip open-webui "$app_network")
  sidecar_dns_ip=$(container_bridge_ip open-webui-ts "$sidecar_network")
  for address in "$app_ip" "$sidecar_ip" "$app_dns_ip" "$sidecar_dns_ip"; do
    if [[ -z $address ]]; then
      remove_managed_chain "$open_webui_chain"
      return
    fi
    if [[ ! $address =~ $ipv4 || $address == "$resolver" ]]; then
      printf 'Expected IPv4 addresses for the Open WebUI bridge attachments.\n' >&2
      return 1
    fi
  done
  if [[ $app_ip == "$sidecar_ip" ]]; then
    printf 'Expected distinct Open WebUI and sidecar backend addresses.\n' >&2
    return 1
  fi

  metadata=$(resolve_bridge "$backend_network" true)
  read -r backend_bridge _ <<<"$metadata"
  app_dns_rule=$(docker_bridge_dns_rule "$app_network" "$app_dns_ip" "$resolver")
  sidecar_dns_rule=$(docker_bridge_dns_rule "$sidecar_network" "$sidecar_dns_ip" "$resolver")
  reconcile_managed_chain "$open_webui_chain" \
    "-i $backend_bridge -o $backend_bridge -s $sidecar_ip/32 -d $app_ip/32 -p tcp --dport 8080 -j ACCEPT" \
    "$app_dns_rule" "$sidecar_dns_rule"
}

reconcile_beszel() {
  local network=homelab-services_beszel-hub_bridge
  local containers resolver hub_resolver hub_ip sidecar_ip metadata bridge hub_uplink sidecar_uplink

  containers=$(docker ps --format '{{.Names}}')
  if ! grep -qxF -- beszel-hub <<<"$containers" || ! grep -qxF -- beszel-hub-ts <<<"$containers"; then
    remove_managed_chain "$beszel_chain"
    return
  fi

  hub_ip=$(container_bridge_ip beszel-hub "$network")
  sidecar_ip=$(container_bridge_ip beszel-hub-ts "$network")
  if [[ -z $hub_ip || -z $sidecar_ip ]]; then
    remove_managed_chain "$beszel_chain"
    return
  fi

  resolver=$(container_resolver beszel-hub-ts)
  hub_resolver=$(container_resolver beszel-hub)
  if [[ ! $resolver =~ $ipv4 || $resolver != "$hub_resolver" || ! $hub_ip =~ $ipv4 || ! $sidecar_ip =~ $ipv4 ||
    $hub_ip == "$sidecar_ip" || $resolver == "$hub_ip" || $resolver == "$sidecar_ip" ]]; then
    printf 'Expected distinct Beszel container addresses and one shared IPv4 resolver.\n' >&2
    return 1
  fi

  metadata=$(resolve_bridge "$network" false)
  read -r bridge _ <<<"$metadata"
  hub_uplink=$(resolve_uplink "$resolver" "$hub_ip" "$bridge")
  sidecar_uplink=$(resolve_uplink "$resolver" "$sidecar_ip" "$bridge")
  reconcile_managed_chain "$beszel_chain" \
    "-i $bridge -o $bridge -s $sidecar_ip/32 -d $hub_ip/32 -p tcp --dport 8090 -j ACCEPT" \
    "-i $bridge -o $hub_uplink -s $hub_ip/32 -d $resolver/32 -p udp --dport 53 -j ACCEPT" \
    "-i $bridge -o $sidecar_uplink -s $sidecar_ip/32 -d $resolver/32 -p udp --dport 53 -j ACCEPT"
}

reconcile_magpie() {
  local api_network=homelab-services_magpie_internal web_network=homelab-services_magpie_bridge
  local containers resolver sidecar_resolver litellm_ip gateway_ip web_ip sidecar_ip address
  local metadata api_bridge web_bridge app_dns_rule sidecar_dns_rule

  containers=$(docker ps --format '{{.Names}}')
  if ! grep -qxF -- magpie <<<"$containers" || ! grep -qxF -- magpie-ts <<<"$containers" ||
    ! grep -qxF -- litellm <<<"$containers"; then
    remove_managed_chain "$magpie_chain"
    return
  fi

  litellm_ip=$(container_bridge_ip litellm "$api_network")
  gateway_ip=$(container_bridge_ip magpie "$api_network")
  web_ip=$(container_bridge_ip magpie "$web_network")
  sidecar_ip=$(container_bridge_ip magpie-ts "$web_network")
  for address in "$litellm_ip" "$gateway_ip" "$web_ip" "$sidecar_ip"; do
    if [[ -z $address ]]; then
      remove_managed_chain "$magpie_chain"
      return
    fi
    if [[ ! $address =~ $ipv4 ]]; then
      printf 'Expected IPv4 addresses for the Magpie bridge attachments.\n' >&2
      return 1
    fi
  done

  resolver=$(container_resolver magpie)
  sidecar_resolver=$(container_resolver magpie-ts)
  if [[ ! $resolver =~ $ipv4 || $resolver != "$sidecar_resolver" ||
    $resolver == "$web_ip" || $resolver == "$sidecar_ip" ||
    $litellm_ip == "$gateway_ip" || $web_ip == "$sidecar_ip" ]]; then
    printf 'Expected distinct Magpie endpoints and one shared IPv4 resolver.\n' >&2
    return 1
  fi

  metadata=$(resolve_bridge "$api_network" true)
  read -r api_bridge _ <<<"$metadata"
  metadata=$(resolve_bridge "$web_network" false)
  read -r web_bridge _ <<<"$metadata"
  app_dns_rule=$(docker_bridge_dns_rule "$web_network" "$web_ip" "$resolver")
  sidecar_dns_rule=$(docker_bridge_dns_rule "$web_network" "$sidecar_ip" "$resolver")
  reconcile_managed_chain "$magpie_chain" \
    "-i $api_bridge -o $api_bridge -s $litellm_ip/32 -d $gateway_ip/32 -p tcp --dport 3425 -j ACCEPT" \
    "-i $web_bridge -o $web_bridge -s $sidecar_ip/32 -d $web_ip/32 -p tcp --dport 3430 -j ACCEPT" \
    "$app_dns_rule" "$sidecar_dns_rule"
}

iptables -w 5 -S "$chain" >/dev/null
if [[ $operation == remove ]]; then
  remove_managed_chain "$node_red_chain"
  remove_managed_chain "$litellm_dns_chain"
  remove_managed_chain "$litellm_app_dns_chain"
  remove_managed_chain "$open_webui_chain"
  remove_managed_chain "$beszel_chain"
  remove_managed_chain "$magpie_chain"
fi
reconcile_same_bridge homelab-services_postgres_internal true 5432
if [[ ${ALLOW_LITELLM_FORWARDING:-} == TRUE ]]; then
  reconcile_same_bridge homelab-services_ai_network false 4000
fi
if [[ $operation == apply ]]; then
  reconcile_node_red
  reconcile_litellm_dns
  reconcile_litellm_app_dns
  reconcile_open_webui
  reconcile_beszel
  reconcile_magpie
fi
