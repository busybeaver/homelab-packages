#!/usr/bin/env bash
set -euo pipefail

if [[ "${DEBUG_SCRIPT:-}" == [Tt][Rr][Uu][Ee] ]]; then
  set -x
fi

socket=/var/run/docker.sock
group=docker-sock-users

if [[ ! -S "${socket}" || -L "${socket}" ]]; then
  printf 'Expected a Docker socket at %s\n' "${socket}" >&2
  exit 1
fi

# Docker socket access grants control of the Docker host. Preserve the socket mode.
if ((EUID == 0)); then
  chgrp -h -- "${group}" "${socket}"
else
  sudo -- chgrp -h -- "${group}" "${socket}"
fi
printf 'Set %s group to %s\n' "${socket}" "${group}"
