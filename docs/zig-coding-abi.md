# Zig Coding ABI handoff

The [Coding world](../agents/coding/wit/world.wit) includes the Agent 0.11.0
stackful ABI and the additive 0.11.1 framed invocation. The inner guest imports
Core's process and fs-lister auxiliaries. Composition resolves those imports and
checks the outer world against the canonical WIT mirrors.

The [guest entry points](../agents/coding/src/main.zig) own initialization,
description, invocation and mutation travel. Each call uses a scoped arena.
The guest releases incoming canonical allocations and provides post-return
cleanup for descriptions. The [shared invocation adapter](../shared/src/invocation.zig)
releases each argument frame and drops the borrowed invocation before returning.
A process Job transfers its typed handle and initial output to the Runtime.

`zig build test-coding-abi` checks the real inner Component and exercises these
entry points with synthetic Host and Session imports. Native tests separately
cover the catalog, PLAN ownership, workspace traversal and mutation travel.
Follow the [component verification commands](../README.md#verify-against-core-and-produce-a-component)
for the composed Agent. Earlier synchronous callback and guest-driven buffer
probes belong to the pre-v0.4 ABI and are preserved in Git history.

## Coding 0.2.0 Component verification

Built on Linux x86_64 with Zig 0.13.0 and wasm-tools 1.263.0 against
Core `e4f69e1940f2941f6cbe0bd0b13b04bddaeb3938` in a temporary prefix outside
Runtime. The root and package entry points produced byte-identical ReleaseSmall
Components (249,151 bytes, SHA-256
`bde3df9276f97c0e87f61717b21b6d91d020a9bcacf1e4e75e372072a801cdfb`).

Formatting, all 41 native tests at each entry point, the freestanding WASM
smoke test, the Node ABI wire probe, and vendored and canonical WIT/Component
verification passed. The generated Component imports Agent 0.9 and does not
import raw Host filesystem or private shell launch. This hash records a
verified build, not a published or installed Runtime pin.
