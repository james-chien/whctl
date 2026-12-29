# Contributing to whctl

## Run the local checks

Use a Linux environment with Bash, Python 3, curl, GNU coreutils, flock, the `script` utility from util-linux, and Node.js 22.18 or newer. From the project root, run:

```sh
bash -n whctl.sh
node --test tests/whctl.test.ts
```

The TypeScript suite uses Node's built-in runner and needs no npm install or live devnet. Fixtures create temporary directories and stub Docker, Minikube, kubectl, and Tilt as needed. GitHub Actions runs the same commands on the hosted Linux runner.

## Make and verify changes

1. Make the change in `whctl.sh` and verify it through the public command.
2. For a regression, add a focused test to `tests/whctl.test.ts`.
3. Update command examples or help when behavior changes. Record user-facing changes under **Unreleased** in the changelog.
4. For CLI layout or installation changes, verify that an executable copy of `whctl.sh` runs from a directory that contains only that file.

### Live checks

Run read-only checks against the intended environment. For reset, delete, registry, and lifecycle testing, use a disposable Minikube profile and temporary `WHCTL_STATE` and `WHCTL_ALGOKIT_HOME` directories. Run transaction smoke tests only on a devnet where test fees and ledger writes are acceptable.

For bug reports or change reviews, include the command, exit code, expected and actual behavior, and relevant tool versions. A short log excerpt is usually enough. Remove credentials and review diagnostics before sharing them.

### Docker manager checks

Run `docker compose config --quiet`, `shellcheck -S warning whctl.sh scripts/* tests/docker-live.sh` and `docker compose build`. CI builds the manager on AMD64 and ARM64 Linux and runs its doctor against the runner daemon.

On a disposable local Docker host, run `./tests/docker-live.sh` after building. Use a clean checkout with no .env overrides and leave WHCTL_SHARED_NETWORK unset. The test generates two unique chains under a temporary home subdirectory, writes a test payment, resets one and removes both. It leaves the printed custom bridges and state for inspection. On failure, set WHCTL_STATE and WHCTL_ALGOKIT_HOME to the printed root's `state` and `kit configs` directories and inspect each named project before removing it. Remove only the test bridges after verifying they are empty.
