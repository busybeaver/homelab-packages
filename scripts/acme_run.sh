#!/usr/bin/env bash
set -euo pipefail

# renovate: datasource=docker depName=neilpang/acme.sh versioning=docker
IMAGE_VERSION=3.1.8@sha256:7b891f6d5740b3bf3a428c23dc322bf66efd68d9691c5f9259c59b6e50fa1ec6

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

(($# > 0)) || die "Usage: bash acme_run.sh <acme.sh arguments>"
acme_home=${ACME_HOME:-${PWD}/output}
volume_base=${VOLUME_BASE_DIRECTORY:-${PWD}/volume_base_directory}
[[ "${acme_home}" = /* ]] || acme_home="${PWD}/${acme_home}"
[[ "${volume_base}" = /* ]] || volume_base="${PWD}/${volume_base}"

docker_args=(--rm --net=host --security-opt=no-new-privileges --env ACME_PACKAGED=1
  --volume "${acme_home}:/acme.sh"
  --volume "${volume_base}:/volume_base_directory")

for env_file in "${GLOBAL_ENV_FILE:-}" "${ENV_FILE:-}"; do
  [[ -n "${env_file}" ]] || continue
  [[ -f "${env_file}" && -r "${env_file}" ]] || die "Cannot read ACME environment file: ${env_file}"
  docker_args+=(--env-file "${env_file}")
done

(
  umask 077
  mkdir -p -- "${acme_home}"
)
mkdir -p -- "${volume_base}"
lock="${acme_home}/.homelab-acme-lock"
mkdir -- "${lock}" || die "Cannot acquire ACME lock: ${lock}"
trap 'rmdir -- "${lock}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
docker run "${docker_args[@]}" "neilpang/acme.sh:${IMAGE_VERSION}" "$@"
