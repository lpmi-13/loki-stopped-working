#!/usr/bin/env python3
"""Spike helper (run on a spike playground only): push to and query Loki.

  push.py fill  <loki-url> [mib] [rate]  push high-entropy lines at <rate> MiB/s
                                      until <mib> MiB are accepted or pushes
                                      start failing
  push.py line  <loki-url> <text>     push one line to {job="spike"}
  push.py query <loki-url> <text>     count lines containing <text> (last 30d)
"""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def push(url, streams):
    body = json.dumps({"streams": streams}).encode()
    req = urllib.request.Request(
        url + "/loki/api/v1/push", data=body,
        headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.status


def now_ns():
    return str(time.time_ns())


def fill(url, mib, rate_mib=3.0):
    sent = 0
    failures = 0
    line_bytes = 1024
    started = time.time()
    while sent < mib * 1024 * 1024:
        ahead = sent / (rate_mib * 1024 * 1024) - (time.time() - started)
        if ahead > 0:
            time.sleep(ahead)
        values = []
        for _ in range(512):
            raw = os.urandom(line_bytes * 3 // 4)
            values.append([now_ns(), base64.b64encode(raw).decode()])
        streams = [{"stream": {"job": "spike", "stream": str(i % 4)},
                    "values": values[i::4]} for i in range(4)]
        try:
            push(url, streams)
            sent += 512 * line_bytes
            failures = 0
        except urllib.error.HTTPError as e:
            failures += 1
            print(f"push failed: {e.code} {e.read()[:300]!r}", flush=True)
            if e.code == 429:
                time.sleep(1)
        except Exception as e:  # noqa: BLE001 - spike tool
            failures += 1
            print(f"push failed: {e}", flush=True)
            time.sleep(1)
        if failures >= 20:
            print("giving up after 20 failures in a row", flush=True)
            break
        if sent % (32 * 1024 * 1024) < 512 * line_bytes:
            print(f"sent {sent // (1024 * 1024)} MiB", flush=True)
    print(f"done, sent {sent // (1024 * 1024)} MiB", flush=True)


def query(url, text):
    q = '{job=~".+"} |= "%s"' % text
    params = urllib.parse.urlencode({
        "query": q, "limit": 100,
        "start": str(time.time_ns() - 30 * 86400 * 10**9),
        "end": now_ns(),
    })
    with urllib.request.urlopen(url + "/loki/api/v1/query_range?" + params, timeout=30) as resp:
        data = json.load(resp)
    return sum(len(s["values"]) for s in data["data"]["result"])


def main():
    cmd, url = sys.argv[1], sys.argv[2].rstrip("/")
    if cmd == "fill":
        fill(url, int(sys.argv[3]) if len(sys.argv) > 3 else 1024,
             float(sys.argv[4]) if len(sys.argv) > 4 else 3.0)
    elif cmd == "line":
        print(push(url, [{"stream": {"job": "spike", "kind": "canary"},
                          "values": [[now_ns(), sys.argv[3]]]}]))
    elif cmd == "query":
        print(query(url, sys.argv[3]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
