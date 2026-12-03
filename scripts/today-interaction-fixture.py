#!/usr/bin/env python3
"""Loopback API for the Today simulator benchmark. Each finished sample produces one JSONL row."""

import argparse
import json
import math
import re
import threading
import time
import uuid
from contextlib import ExitStack
from datetime import date
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


DEV_USER = "00000000-0000-4000-8000-000000000001"
SAMPLE_ROUTE = re.compile(r"/samples/([A-Za-z0-9_-]{1,80})(?:/(ready|finish))?")
WEAR_ROUTE = re.compile(r"/v1/recommendations/outfits/([a-f0-9-]+)/wear")


class Sample:
    def __init__(self, name, mode, day, delay_ms):
        self.name = name
        self.mode = mode
        self.day = day
        self.delay_ms = delay_ms if mode == "delayed" else 0
        self.outfit_id = str(uuid.uuid4())
        self.items = []
        for index in range(101):
            category, title, color = ("bottom", "藏蓝长裤", "navy") if index == 0 else ("top", "白色衬衫", "white")
            self.items.append({
                "item_id": str(uuid.uuid4()), "title": title, "display_name": title, "category": category,
                "color_main": color, "fit_status": "unknown", "status": "wearable",
            })
        self.times = {"created_ns": time.monotonic_ns()}
        self.launch_to_ready_ms = None
        self.first_page_times = {}
        self.wear_count = 0
        self.worn_outfit_id = None
        self.cancelled_final_pages = 0
        self.finished = None

    def today(self):
        pieces = [{key: item[key] for key in ("item_id", "title", "category")}
                  for item in (self.items[-1], self.items[0])]
        return {"recommendation_date": self.day, "status": "ready", "outfits": [{
            "outfit_id": self.outfit_id, "type": "safe", "title": "今日搭配", "reason": "轻便舒适，适合出门。",
            "wear_state": {"worn_date": self.day, "is_worn": self.wear_count > 0}, "items": pieces,
        }]}

    def snapshot(self):
        def duration(start, end):
            if start not in self.times or end not in self.times:
                return None
            return (self.times[end] - self.times[start]) / 1_000_000

        def before(event, other):
            if event not in self.times or other not in self.times:
                return None
            return self.times[event] < self.times[other]

        return {
            "sample_id": self.name, "mode": self.mode, "day": self.day, "delay_ms": self.delay_ms,
            "outfit_id": self.outfit_id, "worn_outfit_id": self.worn_outfit_id, "wear_count": self.wear_count,
            "launch_to_ready_ms": self.launch_to_ready_ms,
            "today_to_ready_ms": duration("today_requested_ns", "ready_received_ns"),
            "today_to_wear_ms": duration("today_requested_ns", "wear_received_ns"),
            "today_to_final_page_start_ms": duration("today_requested_ns", "final_page_started_ns"),
            "today_to_final_page_sent_ms": duration("today_requested_ns", "final_page_sent_ns"),
            "final_page_elapsed_ms": duration("final_page_started_ns", "final_page_sent_ns"),
            "ready_before_final_page": before("ready_received_ns", "final_page_sent_ns"),
            "wear_before_final_page": before("wear_received_ns", "final_page_sent_ns"),
            "ready_before_final_page_available": before("ready_received_ns", "final_page_available_ns"),
            "wear_before_final_page_available": before("wear_received_ns", "final_page_available_ns"),
            "cancelled_final_pages": self.cancelled_final_pages, **self.times,
        }


class HTTPProblem(Exception):
    def __init__(self, status, reason):
        self.status, self.reason = status, reason


class Fixture(ThreadingHTTPServer):
    def __init__(self, port, delay_ms, output, events):
        super().__init__(("127.0.0.1", port), Handler)
        self.output, self.events = output, events
        self.delay_ms = delay_ms
        self.changed = threading.Condition()
        self.active = None
        self.samples = {}

    def mark(self, sample, event, stamp=None, *, round_id=None):
        # All callers hold changed. Requests retain the sample captured on entry across any sleep.
        stamp = stamp if stamp is not None else time.monotonic_ns()
        sample.times.setdefault(event + "_ns", stamp)
        if self.events:
            record = {"sample_id": sample.name, "mode": sample.mode, "outfit_id": sample.outfit_id,
                      "event": event, "monotonic_ns": stamp}
            if round_id is not None:
                record["round_id"] = round_id
            json.dump(record, self.events)
            self.events.write("\n")
            self.events.flush()
        self.changed.notify_all()

    def finish(self, sample):
        if sample.finished is not None:
            return sample.finished
        if sample.launch_to_ready_ms is None or sample.wear_count != 1:
            raise HTTPProblem(409, "expected a ready callback and exactly one matching wear POST")
        # An initial page may still be in flight when wear returns. Wait for a
        # complete response from a round whose first page was requested after wear.
        self.changed.wait_for(lambda: "post_wear_final_page_sent_ns" in sample.times,
                              timeout=2 * self.delay_ms / 1000 + 5)
        if sample.finished is not None:
            return sample.finished
        required = {"page_one_requested_ns", "final_page_started_ns", "final_page_available_ns",
                    "final_page_sent_ns", "post_wear_final_page_sent_ns"}
        if not required.issubset(sample.times) or sample.wear_count != 1:
            raise HTTPProblem(409, "waiting for both wardrobe pages and exactly one wear POST")
        row = sample.snapshot()
        self.output.write(json.dumps(row, allow_nan=False) + "\n")
        self.output.flush()
        sample.finished = row
        return row


class Handler(BaseHTTPRequestHandler):
    def read_object(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            if not 0 <= length <= 4096:
                raise ValueError
            value = json.loads(self.rfile.read(length))
            if not isinstance(value, dict):
                raise ValueError
            return value
        except (ValueError, UnicodeDecodeError):
            raise HTTPProblem(400, "expected a small JSON object") from None

    def reply(self, status, payload):
        data = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def api_reply(self, data):
        self.reply(200, {"code": 0, "message": "ok", "data": data})

    def sample_control(self, name, action, stamp):
        server = self.server
        body = self.read_object() if self.command == "POST" and action != "finish" else {}
        with server.changed:
            sample = server.samples.get(name)
            if self.command == "POST" and action is None:
                if sample is not None or (server.active is not None and server.active.finished is None):
                    raise HTTPProblem(409, "sample already exists or previous sample is still active")
                mode, day = body.get("mode"), body.get("day")
                if (mode not in ("normal", "delayed") or not isinstance(day, str)
                        or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", day)):
                    raise HTTPProblem(400, "provide mode and local YYYY-MM-DD")
                try:
                    date.fromisoformat(day)
                except ValueError:
                    raise HTTPProblem(400, "invalid local date") from None
                sample = Sample(name, mode, day, server.delay_ms)
                server.active = server.samples[name] = sample
                server.mark(sample, "sample_created", sample.times["created_ns"])
                return 201, sample.snapshot()
            if sample is None:
                raise HTTPProblem(404, "unknown sample")
            if self.command == "GET" and action is None:
                return 200, sample.finished or sample.snapshot()
            if self.command != "POST" or action not in ("finish", "ready"):
                raise HTTPProblem(405, "unsupported sample operation")
            if action == "finish":
                return 200, server.finish(sample)
            if sample.finished or sample is not server.active or "ready_received_ns" in sample.times:
                raise HTTPProblem(409, "ready callback must belong to the active sample and occur once")
            ms = body.get("launch_to_ready_ms")
            if type(ms) not in (int, float) or not math.isfinite(ms) or ms <= 0:
                raise HTTPProblem(400, "invalid launch_to_ready_ms")
            if sample.times.get("today_requested_ns", stamp + 1) > stamp or sample.wear_count:
                raise HTTPProblem(409, "ready callback must follow Today and precede wear")
            sample.launch_to_ready_ms = ms
            server.mark(sample, "ready_received", stamp)
            return 200, sample.snapshot()

    def app_request(self, path, query, stamp):
        server = self.server
        with server.changed:
            sample = server.active
            # finish captures the timing snapshot. Continue logging this process
            # until XCTest terminates it and creates the next sample.
            if sample is None:
                raise HTTPProblem(409, "no active sample")
            if stamp < sample.times["created_ns"]:
                raise HTTPProblem(409, "request predates the active sample")
            if self.headers.get("X-User-Id") != DEV_USER:
                raise HTTPProblem(403, "fixture expects the Debug dev user")
            if self.command == "GET" and path == "/v1/recommendations/today":
                server.mark(sample, "today_requested", stamp)
                data = sample.today()
            elif self.command == "GET" and path == "/v1/wardrobe-items":
                if query.keys() != {"limit", "offset"} or query["limit"] != ["100"] or len(query["offset"]) != 1:
                    raise HTTPProblem(422, "expected one offset and a page limit of 100")
                offset_value = query["offset"][0]
                if offset_value == "0":
                    # A distinct valid page size gives each round a distinct next
                    # offset, even if two concurrent requests are both for page 1.
                    page_size = 100 - len(sample.first_page_times)
                    if page_size < 51:
                        raise HTTPProblem(409, "too many pagination rounds for a 101-item sample")
                    offset = 0
                    sample.first_page_times[page_size] = stamp
                    round_id = 101 - page_size
                    server.mark(sample, "page_one_requested", stamp, round_id=round_id)
                elif offset_value.isdecimal() and int(offset_value) in sample.first_page_times:
                    offset = page_size = int(offset_value)
                    round_id = 101 - page_size
                    server.mark(sample, "final_page_started", stamp, round_id=round_id)
                else:
                    raise HTTPProblem(422, "offset does not continue any issued first page")
                data = {"items": sample.items[offset:offset + page_size], "limit": page_size, "offset": offset,
                        "total": len(sample.items)}
            elif self.command == "POST" and (match := WEAR_ROUTE.fullmatch(path)):
                if match[1] != sample.outfit_id:
                    raise HTTPProblem(409, "outfit does not belong to the active sample")
                if self.headers.get_content_type() != "application/json":
                    raise HTTPProblem(415, "wear request requires JSON")
                body = self.read_object()
                if set(body) - {"worn_date"} or body.get("worn_date") not in (None, sample.day):
                    raise HTTPProblem(422, "unexpected wear request")
                if not sample.times.get("ready_received_ns") or stamp < sample.times["ready_received_ns"]:
                    raise HTTPProblem(409, "wear must follow the ready callback")
                sample.wear_count += 1
                sample.worn_outfit_id = match[1]
                server.mark(sample, "wear_received", stamp)
                data = {"success": True, "worn_date": sample.day, "recorded": sample.wear_count == 1}
            elif self.command == "GET" and path == "/v1/recommendations/feedback-tags":
                data = {"tags": []}
            elif self.command == "GET" and path == "/v1/user/settings":
                data = {"track_item_costs": False}
            elif self.command == "GET" and path == f"/v1/recommendations/outfits/{sample.outfit_id}/wear-feedback":
                data = {"feedback": None}
            else:
                # This includes the optional share-asset lookup for a first-time outfit.
                raise HTTPProblem(404, "fixture has no such resource")
        if path == "/v1/wardrobe-items" and offset > 0:
            if sample.delay_ms:
                time.sleep(sample.delay_ms / 1000)
            with server.changed:
                server.mark(sample, "final_page_available", round_id=round_id)
            try:
                self.api_reply(data)
            except (BrokenPipeError, ConnectionResetError):
                with server.changed:
                    sample.cancelled_final_pages += 1
                    server.mark(sample, "final_page_cancelled", round_id=round_id)
                return
            with server.changed:
                server.mark(sample, "final_page_sent", round_id=round_id)
                wear = sample.times.get("wear_received_ns")
                if wear is not None and sample.first_page_times[page_size] > wear:
                    server.mark(sample, "post_wear_final_page_sent", round_id=round_id)
        else:
            self.api_reply(data)

    def handle_request(self):
        stamp = time.monotonic_ns()
        url = urlsplit(self.path)
        try:
            if self.command == "GET" and url.path == "/health":
                self.reply(200, {"ok": True})
            elif match := SAMPLE_ROUTE.fullmatch(url.path):
                self.reply(*self.sample_control(match[1], match[2], stamp))
            else:
                self.app_request(url.path, parse_qs(url.query), stamp)
        except HTTPProblem as error:
            self.reply(error.status, {"error": error.reason})

    do_GET = do_POST = handle_request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8000)
    parser.add_argument("--delay-ms", type=int, default=3000)
    parser.add_argument("--output", type=Path, required=True, help="finished samples (JSONL)")
    parser.add_argument("--events", type=Path, help="optional raw event log (JSONL)")
    args = parser.parse_args()
    if args.delay_ms <= 0 or (args.events and args.events.resolve() == args.output.resolve()):
        parser.error("use a positive delay and different sample/event output paths")
    with ExitStack() as stack:
        def open_log(path):
            path.parent.mkdir(parents=True, exist_ok=True)
            return stack.enter_context(path.open("w", encoding="utf-8"))

        output = open_log(args.output)
        events = open_log(args.events) if args.events else None
        server = stack.enter_context(Fixture(args.port, args.delay_ms, output, events))
        server.serve_forever()


if __name__ == "__main__":
    main()
