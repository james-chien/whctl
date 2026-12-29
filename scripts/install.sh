#!/bin/sh
set -eu
umask 077
dir=$(CDPATH='' cd -P "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd -P "$dir/.." && pwd)
mkdir -p "${WHCTL_STATE:-$root/storage/state}" \
    "${WHCTL_ALGOKIT_HOME:-${ALGOKIT_LOCALNET_CONFIG_DIR:-$root/storage/algokit}}"
bin=$HOME/.local/bin
mkdir -p "$bin"
for target in "$bin/whctl" "$bin/whctl-docker"; do
    if [ -L "$target" ] && [ "$(readlink "$target")" = "$dir/whctl-docker" ]; then
        echo "Already installed: $target"
        exit 0
    fi
    if [ ! -e "$target" ] && [ ! -L "$target" ]; then break; fi
done
if [ -e "$target" ] || [ -L "$target" ]; then
    echo "Already installed or occupied: $target" >&2
    exit 1
fi
ln -s "$dir/whctl-docker" "$target"
printf 'Installed %s. Keep the checkout and add %s to PATH.\n' "$target" "$bin"
