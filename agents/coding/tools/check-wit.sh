#!/usr/bin/env bash
# Compare the standalone Zig input with the canonical Core checkout. Never rewrite either.
set -euo pipefail
if [[ $# -ne 1 ]]; then
    printf 'Usage: bash tools/check-wit.sh PATH_TO_MICROCRAB_CORE\n' >&2
    exit 2
fi
root=$(dirname -- "$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")")
core=$(realpath -- "$1")
check() {
    if ! cmp -- "$core/$1" "$root/$2"; then
        printf 'Coding WIT differs from Core: %s -> %s\n' "$1" "$2" >&2
        return 1
    fi
}
# Coding owns its guest world, including the Host interfaces it imports.
# Compare the shared interfaces without treating guest-owned world selection as canonical.
check crates/agent/wit/wit/agent.wit wit/deps/agent/agent.wit
check crates/agent/wit/framed/agent.wit wit/deps/agent-framed/agent.wit
check crates/agent/wit/host/host.wit wit/deps/host/host.wit
check crates/agent/wit/session/session.wit wit/deps/session/session.wit
check crates/agent/auxiliary/process/wit/world.wit wit/deps/process/world.wit
check crates/agent/auxiliary/fs-lister/wit/world.wit wit/deps/fs-lister/world.wit
wasm-tools component wit "$root/wit" >/dev/null
printf 'Coding world resolves; Agent, Host, Session, process, and fs-lister auxiliary WIT mirrors match Core.\n'
