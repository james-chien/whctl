# Changelog

The version printed by the CLI is currently `1.1.0`. The entries below summarize changes in this working copy ahead of its first GitHub publication.

## Unreleased

### Fixed

- Readiness probes now run with closed input to avoid blocking on terminal reads during Compose execution.

- Keep the Docker build's root-owned AlgoKit log out of the runtime home so non-root users can create LocalNets. Docker `doctor` now checks template imports using the same interpreter discovery as `create`.

### Added

- Named Algorand `create`, `start` and `restart` commands accept `--wait` to check RPC readiness for up to 180 seconds. The standalone `wait` command still accepts a custom timeout.

- Run LocalNet commands on ARM64 and AMD64 with Docker Compose and the optional host wrapper. The manager reuses host paths, checks RPCs from algod and only adds shared bridges when configured. Wormhole remains available through native Linux whctl.

- `status algorand` shows each LocalNet's configured Docker bridge, including the saved choice for a stopped chain.
- `whctl help networking` groups `network`, `ports`, and `share` in a dedicated section of `whctl help`.
- `create algorand NAME --network NETWORK` creates or reuses a Docker bridge for a LocalNet's RPC containers. `share NAME --network NETWORK` switches bridges and saves the choice for future starts.
- `wallet rename [CHAIN] OLD_NAME NEW_NAME` renames a LocalNet wallet while keeping its accounts.

- `use algorand CHAIN` saves an active LocalNet so wallet and transfer commands can omit the chain name.
- `wallet faucet` lists LocalNet's pre-funded wallet accounts with balances and optional asset and application details. `wallet faucet-key` explicitly exports one account's mnemonic.
- Create and list Algorand development wallets, generate addresses, export individual private mnemonics, check ALGO and ASA balances, fund accounts from the LocalNet faucet, and transfer assets.
- A shared Docker bridge and setup output for connecting Codex or another container to Wormhole and AlgoKit RPCs. The `share` command can also attach running environments.
- `chain wait NAME [SECONDS]` to wait for LocalNet RPC readiness and `ports NAME` to look up one chain's endpoints.
- Functional smoke tests for publishing and verifying a signed Wormhole VAA and submitting a confirmed Algorand self-payment.
- Automatic Tilt registry discovery on supported Minikube profiles, including detection of changes to the host registry port.
- A TypeScript CLI regression suite, contributor guidance, and GitHub Actions checks.

### Improved

- Docker defaults to `storage/state` and `storage/algokit` in the checkout. Set `WHCTL_STATE` and `WHCTL_ALGOKIT_HOME` to reuse existing paths. Native defaults are unchanged.

- The Docker wrapper refreshes AlgoKit and current Docker CLI and Python slim bases on the first LocalNet creation with an older image each UTC day. Use `whctl update` to force a rebuild or export `WHCTL_AUTO_UPDATE=0` to skip automatic builds.
- Native Tilt startup and teardown now pass `WHCTL_NAMESPACE` to the upstream Wormhole Tiltfile and reject conflicting namespace overrides.

- Wallet account lists, balances, faucet listings, funding, and transfers accept `--human` to display ALGO amounts and fees in decimal ALGO.

- `transfer FROM TO AMOUNT` finds the wallet from the sender's address and uses the active Algorand chain. Use `--chain` to override it. The older `transfer algorand …` forms still work.

- `wallet key ADDRESS` finds the wallet automatically when one LocalNet is running. Specify `wallet key CHAIN ADDRESS` when working with multiple chains.

- `whctl help`, `-h`, and `--help` now list all commands. The `help all` subcommand was removed. Running `whctl` alone shows the quick start. Manage a named Algorand chain with the same verbs as Wormhole, for example `start algorand NAME`.
- Use the same `wormhole`, `algorand`, and `all` targets for lifecycle commands. Status and health can focus on one environment. The help groups common workflows separately from advanced controls.
- Use `reset` to clear data and restart, or `remove` to tear down. `remove all` also removes unused managed Docker bridges. The original `delete` and `clean` commands remain compatible.
- Interactive confirmation for cleanup, reset, deletion, Tilt teardown, and replacement of installed executables. Use `--yes` to explicitly confirm in automation.
- Diagnostics write to a fresh directory to preserve earlier reports.
- Startup errors identify the specific missing Tiltfile, tool, or Kubernetes context. Foreground mode uses Tilt's default terminal view.
- Health checks validate Ethereum JSON-RPC responses and report an error when an explicitly requested LocalNet is inactive.
- Chain listing checks Docker and Compose availability once per listing. The CLI explains that Docker-assigned ports can change after restarting containers.

### Fixed

- When a container is already attached to a bridge, whctl checks for the expected DNS alias before reporting RPC endpoints. A missing alias leaves the existing attachment untouched.
- Failed Docker network switches now roll back new attachments if connecting or saving fails. If removing old connections fails, retry the same command to finish cleanup.
- Bulk operations and Compose identity checks keep discovery input separate from subprocess stdin so commands cannot skip later chains or containers.
- whctl refuses to initialize a symlinked state directory or read a symlinked Docker network setting.

- Bulk cleanup ignores retired AlgoKit directories with names outside the LocalNet naming rules, so stopped devnets can still be removed.

- Bulk health checks now visit every LocalNet even when a Compose command reads standard input.
- Reset and delete accept approved bind mounts from AlgoKit's templates and retain project and mount checks.
- Background Tilt releases inherited chain locks so further commands can run after `reset all`.
- Chain operations fail when project identity cannot be verified. Service state checks compare the names of expected and observed services.
