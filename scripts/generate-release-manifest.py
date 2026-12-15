#!/usr/bin/env python3
"""Generate checksummed release manifest.json and SHA256SUMS.txt for MicroCrab agent WASM artifacts."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

INTERFACE_RE = re.compile(
    r"^\s*(import|export)\s+([a-z0-9-]+:[a-z0-9-]+)/([a-z0-9-]+)@(\d+\.\d+\.\d+);\s*$"
)
PACKAGES = ("agent", "host", "session")
OPTIONAL_INTERFACES = {
    ("export", "framed-invoke"): "framed_invoke",
    ("import", "tool-content"): "tool_content",
    ("export", "lifecycle"): "lifecycle",
}


def validate_wasm(path: Path) -> None:
    subprocess.run(
        ["wasm-tools", "validate", "--features", "all", str(path)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def record_version(versions: dict[str, str], field: str, version: str) -> None:
    previous = versions.setdefault(field, version)
    if previous != version:
        raise ValueError(f"conflicting {field} WIT versions {previous} and {version}")


def inspect_wit(path: Path) -> tuple[dict[str, str], list[str], list[str]]:
    res = subprocess.run(
        ["wasm-tools", "component", "wit", str(path)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    versions: dict[str, str] = {}
    imports: set[str] = set()
    capabilities: set[str] = set()

    for line in res.stdout.splitlines():
        m = INTERFACE_RE.match(line)
        if not m:
            continue
        direction, package, interface, version = m.groups()
        if direction == "import":
            imports.add(f"{package}/{interface}@{version}")
            if package == "microcrab:host" and interface not in ("host-info", "types"):
                capabilities.add(interface)
        namespace, name = package.split(":")
        if namespace == "microcrab" and name in PACKAGES:
            record_version(versions, name, version)
        if package == "microcrab:agent":
            optional = OPTIONAL_INTERFACES.get((direction, interface))
            if optional:
                record_version(versions, optional, version)
    if "agent" not in versions:
        raise ValueError("no versioned microcrab:agent interface found")
    return versions, sorted(imports), sorted(capabilities)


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
    fields = (*PACKAGES, *OPTIONAL_INTERFACES.values())
    for field in fields:
        parser.add_argument(f"--wit-{field.replace('_', '-')}", help="Expected WIT version")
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
    compatibility: dict[str, str] = {}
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
        try:
            versions, declared_imports, capabilities = inspect_wit(path)
            # Manifest schema v1 has one shared version for each compatibility field.
            for field, version in versions.items():
                record_version(compatibility, field, version)
        except ValueError as error:
            parser.error(f"{path.name}: {error}")
        digest, size_bytes = sha256_and_size(path)

        artifacts.append(
            {
                "name": name,
                "filename": path.name,
                "sha256": digest,
                "size_bytes": size_bytes,
                "abi_version": versions["agent"],
                "declared_imports": declared_imports,
                "capabilities": capabilities,
            }
        )
        sums_lines.append(f"{digest}  {path.name}")

    artifacts.sort(key=lambda item: item["name"])
    for field in fields:
        actual = compatibility.get(field)
        expected = getattr(args, f"wit_{field}")
        if field in PACKAGES and actual is None:
            parser.error(f"no versioned microcrab:{field} interface found in release artifacts")
        if expected is not None and expected != actual:
            parser.error(f"expected {field} WIT version {expected}, found {actual or 'no interface'}")

    manifest = {
        "schema_version": 1,
        "release_version": args.release_version,
        "published_at_utc": published_at,
        "source_repository": args.source_repository,
        "source_commit": args.source_commit,
        "core_commit": args.core_commit,
        "wit_compatibility": {key: compatibility[key] for key in fields if key in compatibility},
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
