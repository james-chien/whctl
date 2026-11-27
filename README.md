# whctl

A standalone Bash CLI for running a local Wormhole devnet on Minikube and managing independent Algorand chains with AlgoKit LocalNet. Use it to start and stop environments, find RPC endpoints, and verify real devnet transactions.

## Requirements

| Use | Tools |
| --- | --- |
| Run the CLI on Linux | Bash 4.3+, GNU coreutils, Python 3, curl, and flock |
| Manage AlgoKit LocalNets | Docker Engine, Docker Compose v2, and AlgoKit for generating new configs |
| Run Wormhole | Docker Engine, Minikube, kubectl, Tilt, and a Wormhole checkout. `bootstrap` also uses Git |
| Develop and test whctl | Node.js 22.18+ |

Run `./whctl.sh doctor` to check the current host. For new LocalNets, the AlgoKit installation must expose its Python templates through the CLI's Python environment.

## Run or install

`whctl.sh` contains the entire CLI. Copy it to any directory on a supported Linux host. If copying drops the executable bit, restore it with `chmod +x whctl.sh`.

```sh
./whctl.sh help all
./whctl.sh install                 # Optional. Installs to ~/.local/bin/whctl
```

## Start an Algorand LocalNet

```sh
./whctl.sh chain create dev
./whctl.sh chain wait dev 180
./whctl.sh ports dev
```

Each named LocalNet gets a separate genesis and Docker-assigned loopback ports. Rerun `ports dev` after a restart to get the current endpoints. `chain wait` checks algod, KMD, Indexer, and the node. It returns exit code 124 on timeout.

```sh
./whctl.sh chain list
./whctl.sh chain logs dev 50
./whctl.sh chain stop dev
./whctl.sh chain start dev
```

## Start the Wormhole devnet

If you need a checkout, `./whctl.sh bootstrap` clones Wormhole into the configured repository directory. Set `WHCTL_REPO` to use an existing checkout outside `~/wormhole`.

```sh
export WHCTL_REPO=/path/to/wormhole
./whctl.sh start
./whctl.sh status
./whctl.sh health
```

`start` starts the Minikube profile and launches Tilt in the background when it finds the Tiltfile and the Guardian workload is absent. Tilt uses the configured Minikube profile as its kubectl context. View build and deployment logs in the Tilt web UI at `http://localhost:10350/`.

To switch a whctl-managed background session to Tilt's default foreground view, run:

```sh
./whctl.sh devnet-stop
./whctl.sh devnet-up --foreground
```

On Docker-backed Minikube with containerd and a loopback registry port, `devnet-up` configures Tilt's local registry and refreshes the published port when it changes. Registry discovery settings supplied by other tools take precedence.

## Status, health, and functional checks

| Command | What it checks |
| --- | --- |
| `./whctl.sh status` | Minikube, Kubernetes workloads, and local Compose projects |
| `./whctl.sh dashboard` | Workloads, published endpoints, and disk usage |
| `./whctl.sh health` | Active Wormhole RPCs and running AlgoKit chains. Skips stopped Minikube and inactive LocalNets |
| `./whctl.sh health all` | Strict checks. Also fails for stopped or uncreated discovered LocalNets |
| `./whctl.sh smoke wormhole` | Publishes a message on the local EVM devnet and verifies the Guardian's signed VAA against Wormhole Core |
| `./whctl.sh chain smoke dev` | Submits a 1 microALGO self-payment and verifies its confirmed round through algod |

Smoke tests spend devnet fees and write transactions. The Algorand test requires a funded DevMode wallet. The Wormhole test covers message publication and signing. Completing a cross-chain token transfer requires a separate test.

## Configuration

| Variable | Default |
| --- | --- |
| `WHCTL_PROFILE` | `wormhole` |
| `WHCTL_NAMESPACE` | `wormhole` |
| `WHCTL_REPO` | `$HOME/wormhole` |
| `WHCTL_STATE` | `${XDG_STATE_HOME:-$HOME/.local/state}/whctl` |
| `WHCTL_ALGOKIT_HOME` | `${XDG_CONFIG_HOME:-$HOME/.config}/algokit` |
| `WHCTL_CPUS`, `WHCTL_MEMORY`, `WHCTL_DISK` | `8`, `8192` MiB, `50g` for new Minikube profiles |

Wormhole's Algorand workload and the AlgoKit LocalNets are separate environments. Use `chain stop NAME` to stop a LocalNet and keep ledger data. `reset`, `delete`, and `devnet-down` require `--yes` and can remove data or workloads. Run `./whctl.sh help all` for their scopes.

## Development

```sh
bash -n whctl.sh
node --test tests/whctl.test.ts
```

The TypeScript suite uses Node's built-in test runner, temporary directories, and mocked service commands. See [CONTRIBUTING.md](CONTRIBUTING.md) for live validation guidance and [CHANGELOG.md](CHANGELOG.md) for project changes.

## License

[MIT](LICENSE)
