# Changelog

The version printed by the CLI is currently `1.0.1`. The entries below summarize changes in this working copy ahead of its first GitHub publication.

## Unreleased

### Added

- `clean --yes` deletes the configured local devnets and removes unused Docker bridges managed for that profile.
- A shared Docker bridge and setup output for connecting Codex or another container to Wormhole and AlgoKit RPCs. The `share` command can also attach running environments.
- `chain wait NAME [SECONDS]` to wait for LocalNet RPC readiness and `ports NAME` to look up one chain's endpoints.
- Functional smoke tests for publishing and verifying a signed Wormhole VAA and submitting a confirmed Algorand self-payment.
- Automatic Tilt registry discovery on supported Minikube profiles, including detection of changes to the host registry port.
- A TypeScript CLI regression suite, contributor guidance, and GitHub Actions checks.

### Improved

- Startup errors identify the specific missing Tiltfile, tool, or Kubernetes context. Foreground mode uses Tilt's default terminal view.
- Health checks validate Ethereum JSON-RPC responses and report an error when an explicitly requested LocalNet is inactive.
- Chain listing checks Docker and Compose availability once per listing. The CLI explains that Docker-assigned ports can change after restarting containers.

### Fixed

- Bulk cleanup ignores retired AlgoKit directories with names outside the LocalNet naming rules, so stopped devnets can still be removed.

- Bulk health checks now visit every LocalNet even when a Compose command reads standard input.
- Reset and delete accept approved bind mounts from AlgoKit's templates and retain project and mount checks.
- Background Tilt releases inherited chain locks so further commands can run after `reset all`.
- Chain operations fail when project identity cannot be verified. Service state checks compare the names of expected and observed services.
