#!/usr/bin/env bash
# Compare the standalone Orchestrator Zig WIT inputs with the canonical Core checkout. Never rewrite either.
set -euo pipefail
if [[ $# -ne 1 ]]; then
    printf 'Usage: bash tools/check-wit.sh PATH_TO_MICROCRAB_CORE\n' >&2
    exit 2
fi
root=$(dirname -- "$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")")
core=$(realpath -- "$1")
check() {
    if ! cmp -- "$core/$1" "$root/$2"; then
        printf 'Orchestrator WIT differs from Core: %s -> %s\n' "$1" "$2" >&2
        return 1
    fi
}
check crates/agent/wit/wit/agent.wit wit/deps/agent/agent.wit
check crates/agent/wit/framed/agent.wit wit/deps/agent-framed/agent.wit
check crates/agent/wit/host/host.wit wit/deps/host/host.wit
check crates/agent/wit/session/session.wit wit/deps/session/session.wit
check crates/agent/auxiliary/mcp/wit/world.wit wit/deps/mcp/world.wit
wasm-tools component wit "$root/wit" >/dev/null
printf 'Orchestrator world resolves; Agent, Host, Session, and MCP auxiliary WIT mirrors match Core.\n'
