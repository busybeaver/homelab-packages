# HomeLab: Packages, Services, and Applications

Building, packaging, and publishing services and applications for the personal HomeLab.

**Note:** The original licenses of all services/packages below stay untouched/intact. Please refer to the websites/repositories of each service to get more information about the respective licenses.

## Target Systems/Environments

- [Ubuntu Core](https://ubuntu.com/core) ([Snap Packages](https://snapcraft.io/))
- [Docker](https://www.docker.com/) ([Images](https://hub.docker.com/))

## Snap Packages

_Update 2024-03-04:_ Temporary unmaintained since those currently aren't used anymore in the local setup/environment.

Published to the [Snapcraft store](https://snapcraft.io/) (right now privately/unlisted).

- HashiCorp [Nomad](https://www.nomadproject.io/)
- HashiCorp [Consul](https://www.consul.io/)

_Note:_ Canonical provides a HashiCorp [Vault snap package](https://snapcraft.io/vault), so no need to build/create it.

## Docker Images

Docker images are pushed/published to GitHub packages (the ghcr.io registry) within this repository.

- A modified [HomeAssistant](https://www.home-assistant.io/) version that can be run as non-root user
- A [Caddy](https://caddyserver.com/) server bundling multiple plugins and the possibility to run against port 80 and 443 as non-root user
- A minimal act runner environment with Python 3 installed
- A modified [Homebridge](https://homebridge.io) version that has already a couple of plugins build in so it can be run in a read-only filesystem with a non-root user on privileged ports.
- A custom [Node-RED](https://nodered.org) version that has already a couple of plugins build in so it can be run in a read-only filesystem with a non-root user on privileged ports.
- A [Uptime Kuma](https://uptime.kuma.pet) version that allows running the services on port 80 and 443 as non-root user.

## Scripts

### Update the maintenance scripts

Run `bash /absolute/path/to/download_scripts.sh` with `CHECKOUT_DIRECTORY` set to the installation directory.
Provision the project public key through a trusted channel at `CHECKOUT_DIRECTORY/public_key/cosign.pub` first.
Set `PUBLIC_KEY_DIRECTORY` to use a different key directory and `SCRIPTS_DIRECTORY` to use a different installation directory.
The updater needs Bash, Git, Docker and `sha256sum`. It verifies the signed manifest with the provisioned key and
publishes the flat set of shell scripts listed in the manifest. Use a dedicated scripts directory and keep the key outside it.
`SKIP_VERIFICATION=TRUE` is an explicit signature bypass. Checksums are still checked.

### Deploy a signed Compose release

Set `CHECKOUT_DIRECTORY` to the deployment directory. Use a separate directory for each Compose project and put
the project's `.env` file there. Provision the project public key as above, refresh Sigstore trust material once,
and schedule the refresh daily as the deployment user.

```bash
export CHECKOUT_DIRECTORY=/absolute/path/to/deployment
bash /absolute/path/to/homelab-packages/scripts/refresh_sigstore_trusted_root.sh
bash /absolute/path/to/homelab-packages/scripts/download_docker_compose.sh
```

Set `TRUSTED_ROOT_DIRECTORY` to the same absolute directory in both tasks to override the default
`.sigstore-trust` directory. The refresh uses host networking for Sigstore TUF. A failed refresh preserves the
previous root. The release bundle is verified offline, and HomeLab image references must include a SHA-256 digest.
Image verification and the availability check contact the registry. The image verifier uses Docker’s bridge network
by default. Set `COSIGN_IMAGE_NETWORK=host` in the deployment task if bridge networking cannot reach the registry.
The image verifier then shares the NAS network, including access to host-local services. Release bundle verification
still runs with `--network none`.

The downloader supports `docker-compose` and the `docker compose` plugin. `RELEASE_REPOSITORY` and
`RELEASE_TARGET` select the signed release source and asset, defaulting to `busybeaver-homelab/services` and
`homelab`. The default pair keeps its existing `.deployed-release` marker. Other pairs record their tags under
`.deployed-releases/` and use the legacy marker as a rollback floor when migrating an existing Compose file. Set `SHOW_COMPOSE_LOGS=TRUE` to include recent container logs in scheduler output.

If Compose reports a startup error, the script restores the previous YAML and leaves the release marker unadvanced.
Inspect the running stack after a failure because Compose can make partial runtime changes before returning an error.
If an interrupted job leaves a lock directory behind, first confirm the job has exited and recover any staged files
named by the error before removing the lock.

### Issue and renew certificates

Run `acme_init.sh` with `ROOT_DOMAIN` and one or more service flags set to `TRUE`.
The flags are `INIT_SYNOLOGY`, `INIT_FRITZ_BOX`, `INIT_ADGUARD`, `INIT_UPTIME_KUMA`, `INIT_HOMEBRIDGE`,
`INIT_N8N`, and `INIT_NODE_RED`. The default config location is `$HOME/homelab-packages-config`.
Override it with `HOMELAB_PACKAGES_CONFIG_FOLDER`. Set `VOLUME_BASE_DIRECTORY` to the same absolute service
data directory for initialization and the scheduled `acme_cron.sh` task.

Keep Cloudflare credentials in `env_files/cf.env` under the config directory. Initialization also loads the
selected service's env file, such as `env_files/syno.env` or `env_files/adguard.env`. Each local certificate
deployment needs the service user and `DOCKER_USER_GROUP`. Rerun initialization for AdGuard, Uptime Kuma, and
Node-RED to replace previously saved certificate-copy hooks. Pass additional issue options as script arguments to
preserve quoted values. The legacy `ADDITIONAL_ARGUMENTS` variable splits on whitespace.

The renewal wrapper leaves TLS verification enabled. For Synology deployments over HTTPS, set
`SYNO_SCHEME=https`, the HTTPS port, and a hostname that matches the certificate in `env_files/syno.env`.
The upstream Synology hook defaults to HTTP when no scheme is configured. `ACME_DEPLOY_INSECURE=TRUE` is a
one-time Synology deploy option for bootstrapping with a self-signed certificate. The pinned upstream Fritz!Box
hook disables endpoint certificate validation internally, including when invoked during renewal.

### Reconcile Docker firewall rules on DSM

Install [`reconcile_firewall.sh`](scripts/reconcile_firewall.sh) through the signed maintenance-script updater.
Run it as root from DSM Task Scheduler and schedule the task to repeat throughout the day so it restores rules
after a reboot or firewall reload. Use this command with the installed scripts path:

```bash
/bin/bash /absolute/path/to/scripts/reconcile_firewall.sh apply
```

Existing tasks using `reconcile_postgres_firewall.sh` can keep that command. The signed update installs a
compatibility wrapper that passes the arguments and environment to the new script.

- **PostgreSQL** allows TCP 5432 only within the internal database bridge. The rule does not publish a host port.
- **Node-RED** allows the sidecar to reach the app on TCP 1880 and its configured DNS resolver on UDP 53.
  The script discovers the current container addresses and interfaces. It removes its Node-RED rules if
  the dedicated bridge or either container attachment is absent. DSM's LAN firewall rule still controls
  access to the published Node-RED port.
- **LiteLLM** allows UDP and TCP 53 from the app to its configured IPv4 resolver. The TCP rule allows DNS
  servers to return truncated UDP replies and have LiteLLM retry over TCP. Both rules use the current app
  address on the AI bridge. The sidecar keeps UDP 53 on its current outbound Docker bridge.
  The same-bridge TCP 4000 rule remains optional. Set `ALLOW_LITELLM_FORWARDING=TRUE` when it is needed.
- **Open WebUI** allows the sidecar to reach the app on TCP 8080 over their private bridge. The app and sidecar
  can reach their configured IPv4 resolver on UDP 53 over their respective outbound bridges. These rules
  activate with the bridge-only services release and are removed if the container attachments disappear.
- **Beszel Hub** allows the sidecar to reach the hub on TCP 8090 over their dedicated bridge. Both containers
  can reach their configured IPv4 resolver on UDP 53. These rules activate with the bridge-only services release.
  DSM's LAN firewall rule controls access to the published hub port.
- **Magpie** allows TCP 3425 from LiteLLM on the private inference bridge and TCP 3430 from the Magpie sidecar
  on the separate administration bridge. It permits UDP 53 to the configured resolver for Magpie and its
  sidecar. The host publishes neither service port. The rules are removed if the required containers or
  attachments disappear.

To remove the managed rules, disable the task and run the same command with `remove` instead of `apply`.
Use the same value of `ALLOW_LITELLM_FORWARDING` if you enabled the optional rule.

### Install Doppler or adjust DSM host configuration

- `doppler_init.sh` installs the pinned Doppler CLI in `/usr/local/bin` on Linux x86-64 or ARM64.
  It requires GnuPG and verifies the downloaded archive against Doppler's pinned signing key before extracting it.
- `free_port.sh` changes the default DSM nginx ports to `HTTP_PORT` and `HTTPS_PORT`, which default to 81 and 444.
  Run it as root on DSM. Keep a separate template backup before the first run. Automatic backups default to
  `/volume1/apps/free_ports/backup`, which should be controlled by the administrator. Optional retention with
  `DELETE_OLD_BACKUPS=true` applies to the script's new `nginx-*` backup directories.
- `update_docker_socks.sh` sets the group of `/var/run/docker.sock` to the existing `docker-sock-users` group.
  Membership grants control of the Docker host. The script preserves the socket mode.

## Setup

The tooling and the tasks of this repository are defined in [`mise.toml`](mise.toml); the tools are locked with their
checksums in [`mise.lock`](mise.lock). Install [mise](https://mise.jdx.dev) (on macOS: `brew install mise`), then set up
the repository:

```shell
# installs the tools and the git hooks
mise run init
# only to build the snaps: installs snapcraft and multipass with brew (macOS only; on other operating systems install
# these manually)
mise run install:snap
```

The pre-commit hook formats the changed files with oxfmt and runs `mise run check:actions` for changed workflows.

## Development

For a list of available tasks, run `mise tasks` within the Git repository. `mise run check` runs the checks of the CI
locally: formatting, Markdown, Dockerfiles, EditorConfig and secrets; it lints and audits the workflows (actionlint,
zizmor) and tests the CI scripts. `mise run commit <type> <message> [scope]` creates a conventional commit with
[cocogitto](https://docs.cocogitto.io); the commit-msg hook verifies the commit messages with it as well.

Pull requests merge only with green required checks; `CI Gate` aggregates the jobs of the Docker CI, so its matrix can
change without touching the branch protection.

`mise run ci` runs the GitHub Actions CI flow locally with [act](https://github.com/nektos/act).
