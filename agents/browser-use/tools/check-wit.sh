#!/usr/bin/env bash
# Compare the standalone Browser Use Zig WIT inputs with the canonical Core checkout. Never rewrite either.
set -euo pipefail

if [[ $# -ne 1 ]]; then
    printf 'Usage: bash tools/check-wit.sh PATH_TO_MICROCRAB_CORE\n' >&2
    exit 2
fi
core=$(realpath -- "$1")
browser=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
check() {
    if ! cmp -- "$core/$1" "$browser/$2"; then
        printf 'Browser WIT differs from Core: %s -> %s\n' "$1" "$2" >&2
        return 1
    fi
}
check crates/agent/wit/agent/essential.wit wit/deps/agent/essential.wit
check crates/agent/wit/agent/framed.wit wit/deps/agent/framed.wit
check crates/agent/wit/agent/mutation.wit wit/deps/agent/mutation.wit
check crates/agent/wit/agent/lifecycle.wit wit/deps/agent/lifecycle.wit
check crates/agent/wit/agent/round.wit wit/deps/agent/round.wit
check crates/agent/wit/agent/collaboration.wit wit/deps/agent/collaboration.wit
check crates/agent/wit/host/host.wit wit/deps/host/host.wit
check crates/agent/wit/session/session.wit wit/deps/session/session.wit
check crates/agent/wit/auxiliary/net-transport.wit wit/deps/auxiliary/net-transport.wit
wasm-tools component wit "$browser/wit" >/dev/null
printf 'Browser Use world resolves; Agent, Host, Session, and auxiliary WIT mirrors match Core.\n'
