"""Bounded smoke and load helpers; run inside the restricted client pod."""
import argparse
import concurrent.futures
import json
import socket
import time
from urllib import error, request


def http(base, path, job=None):
    data = None if job is None else json.dumps(job).encode()
    req = request.Request(base + path, data=data, headers={"Content-Type": "application/json"})
    try:
        with request.urlopen(req, timeout=4) as response:
            return response.status, response.read()
    except error.HTTPError as exc:
        return exc.code, exc.read()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("base")
    sub = parser.add_subparsers(dest="command", required=True)
    get = sub.add_parser("get")
    get.add_argument("path")
    get.add_argument("status", type=int)
    post = sub.add_parser("post")
    post.add_argument("id")
    post.add_argument("payload")
    post.add_argument("status", type=int)
    wait = sub.add_parser("wait")
    wait.add_argument("id")
    wait.add_argument("checksum")
    probe = sub.add_parser("tcp")
    probe.add_argument("host")
    probe.add_argument("port", type=int)
    probe.add_argument("intent", choices=("allow", "deny"))
    load = sub.add_parser("load")
    load.add_argument("count", type=int, choices=range(1, 1501), metavar="1..1500")
    load.add_argument("prefix")
    opts = parser.parse_args()
    if opts.command == "tcp":
        rows = socket.getaddrinfo(opts.host, opts.port, family=socket.AF_INET,
                                  type=socket.SOCK_STREAM)
        assert rows, "DNS failed before connectivity check"
        try:
            with socket.create_connection(rows[0][4], timeout=3):
                connected = True
        except TimeoutError:
            connected = False
        assert connected == (opts.intent == "allow"), (opts.host, connected)
        print(json.dumps({"host": opts.host, "resolved": rows[0][4][0], "connected": connected}))
    elif opts.command == "wait":
        deadline = time.monotonic() + 55
        while time.monotonic() < deadline:
            status, body = http(opts.base, "/jobs/" + opts.id)
            if status == 200 and json.loads(body)["state"] == "done":
                assert json.loads(body)["checksum"] == opts.checksum
                print(body.decode())
                break
            time.sleep(.5)
        else:
            raise TimeoutError(opts.id)
    elif opts.command == "load":
        def send(i):
            t = time.monotonic()
            try:
                status, _ = http(opts.base, "/jobs", {"id": f"{opts.prefix}-{i}", "payload": "load"})
            except (OSError, error.URLError):
                status = 0
            return status, time.monotonic() - t
        start = time.monotonic()
        with concurrent.futures.ThreadPoolExecutor(6) as pool:
            result = list(pool.map(send, range(opts.count)))
        elapsed = time.monotonic() - start
        ok = sum(status == 202 for status, _ in result)
        times = sorted(duration for _, duration in result)
        print(json.dumps({"requests": len(times), "ok": ok, "errors": len(times)-ok,
                          "seconds": elapsed, "accepted_per_second": ok/elapsed,
                          "p50_seconds": times[len(times)//2],
                          "p95_seconds": times[int((len(times)-1)*.95)]}))
        assert ok >= .98 * opts.count, "load acceptance below experimental objective"
    else:
        status, body = (http(opts.base, opts.path) if opts.command == "get" else
                        http(opts.base, "/jobs", {"id": opts.id, "payload": opts.payload}))
        assert status == opts.status, (opts.status, status, body)
        print(body.decode())


if __name__ == "__main__":
    main()
