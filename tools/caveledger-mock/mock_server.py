"""A stand-in for CaveLedger, for testing the game's sign-in and private downloads on one computer.

    python make_test_caves.py caves
    python mock_server.py caves [--port 8777]
    CaveExplorer.exe -- --caveledger=http://127.0.0.1:8777

It follows docs/caveledger-api.md and keeps everything in memory. Python's own library only.
It listens on 127.0.0.1 alone and has NO passwords: pick a test account on the approval page. Never put it online.
Accounts: ann (all test caves), ben (one), new (none), off (turned off by the tests); test-... as on the real test site.
/mock/... are switches for the automatic test: they are not part of the interface.
"""
import argparse
import base64
import hashlib
import html
import json
import re
import secrets
import time
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qsl, quote, urlencode, urlsplit

CODE_SECONDS, TOKEN_SECONDS = 60, 43200
REDIRECT = re.compile(r"http://127\.0\.0\.1:([1-9][0-9]{0,4})/callback")

accounts = {u: {"name": n, "disabled": False} for u, n in
            [("ann", "Ann (test)"), ("ben", "Ben (test)"), ("new", "New Caver (test)"), ("off", "Off (test)"),
             ("test-both", "Test Both"), ("test-none", "Test None"), ("test-expiring", "Test Expiring"), ("test-disable", "Test Disable")]}
packages, grants, codes, tokens, log = {}, {}, {}, {}, []
switch = {"drop_after": 0, "drops": 0, "fail": 0, "slow": 0.0, "corrupt": False, "extra": [], "linger": 0.0}
busy = {}          # one download at a time per account: user -> busy until


def digest(s: str) -> str:
    return hashlib.sha256(s.encode()).hexdigest()


def inspect(path: Path) -> dict:
    """What CaveLedger should read from a file at upload."""
    with open(path, "rb") as f:
        head = f.read(10)
        if head[:4] == b"CAVE":
            n = int.from_bytes(head[6:10], "little")
            if head[4] != 1 or n > 16_000_000:
                raise ValueError("bad header")
            meta, fmt = json.loads(f.read(n)), "locked-v1"
        else:
            with zipfile.ZipFile(path) as z:
                with z.open("cave.json") as c:
                    meta = json.loads(c.read(1_000_000))
            fmt = "tiles-v1" if meta.get("format") == "tiles-v1" else "model"
    if not re.fullmatch(r"[a-z0-9_-]{1,64}", str(meta.get("id", ""))):
        raise ValueError("bad id")
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while b := f.read(1 << 20):
            h.update(b)
    return {"file": path, "embedded_id": meta["id"], "title": meta.get("name", ""), "credit": meta.get("credit", ""),
            "license": meta.get("license", ""), "pack_format": fmt, "size_bytes": path.stat().st_size, "sha256": h.hexdigest()}


def publish(pid: str, cave: str, path: Path, **more) -> None:
    old = packages.get(pid)
    packages[pid] = {"package_id": pid, "cave_id": cave, **inspect(path), "revision": old["revision"] + 1 if old else 1, **more}


def allowed(user: str, pid: str) -> bool:
    return pid in packages and grants.get((user, pid), 0) > time.time()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def send(self, code, body=b"", kind="application/json", **headers):
        body = json.dumps(body).encode() if isinstance(body, (dict, list)) else body
        self.send_response(code)
        for k, v in {"Content-Type": kind, "Content-Length": str(len(body)), "Cache-Control": "no-store", **headers}.items():
            self.send_header(k.replace("_", "-"), v)
        self.end_headers()
        self.wfile.write(body)

    def error(self, status, code, message, **headers):
        self.send(status, {"error": {"code": code, "message": message, "request_id": "r-" + secrets.token_hex(3)}}, **headers)

    def page(self, status, text):
        self.send(status, ("<!doctype html><meta charset=utf-8><title>Mock CaveLedger</title><body style='font:18px sans-serif;"
                           "max-width:34em;margin:4em auto'>" + text).encode(), "text/html; charset=utf-8",
                  Content_Security_Policy="frame-ancestors 'none'", Referrer_Policy="no-referrer")

    def user(self):
        """The account behind the token, or None after answering with the error."""
        a = self.headers.get("Authorization", "")
        t = tokens.get(digest(a[7:])) if a.startswith("Bearer ") else None
        if t and accounts[t["user"]]["disabled"]:
            self.error(403, "account_disabled", "This account is disabled.")
        elif not t or t["until"] < time.time():
            self.error(401, "token_invalid", "Sign in again.", WWW_Authenticate="Bearer")
        else:
            return t["user"]
        return None

    def form(self):
        return dict(parse_qsl(self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()))

    def do_GET(self):
        url = urlsplit(self.path)
        q = dict(parse_qsl(url.query))
        log.append({"path": url.path, "auth": "Authorization" in self.headers, "range": self.headers.get("Range", "")})
        if url.path == "/app/authorize":
            return self.authorize(q, None)
        if url.path == "/mock/log":
            return self.send(200, log)
        if switch["fail"] and url.path.startswith("/api/"):
            return self.error(switch["fail"], "unavailable", "Test failure.")
        if url.path == "/api/v1/packages":
            if user := self.user():
                keys = ("package_id", "cave_id", "embedded_id", "title", "variant", "credit", "license", "revision",
                        "size_bytes", "sha256", "pack_format", "description")
                self.send(200, {"api_version": 1, "packages": [{k: p[k] for k in keys if k in p} for i, p in packages.items()
                                                             if allowed(user, i)] + switch["extra"]})
            return
        m = re.fullmatch(r"/api/v1/packages/([a-z0-9_-]{1,40})/download", url.path)
        if m:
            if user := self.user():
                self.download(user, m[1], q)
            return
        self.error(404, "not_available", "Not found.")

    def do_POST(self):
        path = urlsplit(self.path).path
        f = self.form()
        log.append({"path": path, "auth": "Authorization" in self.headers, "range": ""})
        if path == "/app/authorize":
            return self.authorize(f, f)
        if path == "/api/v1/token":
            return self.token(f)
        if path == "/api/v1/logout":
            a = self.headers.get("Authorization", "")
            tokens.pop(digest(a[7:]), None)
            self.send_response(204)
            self.end_headers()
            return
        if path == "/mock/set":
            return self.mock(f)
        self.error(404, "not_available", "Not found.")

    def authorize(self, q, answer):
        if q.get("client_id") != "cave-explorer" or not REDIRECT.fullmatch(q.get("redirect_uri", "")):
            return self.page(400, "<h1>This sign-in link is not valid</h1>")
        back = lambda **kw: self.send(302, Location=q["redirect_uri"] + "?" + urlencode({**kw, "state": q.get("state", "")}, quote_via=quote))
        if (q.get("response_type") != "code" or q.get("code_challenge_method") != "S256" or not q.get("state")
                or not re.fullmatch(r"[A-Za-z0-9_-]{43}", q.get("code_challenge", "")) or q.get("scope") != "packages:read"):
            return back(error="invalid_request")
        if answer is None:
            hidden = "".join(f"<input type=hidden name='{html.escape(k)}' value='{html.escape(v)}'>" for k, v in q.items())
            who = "".join(f"<option value={u}>{html.escape(a['name'])}</option>" for u, a in accounts.items())
            return self.page(200, "<h1>Mock CaveLedger</h1><p>Cave Explorer wants to list and download 3D cave packages you can open."
                             f"<form method=post action=/app/authorize>{hidden}<p>Account: <select name=user>{who}</select>"
                             "<p><button name=choice value=approve>Approve</button> <button name=choice value=deny>Deny</button></form>")
        if answer.get("choice") != "approve" or answer.get("user") not in accounts:
            return back(error="access_denied")
        code = secrets.token_urlsafe(32)
        codes[digest(code)] = {"user": answer["user"], "redirect": q["redirect_uri"], "challenge": q["code_challenge"],
                               "until": time.time() + CODE_SECONDS}
        back(code=code)

    def token(self, f):
        c = codes.pop(digest(f.get("code", "")), None)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(f.get("code_verifier", "").encode()).digest()).rstrip(b"=").decode()
        if (not c or c["until"] < time.time() or f.get("grant_type") != "authorization_code" or f.get("client_id") != "cave-explorer"
                or f.get("redirect_uri") != c["redirect"] or challenge != c["challenge"]):
            return self.send(400, {"error": "invalid_grant"})
        t = secrets.token_urlsafe(32)
        tokens[digest(t)] = {"user": c["user"], "until": time.time() + TOKEN_SECONDS}
        self.send(200, {"access_token": t, "token_type": "Bearer", "expires_in": TOKEN_SECONDS, "scope": "packages:read",
                        "display_name": accounts[c["user"]]["name"]})

    def download(self, user, pid, q):
        if not allowed(user, pid):
            return self.error(404, "not_available", "This package is not available to your account.")
        p = packages[pid]
        if q.get("revision") != str(p["revision"]):
            return self.error(409, "revision_changed", "The file was replaced.")
        if busy.get(user, 0) > time.time():
            return self.error(429, "rate_limited", "One download at a time.", Retry_After="1")
        busy[user] = 9e18
        try:
            self.stream(p)
        finally:
            busy[user] = time.time() + switch["linger"]       # a real server notices a dropped connection late

    def stream(self, p):
        size, start, etag = p["size_bytes"], 0, f'"{p["sha256"]}"'
        m = re.fullmatch(r"bytes=(\d+)-", self.headers.get("Range", ""))
        if m and self.headers.get("If-Range", etag) == etag:
            start = int(m[1])
            if start >= size:
                return self.error(416, "range_invalid", "Outside the file.", Content_Range=f"bytes */{size}")
        self.send_response(206 if start else 200)
        for k, v in {"Content-Type": "application/octet-stream", "Content-Length": str(size - start), "Accept-Ranges": "bytes",
                     "ETag": etag, "Cache-Control": "private, no-store, no-transform"}.items():
            self.send_header(k, v)
        if start:
            self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
        self.end_headers()
        sent = 0
        with open(p["file"], "rb") as f:
            f.seek(start)
            while b := f.read(16384):
                if switch["corrupt"]:
                    b = bytes(len(b))
                self.wfile.write(b)
                sent += len(b)
                time.sleep(switch["slow"])
                if switch["drops"] > 0 and sent >= switch["drop_after"]:
                    switch["drops"] -= 1
                    self.close_connection = True
                    self.connection.close()
                    return

    def mock(self, f):
        """Switches for the automatic test."""
        for k, v in f.items():
            if k == "revoke":
                grants.pop(tuple(v.split(":")), None)
            elif k == "grant":
                grants[tuple(v.split(":"))] = time.time() + 1e9
            elif k == "grant_seconds":
                u, p, s = v.split(":")
                grants[(u, p)] = time.time() + float(s)
            elif k == "disable":
                accounts[v]["disabled"] = True
            elif k == "expire_tokens":
                for t in tokens.values():
                    t["until"] = 0
            elif k == "replace":
                pid, name = v.split(":")
                publish(pid, packages[pid]["cave_id"], ROOT / name, title=packages[pid]["title"])
            elif k == "extra":
                switch["extra"] = json.loads(v)
            elif k == "corrupt":
                switch[k] = v == "1"
            elif k in switch:
                switch[k] = type(switch[k])(v)
        self.send(200, {"tokens": len([t for t in tokens.values() if t["until"] > time.time() and not accounts[t["user"]]["disabled"]])})


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="A stand-in for CaveLedger, for tests on this computer.")
    ap.add_argument("caves", type=Path, help="the folder made by make_test_caves.py")
    ap.add_argument("--port", type=int, default=8777)
    a = ap.parse_args()
    ROOT = a.caves
    publish("p-small", "c-tunnel", ROOT / "test-tunnel-small.cave", variant="Small", description="A made-up tunnel for testing.")
    publish("p-other", "c-other", ROOT / "test-tunnel-other.cave")
    publish("p-locked", "c-locked", ROOT / "test-tunnel-locked.cave")
    for name in ("mescla.cave", "big.cave"):          # real packages, when they are in the folder
        if (ROOT / name).exists():
            publish("p-" + name[:-5], "c-" + name[:-5], ROOT / name)
    for pid in packages:
        grants[("ann", pid)] = time.time() + 1e9
    grants[("ben", "p-other")] = grants[("off", "p-other")] = time.time() + 1e9
    for u, p in [("test-both", "p-mescla"), ("test-both", "p-big"), ("test-expiring", "p-mescla"), ("test-disable", "p-mescla")]:
        grants[(u, p)] = time.time() + 1e9          # the accounts of the real test site, for ledger_session.gd
    print(f"Mock CaveLedger on http://127.0.0.1:{a.port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", a.port), Handler).serve_forever()
