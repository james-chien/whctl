# Repository guidance

## Project structure

- `whctl.sh` is the executable Linux CLI. Put runtime code here so a copy of this file can run independently.
- `tests/whctl.test.ts` exercises the CLI through its public entry point with Node's built-in test runner.
- `README.md` covers operator workflows. `CONTRIBUTING.md` covers local and live testing. `CHANGELOG.md` records user-facing changes.

## Changes

- Preserve support for copying `whctl.sh` or installing it with `./whctl.sh install`. Keep the executable bit and avoid introducing runtime files beside the script.
- Keep Kubernetes operations pinned to the configured profile and namespace unless a command explicitly targets another namespace. Keep Docker Compose project identity checks before mutations.
- Keep regular status and health checks read-only. Run transaction-writing smoke tests only against local devnets. Preserve explicit confirmation for destructive commands and use disposable resources for live lifecycle tests.
- Capture exit codes deliberately. Keep subprocesses from consuming input intended for discovery loops, and close inherited locks when launching background processes.
- When changing user-facing behavior, update the CLI help or README as applicable and record the change under **Unreleased**.

## Verification

From the project root, run:

```sh
bash -n whctl.sh
node --test tests/whctl.test.ts
```

Use Node.js 22.18 or newer. Keep regression fixtures in temporary directories and prefer mocking service commands in the automated suite. For behavior that depends on Docker, Minikube, or Tilt, record the live checks you actually ran. Review diagnostic output for sensitive configuration before sharing it.
