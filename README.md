# microcrab-agents

Independently buildable Zig WebAssembly Component Model agents and shared guest
ABI tooling for MicroCrab, running alongside
[`microcrab-core`](https://github.com/Ky1eYang/microcrab-core)'s Rust Universal
Agent.

## Included Agents

- **[Coding Agent](agents/coding/)** (`coding`): Host-scoped workspace coding
  tools with file-hash optimistic concurrency (`fv_`), `PLAN` / `BUILD` policies,
  guest-owned `/goal` loop, and buffered shell execution.
- **[Browser Use Agent](agents/browser-use/README.md)** (`browser-use`): Opt-in
  browser inspection and interaction over an explicitly supplied CDP target on
  the selected native Host Bridge.
- **[CoMux Agent](agents/comux/)** (`comux`): Terminal multiplexer session
  management (`zellij`, `rmux`, `tmux`, or system shell).
- **[Orchestrator Agent](agents/orchestrator/)** (`orchestrator`): Declarative
  multi-agent teamwork topology coordinator.
- **[Shared ABI Tooling](shared/)**: Common Zig guest memory, framing, and
  lifecycle bindings.

## Quick Use

Ensure Zig and `wasm-tools` are available on `PATH`.

### Build and verify components

Run native unit and smoke checks from the repository root:

```sh
zig build test
zig build test-wasm
```

Compose and validate a standalone outer Component against a `microcrab-core`
checkout and prepared auxiliary components:

```sh
zig build component \
  -Dcore=/path/to/microcrab-core \
  -Dprocess-aux=/path/to/process.component.wasm \
  -Dfs-lister-aux=/path/to/fs-lister.component.wasm
```

When working inside the MicroCrab superproject, build and install composed Zig
Agents directly into `.microcrab/agents` from the superproject root:

```sh
cargo xtask wasm zig-agents -p coding -p browser-use --install-dir .microcrab/agents
```

### Register in MicroCrab

Point your Server configuration (`.microcrab/config.jsonc`) or embedder
`WasmAgentConfig` to the compiled `.wasm` path. MicroCrab discovers required
capabilities directly from the Component's WIT imports, validates them against
the target Host boundary, and pins Session identity by full SHA-256 digest.

## Development and Documentation

Cross-repository build orchestration, WIT compatibility rules, release packaging,
and runtime acceptance suites are maintained in the MicroCrab superproject root
(`docs/`). See also [Contributing](CONTRIBUTING.md) and [Security](SECURITY.md).

## License

[MIT](LICENSE).
