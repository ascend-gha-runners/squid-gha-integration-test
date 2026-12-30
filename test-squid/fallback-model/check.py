#!/usr/bin/env python3
"""M1 offline fallback-model check (pure Python stdlib; no network/helm/pytest)."""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import time
from pathlib import Path

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))

from fbmodel.invariants import run_checks  # noqa: E402
from fbmodel.mutations import run_mutations  # noqa: E402


def sem_hash(obj):
    return "sha256:" + hashlib.sha256(
        json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).hexdigest()


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--facts", default=str(BASE / "facts" / "snapshot.json"))
    p.add_argument("--declared", default=str(BASE / "declared" / "expectations.json"))
    p.add_argument("--report-dir", default="/tmp/test-squid-results/fallback-model")
    p.add_argument("--strict-residuals", action="store_true",
                   help="fail if any declared residual is observed (enable only after config fixes)")
    p.add_argument("--no-mutations", action="store_true", help="skip the mutation suite (fast local iteration)")
    args = p.parse_args(argv)

    t0 = time.time()
    facts = json.loads(Path(args.facts).read_text(encoding="utf-8"))
    declared = json.loads(Path(args.declared).read_text(encoding="utf-8"))

    # integrity: semantic_hash must match the committed semantic sections
    semantic = {k: facts.get(k) for k in ("clusters", "variants", "artifacts", "fixtures")}
    recomputed = sem_hash(semantic)
    integrity_fail = None
    if facts.get("semantic_hash") != recomputed:
        integrity_fail = {"id": "FACTS-INTEGRITY", "detail": f"semantic_hash mismatch: facts={facts.get('semantic_hash')} computed={recomputed}"}

    res = run_checks(facts, declared, strict_residuals=args.strict_residuals)
    t_checks = time.time() - t0

    muts = []
    if not args.no_mutations:
        t1 = time.time()
        muts = run_mutations(facts, declared)
        t_mut = time.time() - t1
    else:
        t_mut = 0.0

    failures = list(res["failures"])
    if integrity_fail:
        failures.insert(0, integrity_fail)
    mut_undetected = [m for m in muts if not m["detected"]]
    total = time.time() - t0
    ok = not failures and not mut_undetected

    prov = facts.get("provenance", {})
    counts = res["counts"]
    lines = []
    lines.append("fallback 模型检查（M1）")
    lines.append("=" * 72)
    lines.append(f"source: {prov.get('source_repo')} {prov.get('source_ref')}@{prov.get('source_commit')}")
    lines.append(f"chart: {prov.get('chart_version')} | helm: {prov.get('helm_version')} | generated: {prov.get('generated_at')}")
    lines.append(f"semantic_hash: {facts.get('semantic_hash')}")
    lines.append(f"facts: {args.facts}")
    lines.append("")
    lines.append(f"RESULT: {'PASS' if ok else 'FAIL'}  hard_failures={len(failures)} "
                 f"residuals={len(res['observed_residual_ids'])} mutations={len(muts)} "
                 f"mutations_detected={len(muts) - len(mut_undetected)}/{len(muts)} duration={total:.2f}s")
    lines.append("")
    lines.append("HARD INVARIANTS")
    if not failures:
        lines.append("  PASS (all hard invariants hold on the committed semantic facts)")
    else:
        for f in failures[:100]:
            lines.append(f"  FAIL {f['id']}: {f['detail']}")
        if len(failures) > 100:
            lines.append(f"  ... {len(failures) - 100} more failures, see report file")
    lines.append("")
    lines.append("RESIDUALS (declared known gaps; NOT silently ignored)")
    allow = {r["id"]: r for r in declared.get("residual_allowlist", [])}
    for rid in res["observed_residual_ids"]:
        hits = res["residuals"][rid]
        meta = allow.get(rid, {})
        lines.append(f"  [{rid}] hits={len(hits)}")
        lines.append(f"    reason: {meta.get('reason', '<UNDECLARED>')}")
        lines.append(f"    tracking: {meta.get('tracking', '-')}")
        for h in hits[:3]:
            lines.append(f"    e.g. {h}")
    if not res["observed_residual_ids"]:
        lines.append("  none observed")
    if res["residual_allowlist_unused"]:
        lines.append(f"  allowlist entries unused this run: {res['residual_allowlist_unused']}")
    lines.append("")
    lines.append("MUTATION SUITE (checker must detect each corruption)")
    for m in muts:
        lines.append(f"  {'PASS' if m['detected'] else 'FAIL'} {m['name']}: expected={m['expected']} observed={m['observed']}")
    if not muts:
        lines.append("  SKIPPED (--no-mutations)")
    lines.append("")
    lines.append("COUNTS / COVERAGE")
    for k in sorted(counts):
        lines.append(f"  {k}: {counts[k]}")
    lines.append("")
    lines.append("Note: model coverage is finite-state: 80 switch combinations, 16 clusters, "
                 "corpus URL classes, all 2^n fallback-tier masks, sampled status/redirect/body matrices. "
                 "Actual nginx/squid/upstream behavior is evidenced by W8/W12 and the local harness, not proven here.")
    lines.append(f"durations: checks={t_checks:.2f}s mutations={t_mut:.2f}s total={total:.2f}s")
    report = "\n".join(lines) + "\n"

    rdir = Path(args.report_dir)
    rdir.mkdir(parents=True, exist_ok=True)
    (rdir / "report.txt").write_text(report, encoding="utf-8")
    (rdir / "summary.json").write_text(json.dumps({
        "ok": ok,
        "source_commit": prov.get("source_commit"),
        "semantic_hash": facts.get("semantic_hash"),
        "hard_failures": len(failures),
        "residuals": res["observed_residual_ids"],
        "residual_counts": {k: len(v) for k, v in res["residuals"].items()},
        "mutations": muts,
        "counts": counts,
        "duration_s": round(total, 2),
    }, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    (rdir / "timings.tsv").write_text(
        "stage\tstatus\tseconds\n"
        f"fallback-model\t{'PASS' if ok else 'FAIL'}\t{total:.2f}\n"
        f"checks\t{'PASS' if not failures else 'FAIL'}\t{t_checks:.2f}\n"
        f"mutations\t{'PASS' if not mut_undetected else 'FAIL'}\t{t_mut:.2f}\n",
        encoding="utf-8",
    )
    print(report)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
