#!/usr/bin/env python3
"""Check all simulator samples against the fixture's clock and compare timings."""

import argparse
import json
import math
import statistics
from pathlib import Path
from uuid import UUID


MODES = ("normal", "delayed")
WARMUPS = 2
MEASURED = 20
METRICS = {
    "launch_to_ready_ms": "XCUI launch → enabled + hittable",
    "today_to_ready_ms": "Today GET → ready notification",
    "today_to_wear_ms": "Today GET → wear POST",
    "final_page_elapsed_ms": "First final-page request → first complete body sent",
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate(row):
    require(isinstance(row, dict), "expected a completed sample object")
    require(row["mode"] in MODES, "invalid mode")
    require(type(row["wear_count"]) is int and row["wear_count"] == 1, "expected exactly one wear POST")
    outfit = UUID(row["outfit_id"])
    require(UUID(row["worn_outfit_id"]) == outfit, "wear POST targeted a different outfit")
    delay = row["delay_ms"]
    require(type(delay) is int and delay >= 0, "invalid delay_ms")
    require((delay > 0) == (row["mode"] == "delayed"), "delay_ms disagrees with mode")

    for field in ("created_ns", "today_requested_ns", "ready_received_ns", "wear_received_ns",
                  "page_one_requested_ns", "final_page_started_ns", "final_page_available_ns", "final_page_sent_ns"):
        require(type(row[field]) is int and row[field] >= 0, f"invalid {field}")
    created = row["created_ns"]
    today, ready, wear = row["today_requested_ns"], row["ready_received_ns"], row["wear_received_ns"]
    first, start, sent = row["page_one_requested_ns"], row["final_page_started_ns"], row["final_page_sent_ns"]
    require(created <= today <= ready <= wear, "out-of-order Today, ready or wear event")
    available = row["final_page_available_ns"]
    require(created <= first <= start <= available <= sent, "out-of-order wardrobe events")
    require(available - start >= delay * 1_000_000, "injected wardrobe delay did not elapse")
    require(type(row["cancelled_final_pages"]) is int and row["cancelled_final_pages"] >= 0,
            "invalid count of disconnected final-page requests")
    for name, stamp in (("ready", ready), ("wear", wear)):
        for suffix, boundary in (("available", available), ("", sent)):
            flag = f"{name}_before_final_page" + ("_" + suffix if suffix else "")
            require(row[flag] is (stamp < boundary), f"{flag} disagrees with fixture clock")

    duration = row["launch_to_ready_ms"]
    require(type(duration) in (int, float) and math.isfinite(duration) and duration >= 0,
            "invalid launch_to_ready_ms")
    for field, nanoseconds in (
        ("today_to_ready_ms", ready - today),
        ("today_to_wear_ms", wear - today),
        ("final_page_elapsed_ms", sent - start),
        ("today_to_final_page_start_ms", start - today),
        ("today_to_final_page_sent_ms", sent - today),
    ):
        value = row[field]
        require(type(value) in (int, float) and math.isclose(
            value, nanoseconds / 1_000_000, rel_tol=0, abs_tol=0.000001,
        ), f"{field} disagrees with fixture clock")
    return outfit


def read_samples(path):
    samples, outfits = {}, set()
    expected = {f"{mode}-{i}" for mode in MODES for i in range(WARMUPS + MEASURED)}
    with path.open(encoding="utf-8") as stream:
        for line_no, line in enumerate(stream, 1):
            try:
                row = json.loads(line)
                outfit = validate(row)
                key = row["sample_id"]
                require(key in expected and key.startswith(row["mode"] + "-"), f"unexpected sample {key!r}")
                require(key not in samples, f"duplicate sample {key!r}")
                require(outfit not in outfits, f"outfit ID reused in sample {key!r}")
                samples[key] = row
                outfits.add(outfit)
            except (AttributeError, KeyError, TypeError, ValueError, OverflowError) as error:
                raise ValueError(f"{path}:{line_no}: {error}") from error
    require(samples.keys() == expected, f"{path}: missing samples {sorted(expected - samples.keys())}")
    return samples


def post_wear_pages(path, samples):
    first_pages = {key: {} for key in samples}
    wears = {key: [] for key in samples}
    with path.open(encoding="utf-8") as stream:
        for line_no, line in enumerate(stream, 1):
            try:
                event = json.loads(line)
                key = event["sample_id"]
                require(event["outfit_id"] == samples[key]["outfit_id"] and event["mode"] == samples[key]["mode"],
                        "event belongs to a different launch")
                name, stamp = event["event"], event["monotonic_ns"]
                if name == "wear_received":
                    wears[key].append(stamp)
                elif name in ("page_one_requested", "final_page_started", "final_page_sent"):
                    round_id = event["round_id"]
                    rounds = first_pages[key]
                    if name == "page_one_requested":
                        require(round_id not in rounds, "round ID reused")
                        rounds[round_id] = []
                    rounds[round_id].append((name, stamp))
            except (KeyError, TypeError, ValueError) as error:
                raise ValueError(f"{path}:{line_no}: {error}") from error

    counts = {}
    for key, rounds in first_pages.items():
        wear = samples[key]["wear_received_ns"]
        require(wears[key] == [wear], f"{path}: {key} should have exactly one wear POST")
        post_wear = [events for events in rounds.values() if events[0][1] > wear]
        starts = sum(name == "final_page_started" for events in post_wear for name, _ in events)
        sent = sum(name == "final_page_sent" for events in post_wear for name, _ in events)
        require(sent > 0, f"{path}: {key} has no completed post-wear pagination")
        counts[key] = (len(post_wear), starts, sent)
    return counts


def percentiles(rows, key):
    values = sorted(row[key] for row in rows)
    return statistics.median(values), values[math.ceil(0.95 * len(values)) - 1]


def report(base, head):
    lines = [
        "## Today first interaction on the iOS Simulator",
        "",
        f"Each cell contains {MEASURED} launches per revision after {WARMUPS} warm-ups.",
        "Times are milliseconds. p50 is the median and p95 uses nearest rank. Δ is head minus base.",
        "Each launch starts a new app process on the reused simulator. The launch interval includes "
        "XCTest synchronization and accessibility queries up to the first observed enabled, hittable wear button. "
        "The fixture records the ready notification and receipt of the real wear POST on its own monotonic clock.",
        "",
        "| Wardrobe | Measurement | Base p50 | Head p50 | Δ p50 | Base p95 | Head p95 | Δ p95 |",
        "|---|---|---:|---:|---:|---:|---:|---:|",
    ]
    ordering = []
    for mode in MODES:
        delays = {s["delay_ms"] for revision in (base, head) for s in revision.values() if s["mode"] == mode}
        require(len(delays) == 1, f"{mode}: inconsistent injected delay across launches or revisions")
        scenario = f"{mode} ({delays.pop()} ms)"
        ids = [f"{mode}-{i}" for i in range(WARMUPS, WARMUPS + MEASURED)]
        left, right = [base[i] for i in ids], [head[i] for i in ids]
        for key, title in METRICS.items():
            b50, b95 = percentiles(left, key)
            h50, h95 = percentiles(right, key)
            lines.append(f"| {scenario} | {title} | {b50:.1f} | {h50:.1f} | {h50-b50:+.1f} | "
                         f"{b95:.1f} | {h95:.1f} | {h95-b95:+.1f} |")
        for rev, rows in (("Base", left), ("Head", right)):
            ready_held = sum(row["ready_before_final_page_available"] for row in rows)
            wear_held = sum(row["wear_before_final_page_available"] for row in rows)
            early_ready = sum(row["ready_before_final_page"] for row in rows)
            early_wear = sum(row["wear_before_final_page"] for row in rows)
            disconnected = sum(row["cancelled_final_pages"] for row in rows)
            ordering.append(f"| {scenario} | {rev} | {ready_held}/{MEASURED} | {wear_held}/{MEASURED} | "
                            f"{early_ready}/{MEASURED} | {early_wear}/{MEASURED} | {disconnected} |")
    lines.extend(["", "Release is the first instant the fixture allows a final-page response to start writing. "
                  "Sent is measured after flushing its full body.",
                  "", "| Wardrobe | Revision | Ready before release | Wear POST before release | "
                  "Ready before sent | Wear POST before sent | Observed disconnected final-page requests |",
                  "|---|---|---:|---:|---:|---:|---:|", *ordering, ""])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("base", "head", "base-events", "head-events", "output"):
        parser.add_argument("--" + arg, required=True, type=Path)
    args = parser.parse_args()
    try:
        base, head = read_samples(args.base), read_samples(args.head)
        markdown = report(base, head)
        lines = ["", "## Wardrobe pagination after a successful wear POST", "",
                 "Each first page supplies a distinct continuation offset in this 101-item wardrobe. "
                 "The request and full response for the last page can therefore be attributed to the same round.",
                 "", "| Wardrobe | Revision | First pages | Final requests | Complete final responses | "
                 "Launches with exactly one full round |", "|---|---|---:|---:|---:|---:|"]
        failures = []
        for label, path, samples in (("Base", args.base_events, base), ("Head", args.head_events, head)):
            counts = post_wear_pages(path, samples)
            for mode in MODES:
                measured = [counts[f"{mode}-{i}"] for i in range(WARMUPS, WARMUPS + MEASURED)]
                first, last, sent = map(sum, zip(*measured))
                lines.append(f"| {mode} | {label} | {first} | {last} | {sent} | "
                             f"{measured.count((1, 1, 1))}/{MEASURED} |")
            if label == "Head":
                failures = [f"{key}: {value}" for key, value in counts.items() if value != (1, 1, 1)]
        args.output.write_text(markdown + "\n".join(lines) + "\n", encoding="utf-8")
        require(not failures, "expected one first page, one final request and one complete final response "
                f"after wear in every head launch: {', '.join(failures)}")
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
