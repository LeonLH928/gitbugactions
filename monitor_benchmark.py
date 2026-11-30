#!/usr/bin/env python3
"""Live terminal monitor for the GitBug-Actions 5-step benchmark collection pipeline."""

import argparse
import glob
import json
import os
import shutil
import subprocess
import sys
import time
from collections import Counter
from datetime import datetime


def count_jsonl_lines(path: str) -> int:
    if not os.path.exists(path):
        return 0
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return sum(1 for line in f if line.strip())


def scan_jsonl_dir(directory: str):
    files = sorted(glob.glob(os.path.join(directory, "*.json")))
    records = 0
    strategies = Counter()
    languages = Counter()
    with_incoming_diff = 0

    for fp in files:
        with open(fp, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                records += 1
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                strategies[obj.get("strategy", "UNKNOWN")] += 1
                languages[(obj.get("language") or "unknown").lower()] += 1
                if obj.get("incoming_diff"):
                    with_incoming_diff += 1

    return {
        "files": len(files),
        "records": records,
        "strategies": strategies,
        "languages": languages,
        "with_incoming_diff": with_incoming_diff,
    }


def scan_repos_dir(directory: str):
    files = sorted(glob.glob(os.path.join(directory, "*.json")))
    languages = Counter()
    with_tests = 0
    for fp in files:
        try:
            with open(fp, "r", encoding="utf-8", errors="replace") as f:
                data = json.load(f)
            languages[(data.get("language") or "unknown").lower()] += 1
            if data.get("number_of_test_actions", 0) > 0:
                with_tests += 1
        except Exception:
            continue
    return {"files": len(files), "with_tests": with_tests, "languages": languages}


def scan_filter_dir(directory: str):
    non_flaky = count_jsonl_lines(os.path.join(directory, "non-flaky.json"))
    flaky = count_jsonl_lines(os.path.join(directory, "flaky.json"))
    fail_path = os.path.join(directory, "fail.json")
    fail_total = 0
    fail_infra = 0
    if os.path.exists(fail_path):
        with open(fail_path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                fail_total += 1
                try:
                    if json.loads(line).get("infra_failure"):
                        fail_infra += 1
                except json.JSONDecodeError:
                    pass
    return {
        "non_flaky": non_flaky,
        "flaky": flaky,
        "fail": fail_total,
        "fail_infra": fail_infra,
    }


def count_export_entries(directory: str) -> int:
    if not os.path.exists(directory):
        return 0
    total = 0
    for _, _, files in os.walk(directory):
        total += sum(1 for f in files if f.endswith(".tar.gz") or f.endswith(".tar") or f.endswith(".json"))
    return total


def dir_size_human(path: str) -> str:
    if not os.path.exists(path):
        return "0 B"
    try:
        out = subprocess.check_output(["du", "-sh", path], text=True, stderr=subprocess.DEVNULL)
        return out.split()[0]
    except Exception:
        return "N/A"


def latest_log_tail(log_dir: str, lines: int = 8):
    logs = glob.glob(os.path.join(log_dir, "*.log"))
    if not logs:
        return None, []
    newest = max(logs, key=os.path.getmtime)
    with open(newest, "r", encoding="utf-8", errors="replace") as f:
        tail = [ln.rstrip("\n") for ln in f.readlines()[-lines:]]
    return newest, tail


def render(session_dir: str, tail_lines: int = 8) -> str:
    now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    repos_info = scan_repos_dir(os.path.join(session_dir, "repos"))
    bugs_info = scan_jsonl_dir(os.path.join(session_dir, "out_bugs"))
    export_count = count_export_entries(os.path.join(session_dir, "export"))
    filter_info = scan_filter_dir(os.path.join(session_dir, "filter"))
    manifest_path = os.path.join(session_dir, "bugs", "benchmark_manifest.json")

    disk_total, disk_used, disk_free = shutil.disk_usage(session_dir if os.path.exists(session_dir) else ".")
    free_gb = disk_free / (1024 ** 3)
    sess_size = dir_size_human(session_dir)

    out = [
        f"=== GitBug-Actions 5-Step Monitor | {now} ===",
        f"Session : {session_dir} (Size: {sess_size} | Disk free: {free_gb:.1f} GB)",
        "-" * 72,
        f"Step 1 (repos)    : {repos_info['files']} files ({repos_info['with_tests']} w/ tests) | langs: {dict(repos_info['languages'])}",
        f"Step 2 (out_bugs) : {bugs_info['files']} repo files, {bugs_info['records']} commits ({bugs_info['with_incoming_diff']} w/ incoming_diff)",
        f"   Strategies     : {dict(bugs_info['strategies'])}",
        f"   Languages      : {dict(bugs_info['languages'])}",
        f"Step 3 (export)   : {export_count} exported artifacts",
        f"Step 4 (filter)   : non-flaky={filter_info['non_flaky']} | flaky={filter_info['flaky']} | fail={filter_info['fail']} (infra={filter_info['fail_infra']})",
    ]

    if os.path.exists(manifest_path):
        try:
            with open(manifest_path, "r", encoding="utf-8") as f:
                manifest = json.load(f)
            out.append(
                f"Step 5 (organize) : DONE | total={manifest.get('total_instances', 0)} | types={manifest.get('type_distribution', {})}"
            )
        except Exception as e:
            out.append(f"Step 5 (organize) : Error reading manifest ({e})")
    else:
        out.append("Step 5 (organize) : Pending")

    log_file, tail = latest_log_tail(os.path.join(session_dir, "logs"), tail_lines)
    if log_file:
        out.append("-" * 72)
        out.append(f"Latest log: {os.path.basename(log_file)}")
        for ln in tail:
            out.append(f"  {ln}")
    return "\n".join(out)


def main():
    parser = argparse.ArgumentParser(description="Monitor GitBug-Actions benchmark collection.")
    parser.add_argument(
        "--session-dir",
        default="data/experiments/benchmark_100",
        help="Path to the experiment directory (default: data/experiments/benchmark_100)",
    )
    parser.add_argument("--interval", type=int, default=5, help="Refresh interval in seconds (default: 5)")
    parser.add_argument("--tail", type=int, default=8, help="Number of trailing log lines to show (default: 8)")
    parser.add_argument("--once", action="store_true", help="Print a single snapshot and exit")
    args = parser.parse_args()

    if args.once:
        print(render(args.session_dir, args.tail))
        return

    try:
        while True:
            if sys.stdout.isatty():
                print("\033[2J\033[H", end="")
            print(render(args.session_dir, args.tail), flush=True)
            time.sleep(args.interval)
    except KeyboardInterrupt:
        print("\nStopped monitor.")


if __name__ == "__main__":
    main()
