#!/usr/bin/env bash
# Compare the standalone Browser Use Zig WIT inputs with the canonical Core checkout and net-transport. Never rewrite either.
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
check crates/agent/wit/wit/agent.wit wit/deps/agent/agent.wit
check crates/agent/wit/framed/agent.wit wit/deps/agent-framed/agent.wit
check crates/agent/wit/host/host.wit wit/deps/host/host.wit
check crates/agent/wit/session/session.wit wit/deps/session/session.wit
check crates/agent/auxiliary/net-transport/wit/world.wit wit/deps/net-transport/world.wit
wasm-tools component wit "$browser/wit" >/dev/null
printf 'Browser Use world resolves; Agent, Host, Session, and net-transport WIT mirrors match.\n'
