#!/usr/bin/env python3
"""Local drift check: re-extract facts from ascend-ci-deployment and compare
normalized semantic hash + provenance source-file hashes with committed facts."""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))

import extract  # noqa: E402


def _sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--deployment-root", required=True)
    p.add_argument("--facts", default=str(BASE / "facts" / "snapshot.json"))
    p.add_argument("--source-commit", default=None, help="defaults to facts.provenance.source_commit")
    p.add_argument("--semantic-diff", action="store_true")
    args = p.parse_args(argv)
    old = json.loads(Path(args.facts).read_text(encoding="utf-8"))
    prov = old.get("provenance", {})
    new = extract.build_snapshot(
        Path(args.deployment_root),
        source_ref=prov.get("source_ref", "feat/remove-rust-fallback"),
        source_commit=args.source_commit or prov.get("source_commit"),
        disabled_ref=(prov.get("disabled_baseline") or {}).get("ref", "main"),
        disabled_commit=(prov.get("disabled_baseline") or {}).get("commit", "2e7d90b86"),
    )
    print(f"existing semantic_hash={old.get('semantic_hash')}")
    print(f"new      semantic_hash={new.get('semantic_hash')}")
    old_src = prov.get("source_files", {})
    new_src = new["provenance"]["source_files"]
    src_changed = []
    for k in sorted(set(old_src) | set(new_src)):
        if old_src.get(k) != new_src.get(k):
            src_changed.append(k)
    print(f"source file hashes changed: {len(src_changed)}")
    for k in src_changed:
        print(f"  {k}: {old_src.get(k)} -> {new_src.get(k)}")
    if args.semantic_diff:
        for line in extract.semantic_diff(old, new):
            print(line)
    semantic_ok = old.get("semantic_hash") == new.get("semantic_hash")
    print("drift check:", "OK" if (semantic_ok and not src_changed) else "DRIFT")
    if not semantic_ok:
        print("ACTION: run extract.py to refresh; review --semantic-diff; update declared if design changed.")
    elif src_changed:
        print("ACTION: run extract.py to refresh provenance (semantic facts unchanged; no semantic churn).")
    return 0 if (semantic_ok and not src_changed) else 1


if __name__ == "__main__":
    sys.exit(main())
