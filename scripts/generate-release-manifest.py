#!/usr/bin/env python3
"""Generate checksummed release manifest.json and SHA256SUMS.txt for MicroCrab agent WASM artifacts."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

IMPORT_RE = re.compile(r"^\s*import\s+([a-z0-9-]+:[a-z0-9-]+/[a-z0-9-]+@[0-9]+\.[0-9]+\.[0-9]+)")


def validate_wasm(path: Path) -> None:
    subprocess.run(
        ["wasm-tools", "validate", "--features", "all", str(path)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def inspect_wit_imports(path: Path) -> tuple[str, list[str], list[str]]:
    res = subprocess.run(
        ["wasm-tools", "component", "wit", str(path)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    imports: list[str] = []
    seen_imports: set[str] = set()
    capabilities: list[str] = []
    seen_caps: set[str] = set()

    for line in res.stdout.splitlines():
        m = IMPORT_RE.match(line)
        if not m:
            continue
        iface = m.group(1)
        if iface not in seen_imports:
            seen_imports.add(iface)
            imports.append(iface)
        if iface.startswith("microcrab:host/"):
            cap_part = iface.split("/", 1)[1].split("@", 1)[0]
            if cap_part not in ("host-info", "types") and cap_part not in seen_caps:
                seen_caps.add(cap_part)
                capabilities.append(cap_part)
    # Align with Core WasmProbeReport::abi_version (`0.11.0` for legacy types@0.11.0, `0.11.1` for Current ABI).
    abi_version = "0.11.0" if "microcrab:agent/types@0.11.0" in seen_imports else "0.11.1"
    imports.sort()
    capabilities.sort()
    return abi_version, imports, capabilities


def sha256_and_size(path: Path) -> tuple[str, int]:
    h = hashlib.sha256()
    size = 0
    with path.open("rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
            size += len(chunk)
    return h.hexdigest(), size


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-version", required=True)
    parser.add_argument("--source-commit", required=True)
    parser.add_argument("--core-commit", required=True)
    parser.add_argument(
        "--source-repository",
        default="https://github.com/Ky1eYang/microcrab-agents",
    )
    parser.add_argument("--wit-agent", default="0.11.0")
    parser.add_argument("--wit-host", default="0.2.0")
    parser.add_argument("--wit-session", default="0.6.0")
    parser.add_argument("--wit-framed-invoke", default="0.11.1")
    parser.add_argument("--wit-tool-content", default="0.11.1")
    parser.add_argument("--wit-lifecycle", default="0.11.2")
    parser.add_argument("--published-at-utc", default=None)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--sha256sums", type=Path, default=None)
    parser.add_argument(
        "--artifact",
        action="append",
        required=True,
        help="Artifact spec in the form name=path/to/component.wasm",
    )
    args = parser.parse_args()

    for label, rev in [("source-commit", args.source_commit), ("core-commit", args.core_commit)]:
        if not re.fullmatch(r"[0-9a-f]{40}", rev):
            parser.error(f"--{label} must be a 40-char lowercase hex SHA-1, got {rev!r}")

    published_at = args.published_at_utc or dt.datetime.now(dt.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )

    artifacts = []
    sums_lines = []
    for spec in args.artifact:
        if "=" not in spec:
            parser.error(f"invalid --artifact {spec!r}, expected name=path")
        name, raw_path = spec.split("=", 1)
        path = Path(raw_path)
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", name):
            parser.error(f"invalid artifact name {name!r}")
        if not path.is_file():
            raise FileNotFoundError(f"missing artifact file: {path}")

        validate_wasm(path)
        abi_version, declared_imports, capabilities = inspect_wit_imports(path)
        digest, size_bytes = sha256_and_size(path)

        artifacts.append(
            {
                "name": name,
                "filename": path.name,
                "sha256": digest,
                "size_bytes": size_bytes,
                "abi_version": abi_version,
                "declared_imports": declared_imports,
                "capabilities": capabilities,
            }
        )
        sums_lines.append(f"{digest}  {path.name}")

    artifacts.sort(key=lambda item: item["name"])

    manifest = {
        "schema_version": 1,
        "release_version": args.release_version,
        "published_at_utc": published_at,
        "source_repository": args.source_repository,
        "source_commit": args.source_commit,
        "core_commit": args.core_commit,
        "wit_compatibility": {
            "agent": args.wit_agent,
            "host": args.wit_host,
            "session": args.wit_session,
            "framed_invoke": args.wit_framed_invoke,
            "tool_content": args.wit_tool_content,
            "lifecycle": args.wit_lifecycle,
        },
        "artifacts": artifacts,
    }

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    if args.sha256sums is not None:
        args.sha256sums.parent.mkdir(parents=True, exist_ok=True)
        args.sha256sums.write_text("\n".join(sorted(sums_lines)) + "\n", encoding="utf-8")

    return 0


if __name__ == "__main__":
    sys.exit(main())
