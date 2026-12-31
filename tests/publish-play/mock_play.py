#!/usr/bin/env python3
"""A stand-in for Google's token endpoint and the Play Developer API v3, for tests/publish-play/run.sh.

Usage: mock_play.py <port> <scenario> <public key pem> <log file>
Scenarios: ok (completed release), draft (commit of a completed release fails as on a draft app, a draft release
passes), new (no app with that package yet). Every request is appended to the log as "<METHOD> <path> <detail>".
The token endpoint checks the JWT's RS256 signature with openssl against the public key, and its claims.
"""
import base64, json, subprocess, sys, tempfile, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

PORT, SCENARIO, PUBKEY, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
PKG = "org.example.fixture"
state = {"status": None}


def b64d(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n)

    def log(self, detail=""):
        with open(LOG, "a") as f:
            f.write(f"{self.command} {urlparse(self.path).path} {detail}\n")

    def authed(self):
        if self.headers.get("Authorization") != "Bearer mock-token":
            self.send(401, {"error": {"message": "bad token"}})
            return False
        return True

    def do_POST(self):
        path = urlparse(self.path).path
        raw = self.body()
        if path == "/token":
            form = parse_qs(raw.decode())
            h, c, s = form["assertion"][0].split(".")
            claims = json.loads(b64d(c))
            with tempfile.NamedTemporaryFile() as data, tempfile.NamedTemporaryFile() as sig:
                data.write(f"{h}.{c}".encode()); data.flush()
                sig.write(b64d(s)); sig.flush()
                ok = subprocess.run(["openssl", "dgst", "-sha256", "-verify", PUBKEY, "-signature", sig.name, data.name],
                                    capture_output=True).returncode == 0
            ok = ok and json.loads(b64d(h)) == {"alg": "RS256", "typ": "JWT"}
            ok = ok and claims["iss"] == "ci@example.iam.gserviceaccount.com"
            ok = ok and claims["scope"] == "https://www.googleapis.com/auth/androidpublisher"
            ok = ok and claims["exp"] - claims["iat"] <= 3600 and abs(claims["iat"] - time.time()) < 120
            self.log("valid-jwt" if ok else "bad-jwt")
            return self.send(200, {"access_token": "mock-token"}) if ok else self.send(400, {"error": "invalid_grant"})
        if not self.authed():
            return
        if path == f"/androidpublisher/v3/applications/{PKG}/edits":
            self.log()
            if SCENARIO == "new":
                return self.send(404, {"error": {"message": f"Package not found: {PKG}."}})
            return self.send(200, {"id": "edit1"})
        if path == f"/upload/androidpublisher/v3/applications/{PKG}/edits/edit1/bundles":
            self.log(f"{len(raw)}b")
            return self.send(200, {"versionCode": 1000000})
        if path == f"/androidpublisher/v3/applications/{PKG}/edits/edit1:commit":
            self.log(state["status"])
            if SCENARIO == "draft" and state["status"] != "draft":
                return self.send(400, {"error": {"message": "Only releases with status draft may be created on draft app."}})
            return self.send(200, {"id": "edit1"})
        self.log("unexpected")
        self.send(404, {"error": {"message": "unexpected path"}})

    def do_PUT(self):
        path = urlparse(self.path).path
        raw = self.body()
        if not self.authed():
            return
        if path in (f"/androidpublisher/v3/applications/{PKG}/edits/edit1/tracks/internal",
                    f"/androidpublisher/v3/applications/{PKG}/edits/edit1/tracks/production"):
            rel = json.loads(raw)["releases"][0]
            state["status"] = rel["status"]
            self.log(f"{rel['versionCodes'][0]} {rel['status']} {json.loads(raw)['track']}")
            return self.send(200, {})
        self.log("unexpected")
        self.send(404, {"error": {"message": "unexpected path"}})


HTTPServer(("127.0.0.1", PORT), H).serve_forever()
