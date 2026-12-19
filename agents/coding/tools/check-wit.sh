#!/usr/bin/env bash
# Compare the standalone Coding Zig input with the canonical Core checkout. Never rewrite either.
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
check crates/agent/wit/agent/essential.wit wit/deps/agent/essential.wit
check crates/agent/wit/agent/framed.wit wit/deps/agent/framed.wit
check crates/agent/wit/agent/mutation.wit wit/deps/agent/mutation.wit
check crates/agent/wit/agent/lifecycle.wit wit/deps/agent/lifecycle.wit
check crates/agent/wit/agent/round.wit wit/deps/agent/round.wit
check crates/agent/wit/agent/collaboration.wit wit/deps/agent/collaboration.wit
check crates/agent/wit/agent/slash.wit wit/deps/agent/slash.wit
check crates/agent/wit/host/host.wit wit/deps/host/host.wit
check crates/agent/wit/session/session.wit wit/deps/session/session.wit
check crates/agent/wit/auxiliary/process.wit wit/deps/auxiliary/process.wit
check crates/agent/wit/auxiliary/fs-lister.wit wit/deps/auxiliary/fs-lister.wit
wasm-tools component wit "$root/wit" >/dev/null
printf 'Coding world resolves; Agent, Host, Session, and auxiliary WIT mirrors match Core.\n'
