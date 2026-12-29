#!/bin/sh
# Opt-in. Use only with a local disposable Docker daemon after compose build.
set -eu
cd "$(dirname "$0")/.."
umask 077
root=$(mktemp -d "$HOME/whctl-live.XXXXXXXX")
export WHCTL_STATE="$root/state" WHCTL_ALGOKIT_HOME="$root/kit configs"
mkdir "$WHCTL_STATE" "$WHCTL_ALGOKIT_HOME"
prefix=$(basename "$root" | tr '[:upper:].' '[:lower:]-')
first=$prefix-a
second=$prefix-b
cli=./scripts/whctl-docker
echo "Testing $first and $second under $root. On failure, inspect these resources before cleanup."
for chain in "$first" "$second"; do
    "$cli" create algorand "$chain" --network "$chain-net" --wait
    "$cli" ports "$chain"
    "$cli" chain preflight "$chain"
done
genesis=$("$cli" chain genesis)
echo "$genesis"
for chain in "$first" "$second"; do
    echo "$genesis" | grep -q "^$chain "
done
"$cli" use algorand "$first"
"$cli" wallet create alice
"$cli" wallet faucet "$first" >/dev/null
"$cli" smoke algorand "$first"
"$cli" stop algorand "$first"
"$cli" health algorand "$second"
"$cli" start algorand "$first" --wait
"$cli" restart algorand "$first" --wait
"$cli" wallet list | grep alice
"$cli" reset algorand "$first" --yes
"$cli" wait algorand "$first"
for chain in "$first" "$second"; do
    docker run --rm --network "$chain-net" --entrypoint curl whctl-cli:local \
        -fsS --max-time 10 "http://$chain-algod:8080/health" "http://$chain-indexer:8980/health"
done
if docker run --rm --network "$first-net" --entrypoint curl whctl-cli:local \
    -fsS --max-time 5 "http://$second-algod:8080/health"; then
    echo 'Unexpected cross-chain access' >&2
    exit 1
else
    # Only a DNS resolution failure demonstrates alias isolation.
    [ "$?" -eq 6 ] || exit 1
fi
"$cli" remove algorand "$first" --yes
"$cli" health algorand "$second"
"$cli" remove algorand "$second" --yes
echo "Left custom bridges $first-net and $second-net and state under $root for inspection."
