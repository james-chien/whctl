# whctl

A standalone Bash CLI for running a local Wormhole devnet on Minikube and managing independent Algorand chains with AlgoKit LocalNet. Use it to start and stop environments, find RPC endpoints, and verify real devnet transactions.

## Requirements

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
./whctl.sh create algorand dev
./whctl.sh wait algorand dev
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

If you need a checkout, `./whctl.sh bootstrap` clones Wormhole into the configured repository directory. Set `WHCTL_REPO` to use an existing checkout outside `~/wormhole`.

```sh
export WHCTL_REPO=/path/to/wormhole
./whctl.sh start wormhole
./whctl.sh status wormhole
./whctl.sh health wormhole
```

`start` starts the Minikube profile and launches Tilt in the background when it finds the Tiltfile and the Guardian workload is absent. Tilt uses the configured Minikube profile as its kubectl context. View build and deployment logs in the Tilt web UI at `http://localhost:10350/`.

To switch a whctl-managed background session to Tilt's default foreground view, run:

```sh
./whctl.sh devnet-stop
./whctl.sh devnet-up --foreground
```

On Docker-backed Minikube with containerd and a loopback registry port, `devnet-up` configures Tilt's local registry and refreshes the published port when it changes. Registry discovery settings supplied by other tools take precedence.

## Connect a Codex container

By default, Wormhole and AlgoKit share Minikube's Docker bridge, usually named `wormhole`. Setup prints the Docker commands and endpoint addresses. Docker Engine needs to support `docker network connect --gw-priority` so the LocalNet containers keep their original default routes.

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

| Variable | Default |
| --- | --- |
| `WHCTL_PROFILE` | `wormhole` |
| `WHCTL_NAMESPACE` | `wormhole` |
| `WHCTL_REPO` | `$HOME/wormhole` |
| `WHCTL_STATE` | `${XDG_STATE_HOME:-$HOME/.local/state}/whctl`. Use a dedicated directory. When initializing it, whctl rejects a symlink and sets permissions to `0700` |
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
