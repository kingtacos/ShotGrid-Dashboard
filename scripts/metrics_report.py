#!/usr/bin/env python3
"""Summarise logs/metrics.jsonl (written by the app, Metrics.swift) for UI work.

    python3 scripts/metrics_report.py                # your sessions, all days
    python3 scripts/metrics_report.py --days 3       # the last three days
    python3 scripts/metrics_report.py --mode all     # test and demo runs too

What it prints: what you click and how often, repeat clicks (a click that gave no
feedback), time spent per list, list switches and freezes, ShotGrid and Houdini call
times, Run Shot steps and questions, Claude rounds and the review between them.
Read-only; standard library only.
"""
import argparse
import collections
import datetime as dt
import json
import pathlib
import statistics

ROOT = pathlib.Path(__file__).resolve().parent.parent


def load(path, mode, days):
    since = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days) if days else None
    rows = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if mode != "all" and row.get("mode") != mode:
            continue
        when = dt.datetime.fromisoformat(row["t"].replace("Z", "+00:00"))
        if since and when < since:
            continue
        row["_t"] = when
        rows.append(row)
    return rows


def pct(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * p))] if values else None


def timing(values):
    if not values:
        return "-"
    return f"n={len(values)} median={statistics.median(values):.0f} p90={pct(values, .9):.0f} max={max(values):.0f}"


def section(title):
    print(f"\n## {title}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--file", default=str(ROOT / "logs/metrics.jsonl"))
    parser.add_argument("--mode", default="app", help="app (default), dev, test, demo, profile or all")
    parser.add_argument("--days", type=float, default=0, help="only the last N days (0: everything)")
    args = parser.parse_args()
    path = pathlib.Path(args.file)
    if not path.exists():
        print(f"No metrics yet at {path}. The app writes them as you use it.")
        return
    rows = load(path, args.mode, args.days)
    if not rows:
        print("No events for that mode and period.")
        return
    by = collections.defaultdict(list)
    for row in rows:
        by[row["ev"]].append(row)
    first, last = rows[0]["_t"], rows[-1]["_t"]
    print(f"# Dashboard metrics: {len(rows)} events, {first:%Y-%m-%d %H:%M} to {last:%Y-%m-%d %H:%M} UTC,"
          f" mode {args.mode}, {len(by['launch'])} launches")

    section("Events per day")
    days = collections.Counter(row["_t"].date().isoformat() for row in rows)
    for day, count in sorted(days.items()):
        print(f"  {day}  {count}")

    section("Clicks (most first)")
    clicks = collections.Counter()
    for row in by["click"]:
        # The button's title, or the ⋯ menu's item (card_more · open_scene).
        what = row.get("button") or row.get("item")
        label = row["action"] + (f" · {what}" if what else "")
        clicks[label] += 1
    for label, count in clicks.most_common(30):
        print(f"  {count:5}  {label}")
    repeats = collections.Counter(row["action"] for row in by["repeat_click"])
    if repeats:
        print("  Repeat clicks within 2 s (no feedback?):", ", ".join(f"{k} ×{v}" for k, v in repeats.most_common()))

    section("Time per list and switches")
    dwell = collections.defaultdict(int)
    for row in by["dwell"]:
        dwell[row["list"]] += row.get("s", 0)
    for name, seconds in sorted(dwell.items(), key=lambda kv: -kv[1]):
        print(f"  {name:14} {seconds / 60:6.1f} min")
    switches = collections.defaultdict(list)
    for row in by["switch"]:
        switches[row["list"]].append(row["ms"])
    for name, values in sorted(switches.items(), key=lambda kv: -len(kv[1])):
        print(f"  switch {name:14} ms {timing(values)}")
    tabs = collections.Counter(row["to"] for row in by["details_tab"])
    if tabs:
        print("  Details tab picked:", ", ".join(f"{k} ×{v}" for k, v in tabs.most_common()))
    for event in ("notes_filter", "inbox_filter"):
        picked = collections.Counter(row["to"] for row in by[event])
        if picked:
            print(f"  {event}:", ", ".join(f"{k} ×{v}" for k, v in picked.most_common()))

    section("Freezes over 150 ms (StallMonitor)")
    stalls = collections.defaultdict(list)
    for row in by["stall"]:
        stalls[(row.get("list", "?"), row.get("tab", "?"))].append(row["ms"])
    total = sum(sum(v) for v in stalls.values())
    print(f"  {sum(len(v) for v in stalls.values())} freezes, {total / 1000:.1f} s in all")
    for (name, tab), values in sorted(stalls.items(), key=lambda kv: -sum(kv[1])):
        print(f"  list {name:12} tab {tab:8} {timing(values)} ms")
    # What came just before each freeze (within 1 s), when the app logged it.
    after = collections.Counter()
    for row in by["stall"]:
        recent = [what for what in ("switch", "select", "data", "run")
                  if 0 <= row.get(f"after_{what}_ms", -1) <= 1000 + row["ms"]]
        after[", ".join(recent) or "nothing logged"] += 1
    if any(key != "nothing logged" for key in after):
        print("  Within a second after:", ", ".join(f"{k} ×{v}" for k, v in after.most_common()))

    section("ShotGrid helper calls (ms)")
    calls = collections.defaultdict(list)
    failed = collections.Counter()
    for row in by["sg"]:
        calls[row["call"]].append(row["ms"])
        failed[row["call"]] += not row.get("ok", True)
    for name, values in sorted(calls.items(), key=lambda kv: -sum(kv[1])):
        print(f"  {name:16} {timing(values)}" + (f"  failed {failed[name]}" if failed[name] else ""))

    section("Houdini calls (ms)")
    calls = collections.defaultdict(list)
    failed = collections.Counter()
    for row in by["houdini"]:
        calls[row["op"]].append(row["ms"])
        failed[row["op"]] += not row.get("ok", True)
    for name, values in sorted(calls.items(), key=lambda kv: -sum(kv[1])):
        print(f"  {name:22} {timing(values)}" + (f"  failed {failed[name]}" if failed[name] else ""))

    section("Run Shot")
    starts = [row for row in by["click"] if row["action"] == "run_start"]
    shapes = collections.Counter(
        "one step" if len(row.get("steps", [])) == 1 else f"{len(row.get('steps', []))} steps" for row in starts)
    print("  Starts:", ", ".join(f"{k} ×{v}" for k, v in shapes.most_common()) or "-")
    first_steps = collections.Counter(row["steps"][0] for row in starts if row.get("steps"))
    print("  First step:", ", ".join(f"{k} ×{v}" for k, v in first_steps.most_common()) or "-")
    ends = collections.Counter(row["state"] for row in by["run_end"])
    print("  Ends:", ", ".join(f"{k} ×{v}" for k, v in ends.most_common()) or "-",
          "· run time s", timing([row["s"] for row in by["run_end"] if row.get("s", -1) >= 0]))
    asked = collections.Counter((row["kind"], row.get("auto", False)) for row in by["run_question"])
    for (kind, auto), count in asked.most_common():
        print(f"  question {kind:18} ×{count}" + (" (answered for you)" if auto else ""))
    answers = [row for row in by["click"] if row["action"] == "run_answer"]
    waits = collections.defaultdict(list)
    for row in answers:
        if row.get("waited_s", -1) >= 0:
            waits[row["kind"]].append(row["waited_s"])
    for kind, values in waits.items():
        print(f"  waited on you for {kind}: s {timing(values)}")

    run_tab = collections.Counter(
        row["action"] + (f" · {row.get('what') or row.get('where')}" if row.get("what") or row.get("where") else "")
        for row in by["click"] if row["action"] in ("run_all", "run_check", "run_fold", "round_fold"))
    print("  Run tab:", ", ".join(f"{k} ×{v}" for k, v in run_tab.most_common()) or "-")

    section("Claude revision rounds")
    rounds = [row for row in by["click"] if row["action"] == "round_start"]
    print(f"  {len(rounds)} started on {len({row['shot'] for row in rounds})} shots;"
          f" ends: " + ", ".join(f"{k} ×{v}" for k, v in collections.Counter(r["state"] for r in by["round_end"]).items()))
    print("  round length s", timing([row["s"] for row in by["round_end"]]))
    print("  review: round end → playblast opened s",
          timing([row["after_round_s"] for row in by["click"] if row["action"] == "open_playblast" and row.get("after_round_s", -1) >= 0]))
    print("  review: playblast opened → next round s",
          timing([row["after_review_s"] for row in rounds if row.get("after_review_s", -1) >= 0]))
    with_frames = sum(1 for row in rounds if row.get("frames", 0))
    shots = sum(1 for row in rounds if row.get("screenshots", 0))
    print(f"  requests naming a frame: {with_frames} of {len(rounds)}; with screenshots: {shots}")

    section("Media and lookups")
    print(f"  viewer opens {len(by['viewer_open'])}, Quick Look {len(by['quicklook'])}, links {len(by['link'])}")


if __name__ == "__main__":
    main()
