#!/usr/bin/env python3
"""Verify daily-built triton-ascend & AscendNPU-IR commits against fixed-time branch snapshots."""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Compare built BUILD_INFO commits against git --first-parent snapshots at a daily cutoff."
    )
    ap.add_argument("--root", default=os.environ.get("WS_DAILY_ROOT", os.path.expanduser("~/ws_daily")),
                    help="ws_daily root directory (default: $WS_DAILY_ROOT or ~/ws_daily)")
    ap.add_argument("--date", action="append", default=[],
                    help="Target date YYYYMMDD (repeatable)")
    ap.add_argument("--since", help="Check all local out/ dirs on or after YYYYMMDD")
    ap.add_argument("--all", action="store_true", help="Check all local out/ dirs")
    ap.add_argument("--variant", choices=("dev", "stable"), help="Filter by variant")
    ap.add_argument("--cutoff", default="01:00", help="Daily cutoff HH:MM (default: 01:00)")
    ap.add_argument("--tz", default="+0800", help="Timezone offset for cutoff (default: +0800)")
    ap.add_argument("--from-releases", action="store_true",
                    help="Also query GitHub releases via gh CLI to check rotated dates")
    ap.add_argument("--repo", default=os.environ.get("GH_RELEASE_REPO", "jqran/triton-ascend-wheels"),
                    help="GitHub repo for --from-releases")
    return ap.parse_args()


def load_build_info(path: str) -> dict[str, str] | None:
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        return None
    m_var = re.search(r"^variant:\s*(\S+)", text, re.M)
    m_ta = re.search(r"^triton-ascend:\s*branch=(\S+)\s+commit=([0-9a-f]+)", text, re.M)
    m_np = re.search(r"^AscendNPU-IR:\s*branch=(\S+)\s+commit=([0-9a-f]+)", text, re.M)
    if not (m_var and m_ta and m_np):
        return None
    return {
        "variant": m_var.group(1),
        "ta_branch": m_ta.group(1),
        "ta_sha": m_ta.group(2)[:8],
        "np_branch": m_np.group(1),
        "np_sha": m_np.group(2)[:8],
    }


def collect_local_records(root: str, dates: set[str], since: str | None,
                          check_all: bool, variant: str | None) -> list[dict]:
    out_dir = os.path.join(root, "out")
    if not os.path.isdir(out_dir):
        return []
    recs = []
    for name in sorted(os.listdir(out_dir)):
        full = os.path.join(out_dir, name)
        if os.path.islink(full) or not os.path.isdir(full):
            continue
        m = re.match(r"^(\d{8})_ta([0-9a-f]+)_npuir([0-9a-f]+)_([A-Za-z0-9_-]+)$", name)
        if not m:
            continue
        day = m.group(1)
        if dates and day not in dates:
            continue
        if since and day < since:
            continue
        if not dates and not since and not check_all:
            continue
        info = load_build_info(os.path.join(full, "BUILD_INFO.txt"))
        if not info:
            continue
        if variant and info["variant"] != variant:
            continue
        recs.append({"date": day, **info, "source": "local"})
    return recs


def collect_release_records(repo: str, dates: set[str], since: str | None,
                            check_all: bool, variant: str | None) -> list[dict]:
    gh = os.environ.get("GH_BIN", os.path.expanduser("~/.local/bin/gh"))
    if not os.path.exists(gh):
        gh = "gh"
    p = subprocess.run([gh, "api", f"repos/{repo}/releases?per_page=100"],
                       capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"gh api failed: {p.stderr.strip()[:200]}")
    releases = json.loads(p.stdout)
    mark_re = re.compile(r"<!-- variant:([^ ]+) -->\n(.*?)\n<!-- /variant:\1 -->", re.S)
    recs = []
    for rel in releases:
        day = rel.get("tag_name", "")
        if not re.fullmatch(r"\d{8}", day):
            continue
        if dates and day not in dates:
            continue
        if since and day < since:
            continue
        if not dates and not since and not check_all:
            continue
        body = rel.get("body") or ""
        for vm in mark_re.finditer(body):
            v = vm.group(1)
            if variant and v != variant:
                continue
            sec = vm.group(2)
            m_ta = re.search(r"\|\s*triton-ascend\s*\|\s*([^|\s]+)\s*\|\s*`([0-9a-f]+)`", sec)
            m_np = re.search(r"\|\s*AscendNPU-IR\s*\|\s*([^|\s]+)\s*\|\s*`([0-9a-f]+)`", sec)
            if not (m_ta and m_np):
                continue
            recs.append({
                "date": day,
                "variant": v,
                "ta_branch": m_ta.group(1),
                "ta_sha": m_ta.group(2)[:8],
                "np_branch": m_np.group(1),
                "np_sha": m_np.group(2)[:8],
                "source": "release",
            })
    return recs


def snapshot_sha(repo_dir: str, branch: str, iso_cutoff: str,
                 cache: dict[tuple[str, str, str], str]) -> str:
    key = (repo_dir, branch, iso_cutoff)
    if key in cache:
        return cache[key]
    if not os.path.isdir(os.path.join(repo_dir, ".git")):
        cache[key] = ""
        return ""
    ref = f"origin/{branch}"
    p = subprocess.run(
        ["git", "-C", repo_dir, "rev-list", "-1", "--first-parent", f"--before={iso_cutoff}", ref],
        capture_output=True, text=True, timeout=30,
    )
    sha = p.stdout.strip()[:8] if p.returncode == 0 else ""
    cache[key] = sha
    return sha


def main() -> int:
    a = parse_args()
    dates = set(a.date)
    if not dates and not a.since and not a.all:
        a.all = True

    local_recs = collect_local_records(a.root, dates, a.since, a.all, a.variant)
    by_key: dict[tuple[str, str], dict] = {(r["date"], r["variant"]): r for r in local_recs}
    if a.from_releases:
        for r in collect_release_records(a.repo, dates, a.since, a.all, a.variant):
            by_key.setdefault((r["date"], r["variant"]), r)

    records = [by_key[k] for k in sorted(by_key)]
    if not records:
        print("check_snapshots: no matching build records found")
        return 0

    try:
        hh, mm = [int(x) for x in a.cutoff.split(":", 1)]
    except ValueError:
        print(f"check_snapshots: invalid --cutoff '{a.cutoff}' (expected HH:MM)", file=sys.stderr)
        return 2

    repo_dirs = {
        ("dev", "ta"): os.path.join(a.root, "src", "triton-ascend"),
        ("dev", "np"): os.path.join(a.root, "src", "AscendNPU-IR"),
        ("stable", "ta"): os.path.join(a.root, "stable", "src", "triton-ascend"),
        ("stable", "np"): os.path.join(a.root, "stable", "src", "AscendNPU-IR"),
    }
    cache: dict[tuple[str, str, str], str] = {}
    mismatches = []

    print(f"{'date':8s}  {'variant':6s}  {'built_TA':8s}  {'built_NP':8s}  {'snap_TA':8s}  {'snap_NP':8s}  {'src':7s}  status")
    for r in records:
        dt = datetime.strptime(r["date"], "%Y%m%d") + timedelta(hours=hh, minutes=mm)
        iso = f"{dt:%Y-%m-%d %H:%M:%S} {a.tz}"
        ta_dir = repo_dirs.get((r["variant"], "ta"), "")
        np_dir = repo_dirs.get((r["variant"], "np"), "")
        snap_ta = snapshot_sha(ta_dir, r["ta_branch"], iso, cache) if ta_dir else ""
        snap_np = snapshot_sha(np_dir, r["np_branch"], iso, cache) if np_dir else ""

        diffs = []
        if not snap_ta:
            diffs.append("TA?")
        elif r["ta_sha"] != snap_ta:
            diffs.append("TA")
        if not snap_np:
            diffs.append("NPUIR?")
        elif r["np_sha"] != snap_np:
            diffs.append("NPUIR")

        status = "/".join(diffs) if diffs else "OK"
        print(f"{r['date']:8s}  {r['variant']:6s}  {r['ta_sha']:8s}  {r['np_sha']:8s}  "
              f"{(snap_ta or '?'):8s}  {(snap_np or '?'):8s}  {r['source']:7s}  {status}")
        if diffs:
            mismatches.append((r, snap_ta, snap_np, status))

    print(f"\nChecked: {len(records)}, mismatches: {len(mismatches)}")
    return 1 if mismatches else 0


if __name__ == "__main__":
    sys.exit(main())
