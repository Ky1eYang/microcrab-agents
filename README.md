# MicroCrab Agents

Zig-based WebAssembly Component agents for MicroCrab, with independently
buildable Agent packages and shared ABI tooling.

The [Coding Agent](<agents/coding/>) provides Host-scoped coding tools,
PLAN/BUILD policies, and buffered shell execution. The opt-in
[Browser Use Agent](<agents/browser-use/README.md>) observes an explicitly supplied
browser over the selected native Bridge, without controlling its lifecycle.
In addition, `comux` ([`agents/comux/wit/world.wit`](agents/comux/wit/world.wit))
and `orchestrator` ([`agents/orchestrator/wit/world.wit`](agents/orchestrator/wit/world.wit))
are maintained release artifacts targeting `microcrab:agent/essential@0.13.2`
(`tool-content@0.13.2`, `framed-invoke@0.13.2`) plus `auxiliary/process@0.12.0`
(`comux-outer`: `host/process@0.2.0`) and `auxiliary/mcp@0.12.0`
(`orchestrator-outer`: `host/net@0.2.0`, `host/process@0.2.0`) respectively.
Building this repository does not select or install an Agent in MicroCrab.
[MicroCrab Core](https://github.com/Ky1eYang/microcrab-core) owns the Runtime and
the Rust Universal Agent.

## Build and test

Use **Zig 0.13.0** exactly. Wasm smoke and wire tests use Node.js; component
checks use **wasm-tools 1.263.0**; Core drift scripts also use Bash. From the
repository root:

```sh
zig fmt --check build.zig build.zig.zon agents shared probes
zig build test
zig build test-wasm
zig build check-vendored-component -Dprocess-aux=/path/to/process.component.wasm -Dfs-lister-aux=/path/to/fs-lister.component.wasm
```

Or invoke the same Coding package directly from a full clone:

```sh
cd agents/coding
zig build test
zig build check-vendored-component -Dprocess-aux=/path/to/process.component.wasm -Dfs-lister-aux=/path/to/fs-lister.component.wasm
```

Each Agent owns its `build.zig.zon`, guest code, tests and WIT world. The
repository root aggregates builds; `shared/` contains common ABI memory code.
Package-directory builds intentionally use local dependencies in the same
checkout; a detached Agent subdirectory is not a self-contained distribution.
The unsuffixed root steps above remain Coding-only. See the
[Browser Use verification commands](<agents/browser-use/README.md#L9-L24>) for the
explicit Browser Use test, check, and component steps.

## Verify against Core and produce a Component

Use a Core checkout matching the target Server. At the repository root or in
`agents/coding`, with an absolute Core path:

```sh
zig build check-wit -Dcore=/path/to/microcrab-core
zig build test-coding-abi
zig build check-component -Dcore=/path/to/microcrab-core -Dprocess-aux=/path/to/process.component.wasm -Dfs-lister-aux=/path/to/fs-lister.component.wasm
zig build component -Dcore=/path/to/microcrab-core -Dprocess-aux=/path/to/process.component.wasm -Dfs-lister-aux=/path/to/fs-lister.component.wasm
```

The resulting `zig-out/coding.component.wasm` (or the file under `--prefix`)
is an entryless `wasm32-freestanding` component built with `ReleaseSmall`.
Component verification includes validation and WIT world conformance. The
vendored-WIT check requires no Core checkout but does not certify compatibility
with Core; neither a WIT check nor a Node.js witness replaces a Runtime test.
Standalone CI validates the Coding and Browser Use inner Components against
vendored WIT and exercises the compiled guests with synthetic Host and Session
imports. The integration checkout supplies the real auxiliary Components for
outer-world verification with `cargo xtask wasm zig-agents -p coding` and
`cargo xtask wasm zig-agents -p browser-use`. Runtime acceptance exercises the composed Components through Core.

For Core's callback-async tests, run `zig build probe-async -Dcore=/path/to/microcrab-core`
and set `MICROCRAB_ASYNC_PROBE_WASM` to the absolute path of
`zig-out/async-probe.component.wasm`. This test fixture has its own static
catalog and stays out of the release manifest.

## Runtime selection

Select the Zig Component explicitly in a compatible Server catalog. Existing
Sessions retain their exact Component and discovery pins; keep original bytes
where historical restores are required. In BUILD, `write` creates or replaces a
file and `edit` replaces literal text when `expected_hash` matches the full file.
Copy the short `file_hash` returned by `read` or a successful mutation into
`expected_hash` for `edit` or `patch`. The hash is the `fv_` prefix followed by
the start of the file's SHA-256. A changed file requires a reread. For
`apply_patch`, use one `{path, expected}` entry per affected path. Supply the
file hash for existing sources and `missing` for new or move destinations.

In PLAN,
both tools accept lowercase `.md` paths. `write` can create a plan and can
replace an existing plan when its recorded owner matches the admitted Session
and the invocation timestamp is strictly newer. `edit` replaces text in the
body of a plan owned by the same Session. Coding first writes the content and
then refreshes `session_id` and `edited_at_unix_ms` using an exact Host revision
check. The author controls all other frontmatter, including `version`. A failed
refresh can leave content written without ownership metadata. The linked shell
and single-file `patch` default to Ask in PLAN, and `apply_patch` is denied.
Host permissions apply in both modes. Default promotion requires separate
Runtime/Server acceptance.

On Windows, add `-Dcore` if you also want WIT drift checking. Composed release
artifacts are released cleanly alongside a checksummed `manifest.json` (conforming to `microcrab-core`'s `docs/agent-release-manifest.schema.json`) using:

```sh
python3 scripts/generate-release-manifest.py \
  --release-version v0.6.19 \
  --source-commit "$(git rev-parse HEAD)" \
  --core-commit "$(git -C ../microcrab-core rev-parse HEAD)" \
  --output dist/manifest.json \
  --sha256sums dist/SHA256SUMS.txt \
  --artifact coding=zig-out/coding.component.wasm \
  --artifact browser-use=zig-out/browser-use.component.wasm \
  --artifact comux=zig-out/comux.component.wasm \
  --artifact orchestrator=zig-out/orchestrator.component.wasm
```

The generator reads package and interface versions from the composed Components.
Optional `--wit-*` arguments assert the expected versions. Conflicting versions or
an asserted interface absent from the release cause generation to fail.

## Contributing and license

See [Contributing](CONTRIBUTING.md) and the [security policy](SECURITY.md).
This repository is distributed under the [MIT license](LICENSE). The WIT
mirrors and Rust-derived catalog fixtures retain MicroCrab Core provenance.
