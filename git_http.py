"""Loopback-lab Git smart-HTTP mirror (read-only; no push endpoint)."""
import argparse
import os
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


def gateway(repo, method, path, content_type="", body=b""):
    url = urlsplit(path)
    if (method, url.path, url.query) not in {
        ("GET", "/repo.git/info/refs", "service=git-upload-pack"),
        ("POST", "/repo.git/git-upload-pack", ""),
    }:
        return 404, [], b""
    env = {
        "PATH": os.environ["PATH"], "REQUEST_METHOD": method, "PATH_INFO": url.path,
        "QUERY_STRING": url.query, "CONTENT_TYPE": content_type, "CONTENT_LENGTH": str(len(body)),
        "GIT_PROJECT_ROOT": repo, "GIT_HTTP_EXPORT_ALL": "1",
    }
    out = subprocess.run(["git", "http-backend"], input=body, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=env, timeout=20, check=True).stdout
    head, payload = out.split(b"\r\n\r\n", 1)
    headers = [tuple(line.decode("ascii").split(": ", 1)) for line in head.split(b"\r\n")]
    status = next((int(v.split()[0]) for k, v in headers if k.lower() == "status"), 200)
    return status, headers, payload


class Handler(BaseHTTPRequestHandler):
    def handle_git(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 <= length <= 65536:
                return self.send_error(413)
            self.connection.settimeout(8)
            result = gateway(self.server.repo, self.command, self.path,
                             self.headers.get("Content-Type", ""), self.rfile.read(length))
        except (ValueError, OSError, subprocess.SubprocessError):
            return self.send_error(502)
        status, headers, body = result
        self.send_response(status)
        for key, value in headers:
            if key.lower() not in ("status", "content-length"):
                self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = handle_git
    do_POST = handle_git


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("repo")
    p.add_argument("bind")
    p.add_argument("port", type=int)
    args = p.parse_args()
    with ThreadingHTTPServer((args.bind, args.port), Handler) as server:
        server.repo = args.repo
        server.serve_forever()
