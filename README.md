# whctl

A standalone Bash CLI for running a local Wormhole devnet on Minikube and managing independent Algorand chains with AlgoKit LocalNet. Use it to start and stop environments, find RPC endpoints, and verify real devnet transactions.

## Run LocalNets with Docker

On **Apple Silicon**, start Docker Desktop for Mac with Linux containers and enable the default Docker socket. On **Ubuntu AMD64**, install Docker Engine with the Compose plugin and configure your user to access Docker. Use a local daemon with `/var/run/docker.sock`, recent Compose v2 or later and Engine 28+ for bridge gateway priorities. Verify with `docker info` and `docker compose version`. The wrapper uses standard shell utilities. Python, AlgoKit and the blockchain tools run in containers.

Choose the [direct Docker Compose workflow](#run-directly-with-docker-compose) or install the optional `whctl` shortcut. Run either from the checkout as your regular user.

### Install the optional shortcut

```sh
docker compose build
./scripts/install.sh
export PATH="$HOME/.local/bin:$PATH"  # also add to your shell profile if needed
whctl doctor
```

The installer links to this checkout. Keep it in place. If `~/.local/bin/whctl` already exists, use `whctl-docker` instead. Check `command -v whctl` for other installations on PATH. You can also run `./scripts/whctl-docker` directly after preparing the directories below.

Each invocation starts a disposable manager with no published ports and no network access except the mounted Docker socket. The manager uses Compose against the host daemon to manage sibling containers. It runs as your UID/GID with the socket group added. The wrapper forwards arguments and exit codes, disables TTY allocation for pipelines and keeps stdout available for scripts. Destructive commands require a terminal confirmation or explicit `--yes`.

**Treat Docker socket access as administrator access to the host.** Anyone who controls the manager, its image, scripts or Compose inputs can run containers and mount host files. Use a trusted checkout and trusted chain configurations. Never mount this socket into ordinary applications. The image build copies only `whctl.sh` from the checkout. No host Docker credentials or Kubernetes config are mounted.

### Run directly with Docker Compose

You can skip `install.sh` and leave your PATH unchanged. Run direct Compose commands from the repository root so `PWD` points to the checkout. Create the two host directories and build the image once. If you use custom storage paths in `.env` or your shell, substitute those directories below.

```sh
(umask 077 && mkdir -p storage/state storage/algokit)
docker compose build whctl
```

In each new terminal, set the user and socket group so the manager can write your files and reach Docker.

```sh
export WHCTL_UID="$(id -u)"
export WHCTL_GID="$(id -g)"
case "$(uname -s)" in
  Darwin) export WHCTL_SOCKET_GID=0 ;;
  Linux)  export WHCTL_SOCKET_GID="$(stat -Lc %g /var/run/docker.sock)" ;;
esac

docker compose run --rm whctl doctor
docker compose run --rm whctl status
```

For LocalNet commands throughout this guide, replace the leading `whctl` with `docker compose run --rm whctl`. For example, create a new chain and check its endpoints. If `dev` already exists, skip creation and use `start algorand dev` if stopped.

```sh
docker compose run --rm whctl create algorand dev --network rwa-dev-chain
docker compose run --rm whctl health algorand dev
docker compose run --rm whctl ports dev
```

`--rm` removes only the temporary manager after each command. The chain keeps running and its data persists. For scripts and pipelines, disable TTY allocation with `docker compose run --rm -T whctl status`. Keep the terminal attached for interactive confirmations.

Direct Compose runs skip the wrapper's automatic updates. To refresh the manager and AlgoKit manually, run `docker compose build --pull --no-cache whctl`.

### Optional readiness checks

By default, `create`, `start` and `restart` return after requesting startup and configuring networking. You can skip a separate wait. Use `health algorand dev` for a one-time check. When the next step needs a ready chain, add `--wait` to a named operation.

```sh
docker compose run --rm whctl create algorand dev --network rwa-dev-chain --wait
docker compose run --rm whctl start algorand dev --wait
docker compose run --rm whctl restart algorand dev --wait
```

Choose the command for your situation. If `dev` already exists, `start algorand dev --wait` also works on a running chain and preserves its containers. The same flag works with `chain create`, `chain start` and `chain restart` for one named chain. It cannot be combined with `--no-start`.

The readiness check polls algod, KMD, Indexer and node status for up to 180 seconds after startup. A timeout returns exit code 124 and leaves the chain in place. Check `status algorand dev`, `health algorand dev` or `logs dev` before retrying. For a custom deadline or a chain started earlier, the standalone command remains available, for example `docker compose run --rm whctl wait algorand dev 60`.

### Two independent chains

```sh
whctl create algorand dev --network rwa-dev-chain --wait
whctl status algorand dev
whctl health algorand dev
whctl ports dev
whctl wallet list dev
whctl wallet faucet dev
whctl wallet create dev alice
whctl stop algorand dev
whctl start algorand dev --wait
whctl restart algorand dev --wait

whctl create algorand test --network rwa-test-chain --wait
whctl chain genesis
whctl share dev --network rwa-dev-chain
```

Each chain gets its own Compose project, private network and randomized genesis template. `ports` reports Docker-assigned **host** loopback ports. The manager executes health, genesis and smoke RPCs from algod, using the project's service DNS for Indexer. Wallet operations use the chain's own `goal` and algod. Health is read-only. Smoke sends a real devnet transaction.

The Docker manager leaves new chains private by default. `--network` creates or reuses a named bridge and saves it in the chain's `.whctl-network`. Start, restart and reset restore the RPC attachments. Use distinct bridges to isolate chains. Choosing the same bridge or setting a common `WHCTL_SHARED_NETWORK` allows shared access. An explicitly empty variable disables automatic sharing, including saved settings. Changing defaults does not detach existing endpoints. Use `share NAME --network NETWORK` to switch. See [bridge behavior](#bridge-behavior-and-native-wormhole-networking) for alias checks and recovery.

### Applications and containerized Codex

RPC clients only need membership in the appropriate bridge. For an existing container use `docker network connect rwa-dev-chain my-app`. For another Compose project, create the chain first and reference its bridge as external.

```yaml
services:
  app:
    image: your-app
    networks: [default, dev]
networks:
  dev:
    external: true
    name: rwa-dev-chain
```

| Service | Endpoint on rwa-dev-chain |
| --- | --- |
| Algod | `http://dev-algod:8080` |
| KMD | `http://dev-algod:7833` |
| Indexer | `http://dev-indexer:8980` |

Only connect trusted local clients. KMD can access unencrypted development wallets. Keep key-export commands out of logs and automated transcripts.

For an explicitly authorized **management** container such as a dedicated Codex environment, install only Docker CLI and Compose in that environment. Build the manager and prepare the host directories using either setup above. For example, on Linux, with the current directory at the checkout and the default directories, start the trusted image with these options.

```sh
docker run --rm -it --user "$(id -u):$(id -g)" \
  --group-add "$(stat -Lc %g /var/run/docker.sock)" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$PWD:/opt/whctl:ro" \
  --tmpfs /opt/whctl/storage \
  -e WHCTL_STATE="$PWD/storage/state" \
  -e WHCTL_ALGOKIT_HOME="$PWD/storage/algokit" \
  trusted-codex-image
```

On Docker Desktop for Mac replace the `--group-add` argument with `--group-add 0`. Use an image that supports your UID and give it a writable home. Inside, invoke `/opt/whctl/scripts/whctl-docker status` or link the wrapper into PATH as `whctl`. Adapt the two paths to the actual absolute **host** directories. The daemon binds them into the manager. The trusted container needs no direct data mounts. Use a dedicated clean checkout without secrets. This grants full daemon access even when the checkout is read-only. For narrower authorization, run approved wrapper commands from host automation and give Codex only RPC connectivity.

### Storage, migration and recovery

Docker stores configuration and CLI state under `storage/` in this checkout. Git ignores runtime files there and Docker excludes them from the image. Back up this directory before deleting the checkout or running `git clean -fdx`. Moving the checkout changes the absolute paths used by existing Docker projects.

**Upgrading from the home-directory defaults?** Existing files stay where they are. To keep managing those chains, set both original paths in the checkout's `.env` before running commands. For example, for the previous defaults use the following settings, adjusting for any custom XDG paths.

```dotenv
WHCTL_STATE=${HOME}/.local/state/whctl
WHCTL_ALGOKIT_HOME=${HOME}/.config/algokit
```

The installer creates missing default directories with private permissions. The wrapper loads Compose settings from the checkout's optional `.env` (copy `.env.example`). Exported shell variables take precedence. The installer reads shell variables only. If using custom paths in `.env`, create those directories yourself with `umask 077` and `mkdir -p` before first use. Use dedicated absolute, physical paths without symlinks, visible to Docker Desktop file sharing.

- `WHCTL_ALGOKIT_HOME` defaults to `storage/algokit`. Each `sandbox_NAME` holds Compose files, genesis template, scratch data and bridge selection.
- `WHCTL_STATE` defaults to `storage/state`. Keep this identical across callers for shared lifecycle locks, active wallet chain and diagnostics. Use `whctl diagnostics` with its default destination or a new subdirectory of a mounted path. Other container files disappear on exit.
- Both directories are mounted at **the same absolute paths** inside the manager. Relative sibling binds resolve on the daemon host, and existing Compose working-directory labels continue to match. Remote Docker contexts and different host paths are unsupported.
- To adopt native chains, use the same daemon, directories and network settings. Run `whctl chain list`, `whctl chain preflight dev` and `whctl status algorand dev` first. Use `start` for a stopped chain. Existing running containers are reused. Never run `create` or `reset` as a migration step. Native default bridge users can explicitly set `WHCTL_SHARED_NETWORK` to their existing bridge.

**Data retention.** Stop, start, restart, sharing, manager removal and image upgrades preserve chain data. `reset algorand NAME` permanently deletes the chain's containers, volumes, wallet data and scratch directory, then starts fresh with the saved configuration. `remove algorand NAME` also deletes its configuration. Omitting NAME targets all discovered LocalNets. Custom application bridges remain. Avoid Docker pruning and manual Compose teardown of chain projects.

For a consistent backup, stop each chain, archive both mounted directories securely and snapshot the stopped Docker data including container writable layers and named or anonymous volumes. The generated template can keep ledger and wallet data inside containers. Config files alone cannot restore these. For recovery restore the matching Docker snapshot and directories at their original paths on an isolated host, verify project identities and run `start`, `wait` and `chain genesis` before reconnecting clients.

### Automatic updates

Only creating a LocalNet needs AlgoKit. On `whctl create algorand NAME` or `whctl chain create NAME`, the host wrapper checks the local manager image's creation date. If missing or older than today (UTC), it pulls the current base images and rebuilds the manager, refreshing the AlgoKit installation even if the bases are unchanged. A successful build lasts for the rest of that UTC day. A failed build warns and uses the existing local image if available. No background service runs. Status, health, wallet commands and existing-chain lifecycle commands never trigger updates.

```sh
whctl update                  # Force a fresh manager build now
whctl doctor                  # Check the installed AlgoKit version
export WHCTL_AUTO_UPDATE=0    # Optional shell setting to skip automatic builds
```

The wrapper reads `WHCTL_AUTO_UPDATE` from the calling process. Direct Compose runs bypass this check. For CI or reproducibility, optionally set `ALGOKIT_VERSION=2.10.2` in the checkout's `.env` and run `whctl update`. Remove that line and rebuild to follow stable releases again.

The Dockerfile uses the current [Docker CLI image](https://github.com/docker-library/official-images/blob/master/library/docker) and [Python slim image](https://github.com/docker-library/official-images/blob/master/library/python). The CLI image provides the Docker client and Compose plugin. Upgrading the host daemon is a separate operation. The latest Python runs whctl's Python helpers. [AlgoKit](https://pypi.org/project/algokit/) 2.10.2 requires Python 3.10 through 3.14, so its virtual environment uses Debian's system Python. Pip selects the latest compatible stable version by default. The build exercises the required template functions before replacing the local image.

Updates build the current trusted checkout and download dependencies that will run with Docker socket access. They never pull Git changes, rewrite existing chain configurations, upgrade running blockchain services or modify Wormhole. Floating tags can change between builds. Use the opt-out above on hosts that require reviewed upgrades.

### Troubleshooting and upgrades

- If creation reports `Cannot import AlgoKit Python templates` with an older image, rebuild from the updated checkout with `docker compose build whctl`. Run `docker compose run --rm whctl doctor` and `docker compose run --rm whctl chain list` before retrying creation for a missing chain. The old image could leave a root-owned AlgoKit log in the manager's temporary home.

- For socket errors check the current Docker context, socket permissions and Docker Desktop's default socket setting. Use the wrapper for UID and group detection. Direct `docker compose run --rm whctl status` defaults to UID/GID 1000 and socket group 0. Set `WHCTL_UID`, `WHCTL_GID` and `WHCTL_SOCKET_GID` for direct runs.
- For missing binds or permission errors inspect `docker compose config` locally, verify the two directories exist and are writable by your user, and check Desktop file sharing. For identity mismatches restore the original absolute path and daemon. Avoid deleting containers to bypass checks.
- For startup failures check `whctl logs dev 50` and `docker network inspect rwa-dev-chain`. A partial project requires inspection. Retry `whctl start algorand dev` after resolving the cause. Review logs and diagnostics for secrets before sharing.
- After updating the checkout run `whctl update` (equivalent to `docker compose build --pull --no-cache whctl`). To uninstall, verify the installed path is the wrapper symlink with `ls -l`, unlink only that symlink and optionally run `docker image rm whctl-cli:local`. Keep chain containers, volumes, configs and state.

**Wormhole stays native on Linux.** A one-shot container cannot supervise host Tilt PIDs, reuse host registry loopback, or safely manage the host Minikube context. Installing those binaries in another target alone would leave those problems unresolved. Use native `./whctl.sh` for Wormhole, combined lifecycle commands, bootstrap and Kubernetes operations. The manager accepts `WHCTL_PROFILE`, `WHCTL_NAMESPACE` and `WHCTL_REPO` but does not mount the checkout or kubeconfig. Its dashboard disk view is container-local. General status and health skip unavailable Minikube, and strict combined health requires it.

## Native Linux requirements

| Use | Tools |
| --- | --- |
| Run the CLI on Linux | Bash 4.3+, GNU coreutils, Python 3, curl, and flock |
| Manage AlgoKit LocalNets | Docker Engine, Docker Compose v2, and AlgoKit for generating new configs |
| Run Wormhole | Docker Engine, Minikube, kubectl, Tilt, and a Wormhole checkout. `bootstrap` also uses Git |
| Develop and test whctl | Node.js 22.18+ and the `script` utility from util-linux |

Run `./whctl.sh doctor` to check the current host. For new LocalNets, the AlgoKit installation must expose its Python templates through the CLI's Python environment.

## Run or install

`whctl.sh` contains the entire CLI. Copy it to any directory on a supported Linux host. If copying drops the executable bit, restore it with `chmod +x whctl.sh`.

```sh
./whctl.sh help
./whctl.sh install                 # Optional. Installs to ~/.local/bin/whctl
```

## Start an Algorand LocalNet

```sh
./whctl.sh create algorand dev --wait
./whctl.sh ports dev
```

Each named LocalNet gets a separate genesis and Docker-assigned loopback ports. Rerun `ports dev` after a restart to get the current endpoints. `wait algorand dev` checks algod, KMD, Indexer, and the node. It returns exit code 124 on timeout.

```sh
./whctl.sh status algorand
./whctl.sh logs dev 50
./whctl.sh stop algorand dev
./whctl.sh start algorand dev
```

## Start the Wormhole devnet

Use the native Linux CLI for this workflow. The [upstream devnet guide](https://github.com/wormhole-foundation/wormhole/blob/main/DEVELOP.md) and [Tiltfile](https://github.com/wormhole-foundation/wormhole/blob/main/Tiltfile) define how to build the component images and deploy their Kubernetes workloads. whctl manages the dedicated Minikube profile, runs Tilt from that checkout and queries Kubernetes for status and health. Keep the upstream images and manifests together at a reviewed Git revision. Avoid a second Compose deployment of the same services.

If you need a checkout, `./whctl.sh bootstrap` clones Wormhole into the configured repository directory. Set `WHCTL_REPO` to use an existing checkout outside `~/wormhole`.

```sh
export WHCTL_REPO="$HOME/wormhole"
export WHCTL_PROFILE=wormhole
export WHCTL_NAMESPACE=wormhole
./whctl.sh bootstrap
./whctl.sh start wormhole
./whctl.sh status wormhole
./whctl.sh health wormhole
```

`start` starts the Minikube profile and launches Tilt in the background when it finds the Tiltfile and the Guardian workload is absent. Tilt uses the configured Minikube profile as its kubectl context. View build and deployment logs in the Tilt web UI at `http://localhost:10350/`.

By default whctl requests one Guardian and the upstream Algorand workload with `--algorand --num=1`. Tilt up and down both receive `--namespace=` from `WHCTL_NAMESPACE`. Use this variable for namespace changes. Custom arguments after `devnet-up --` replace the component defaults. Keep the same profile, namespace and checkout for teardown. Some upstream tests assume the default namespace.

The Guardian watches Wormhole's own Algorand workload. Sharing a Docker bridge provides RPC reachability only. To connect a separate LocalNet to Wormhole, first deploy compatible bridge contracts there and configure the Guardian watcher with the correct app ID and reachable algod and Indexer endpoints. The CLI does not perform that registration.

To switch a whctl-managed background session to Tilt's default foreground view, run:

```sh
./whctl.sh devnet-stop
./whctl.sh devnet-up --foreground
```

On Docker-backed Minikube with containerd and a loopback registry port, `devnet-up` configures Tilt's local registry and refreshes the published port when it changes. Registry discovery settings supplied by other tools take precedence.

## Bridge behavior and native Wormhole networking

In native mode, Wormhole and AlgoKit share Minikube's Docker bridge, usually named `wormhole`. Setup prints the Docker commands and endpoint addresses. Docker Engine needs to support `docker network connect --gw-priority` so the LocalNet containers keep their original default routes.

To choose a user-defined Docker bridge for one LocalNet, pass `--network`. Both commands below reuse an existing bridge or create it if missing.

```sh
docker network create team-dev                         # Optional
./whctl.sh create algorand dev --network team-dev
./whctl.sh share dev --network integration             # Switch later
```

The choice is saved in the chain's `.whctl-network` file and takes precedence over Minikube's bridge. With `--no-start`, creation still prepares the bridge. Switching a stopped chain takes effect on its next start.

Run `./whctl.sh status algorand` to see the configured bridge for each chain in the `DOCKER_NETWORK` column, or `./whctl.sh status algorand dev` to check one chain. This read-only view shows the intended bridge even when the chain is stopped. `(disabled)` means automatic sharing is off. Use `docker network inspect NETWORK` to check live attachments.

If a container is already connected, `whctl` checks for its exact DNS alias, such as `dev-algod`. If the alias is missing, the command reports an error and preserves the existing connection. Choose another bridge with `./whctl.sh share dev --network NETWORK` or update the alias where you manage the container's network settings.

For a running chain, `share` connects the algod, KMD and indexer RPC containers before disconnecting their previous whctl attachments. It keeps the private Compose network, ledger and old bridge intact. Attach your clients to the new bridge too. Minikube stays on its own bridge, so pod access may be unavailable on a custom network.

If a connection or save fails, `whctl` keeps the previous setting and tries to undo connections made during the switch. If disconnecting an old bridge fails, the new setting stays active. Run the same `share NAME --network NETWORK` command again to retry cleanup. Until cleanup succeeds, RPCs may be reachable on both bridges.

To use the default setup with a Docker client, run the following commands.

```sh
./whctl.sh share                                     # Attach environments that are already running
docker run --network wormhole CODEX_IMAGE            # Add your normal Codex options
docker network connect wormhole CODEX_CONTAINER     # Or attach an existing container
```

From the shared network, use the Minikube profile name and the printed NodePorts for Wormhole. For the default profile, the EVM endpoint is `http://wormhole:31545` and the Guardian REST endpoint is `http://wormhole:31771`. A chain named `dev` normally uses `http://dev-algod:8080` and `http://dev-indexer:8980` on Docker. KMD uses the port printed by setup.

From a Kubernetes pod, use the printed Docker IP for the LocalNet endpoint. Run `./whctl.sh share dev` to look it up again after a container restart. Attach trusted local containers to this network because they can access the devnet RPCs.

## Status, health, and functional checks

| Command | What it checks |
| --- | --- |
| `./whctl.sh status` | Snapshot of both environments. Add `wormhole` or `algorand` to focus on one |
| `./whctl.sh health` | Probe both environments. Add `wormhole` or `algorand` to focus on one |
| `./whctl.sh health --strict` | Probe both environments and fail if Wormhole or a discovered LocalNet is inactive |
| `./whctl.sh health algorand NAME` | Probe one LocalNet and fail if it is inactive |
| `./whctl.sh dashboard` | Show workloads, published endpoints, and disk usage in one view |
| `./whctl.sh smoke wormhole` | Publishes a message on the local EVM devnet and verifies the Guardian's signed VAA against Wormhole Core |
| `./whctl.sh smoke algorand dev` | Submits a 1 microALGO self-payment and verifies its confirmed round through algod |

Smoke tests spend devnet fees and write transactions. The Algorand test requires a funded DevMode wallet. The Wormhole test covers message publication and signing. Completing a cross-chain token transfer requires a separate test.

The default `health` skips stopped Minikube and inactive LocalNets. An explicit `health wormhole` requires Minikube to be running. The older `health all` spelling still means `health --strict`.

## Choose a lifecycle scope

`start`, `stop`, and `restart` accept `wormhole`, `algorand`, or `all`, just like `reset` and `remove`. Add a name after `algorand` to manage one chain. Omit the scope for the original Wormhole-only behavior of `start`, `stop`, and `restart`.

```sh
./whctl.sh start algorand dev
./whctl.sh stop all
./whctl.sh restart wormhole
```

Run `whctl help` to list all commands or `whctl` for a quick start. Use `help wormhole`, `help algorand`, `help networking`, or `help troubleshoot` for a focused command list. Existing `chain` commands and the older `--all` flag on `start`, `stop`, and `restart` still work.

## Develop with Algorand wallets

Set an active chain once to omit its name from wallet and transfer commands. The selection is saved under `WHCTL_STATE` and shared across terminal sessions. Run `use algorand` to see the effective chain, or `use algorand --clear` to clear your selection. An explicit chain argument takes precedence. Without a selection, the CLI uses the only running LocalNet when there is exactly one.

```sh
./whctl.sh use algorand dev
./whctl.sh wallet list
./whctl.sh wallet faucet --info
```

LocalNet starts with funded accounts in its default faucet wallet. Use `wallet faucet` to list their public addresses, balances in microALGO, and online status. Add `--info` for minimum balances and details about assets and applications.

```sh
./whctl.sh wallet faucet dev
./whctl.sh wallet faucet dev --info
./whctl.sh wallet faucet-key dev ADDRESS
```

`faucet-key` displays the private mnemonic for the selected faucet account. The listing commands show public information.

Use these commands on a running AlgoKit DevMode chain. `wallet create` creates an unencrypted development wallet and prints its first public address, so it can be used in a local registration test.

```sh
alice=$(./whctl.sh wallet create alice)
bob=$(./whctl.sh wallet create bob)
./whctl.sh wallet list
./whctl.sh wallet accounts alice
./whctl.sh wallet fund "$alice" 2000000
./whctl.sh transfer "$alice" "$bob" 500000
./whctl.sh wallet balance "$bob"
```

Transfers find the sending wallet by its public address. Use `--chain NAME` to override the active chain for a transfer. The older `transfer algorand …` syntax still works.

ALGO amounts are integers in microALGO. For an Algorand Standard Asset (ASA), add `--asset ID` and use the asset's smallest unit. The receiving account must opt in first. On a devnet it can opt in by transferring zero units of that asset to itself.

```sh
./whctl.sh transfer "$bob" "$bob" 0 --asset "$ASSET_ID"
./whctl.sh transfer "$alice" "$bob" 3 --asset "$ASSET_ID"
./whctl.sh wallet balance "$bob"
```

Add `--human` to `wallet accounts`, `wallet balance`, `wallet faucet`, `wallet fund`, or `transfer` to display amounts like `0.5 ALGO` instead of `500000 microALGO`. ALGO inputs still use integer microALGO, and ASA amounts stay in base units.

```sh
./whctl.sh wallet balance "$bob" --human
./whctl.sh wallet faucet --info --human
./whctl.sh transfer "$alice" "$bob" 500000 --human
```

Run `./whctl.sh wallet rename alice alice-dev` to rename a wallet on the active LocalNet. To select another chain, run `./whctl.sh wallet rename dev alice alice-dev`. Renaming preserves the wallet's existing addresses, keys, and balances. The built-in faucet wallet name is reserved.

Use `wallet add-account alice` to generate another address in a wallet. To display one account's private mnemonic, run `wallet key "$alice"`. The command finds the wallet by address on the active chain. Use `wallet key dev "$alice"` to select a different chain, or `wallet key dev alice "$alice"` to specify its wallet too.

Treat the mnemonic as the private key and keep it out of application logs. These commands use local unencrypted development wallets. For a production registration flow, choose a separate signing and custody model. [Algorand account creation and key management](https://dev.algorand.co/concepts/accounts/create/)

## Configuration

The table lists native defaults. For Docker storage defaults and overrides see [Storage, migration and recovery](#storage-migration-and-recovery).

| Variable | Default |
| --- | --- |
| `WHCTL_PROFILE` | `wormhole` |
| `WHCTL_NAMESPACE` | `wormhole` |
| `WHCTL_REPO` | `$HOME/wormhole` |
| `WHCTL_STATE` | `${XDG_STATE_HOME:-$HOME/.local/state}/whctl`. Use a dedicated directory. When initializing it, native whctl rejects a symlink and sets permissions to `0700` |
| `WHCTL_ALGOKIT_HOME` | `${XDG_CONFIG_HOME:-$HOME/.config}/algokit` |
| `WHCTL_CPUS`, `WHCTL_MEMORY`, `WHCTL_DISK` | `8`, `8192` MiB, `50g` for new Minikube profiles |
| `WHCTL_SHARED_NETWORK` | The Minikube profile name for new setups. An existing Minikube profile uses its current bridge. Set the variable to an empty value to skip shared networking on subsequent setup calls |

Wormhole's Algorand workload and the AlgoKit LocalNets are separate environments. Use `stop algorand NAME` to stop a LocalNet and keep ledger data. `reset`, `remove`, and `devnet-down` show their scope and ask for confirmation before making changes. Enter `y` or `yes` to proceed. For automation, pass `--yes` explicitly. The same confirmation applies when `install` would replace an existing executable. `bootstrap --install` requires typing `INSTALL` in a terminal.

Write diagnostics to a new directory to preserve previous reports.

### Reset or remove an environment

| Goal | Command |
| --- | --- |
| Clear Wormhole devnet data and bring it back up | `./whctl.sh reset wormhole` |
| Tear down Wormhole | `./whctl.sh remove wormhole` |
| Clear one LocalNet's ledger and restart it using its existing configuration | `./whctl.sh reset algorand NAME` |
| Delete one LocalNet and its configuration | `./whctl.sh remove algorand NAME` |

Both top-level commands also accept `algorand` for all discovered AlgoKit LocalNets or `all` for Wormhole and those LocalNets. For a complete teardown, run:

```sh
./whctl.sh remove all
```

This deletes the configured Minikube profile, its Kubernetes workloads and registry data, and all discovered AlgoKit LocalNets under the configured config directory, including their containers, ledgers, and chain configs. It also removes unused Docker bridges labeled for this profile by whctl or Minikube. A bridge with attached containers is reported and kept.

The Wormhole checkout, diagnostic reports, Docker images and build cache, and unrelated Docker resources stay available. Recreate your devnets with `./whctl.sh start wormhole` and `./whctl.sh create algorand NAME`.

Existing scripts can still use `delete`, `chain delete`, and `clean` with their original scope. For new scripts, use `remove`. The old `clean` command is equivalent to `remove all`.

## Development

```sh
bash -n whctl.sh
node --test tests/whctl.test.ts
```

The TypeScript suite uses Node's built-in test runner, temporary directories, and mocked service commands. See [CONTRIBUTING.md](CONTRIBUTING.md) for live validation guidance and [CHANGELOG.md](CHANGELOG.md) for project changes.

## License

[MIT](LICENSE)
