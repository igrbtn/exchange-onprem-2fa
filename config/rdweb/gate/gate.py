"""One sign-in page for RD Web Access: password + TOTP once (docs/15-rd-web-access.md).

Keycloak checks all three values in one direct-grant call. On success the browser gets a signed
cookie, which HAProxy verifies on every request, and the page signs in to the Microsoft web client
with the same account. The password is not stored or logged here.
"""
import base64
import json
import logging
import os
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

COOKIE = "__Host-rdweb"
STATIC = Path(__file__).parent / "static"
PAGES = {
    "/gate/": ("login.html", "text/html; charset=utf-8"),
    "/gate/login.js": ("login.js", "text/javascript"),
    "/gate/sso.js": ("sso.js", "text/javascript"),
}
CSP = (
    "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; "
    "frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
)
SSO_TAG = b'<script src="/gate/sso.js"></script>'
# login.js also removes a password that sso.js has not picked up
ERROR_PAGE = (b'<!doctype html><title>Remote desktop</title><p>RD Web Access does not answer. '
              b'<a href="/gate/">Try again</a></p><script src="/gate/login.js"></script>')
SIGNED_OUT = b'<!doctype html><title>Remote desktop</title><p>Signed out. <a href="/gate/">Sign in</a></p>'
log = logging.getLogger("gate")


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def sign(claims, key):
    body = b64(b'{"alg":"RS256","typ":"JWT"}') + "." + b64(json.dumps(claims).encode())
    return body + "." + b64(key.sign(body.encode(), padding.PKCS1v15(), hashes.SHA256()))


def token_claims(jwt):
    """Claims of a token that came straight from Keycloak over verified TLS."""
    part = jwt.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


def inject(html):
    """Load sso.js before the scripts of the Microsoft client."""
    if b"<head>" not in html:
        raise ValueError("unexpected web client page")
    return html.replace(b"<head>", b"<head>" + SSO_TAG, 1)


class Limiter:
    """At most `limit` failed sign-ins per address in `window` seconds."""

    def __init__(self, limit=10, window=300):
        self.limit, self.window = limit, window
        self.hits, self.lock = {}, threading.Lock()

    def _recent(self, ip, now):
        return [t for t in self.hits.get(ip, ()) if now - t < self.window]

    def acquire(self, ip):
        """Count the attempt before the check, so that parallel requests do not slip through."""
        now = time.time()
        with self.lock:
            if len(self.hits) > 10000:
                self.hits = {k: v for k in self.hits if (v := self._recent(k, now))}
            recent = self._recent(ip, now)
            if len(recent) >= self.limit:
                return None
            self.hits[ip] = recent + [now]
            return now

    def release(self, ip, attempt):
        """The attempt was not a failure."""
        with self.lock:
            if attempt in self.hits.get(ip, ()):
                self.hits[ip].remove(attempt)


class Gate:
    def __init__(self, env):
        self.fqdn = env["RDS_FQDN"]
        self.kc = f"https://{env['KC_FQDN']}/realms/{env['KC_REALM']}"
        self.client, self.secret = env.get("CLIENT_ID", "rdweb-gate"), env["CLIENT_SECRET"]
        self.role = env.get("ROLE", "rdgw-users")
        self.ttl = int(env.get("COOKIE_HOURS", "10")) * 3600
        self.tls = ssl.create_default_context(cafile=env.get("CA_FILE"))
        self.key = serialization.load_pem_private_key(Path(env["KEY_FILE"]).read_bytes(), None)
        self.limiter = Limiter()

    def check(self, user, password, otp):
        """Return the Keycloak user name, or None. Raises OSError if Keycloak is down."""
        form = {
            "grant_type": "password", "scope": "openid", "client_id": self.client,
            "client_secret": self.secret, "username": user, "password": password, "totp": otp,
        }
        req = urllib.request.Request(
            self.kc + "/protocol/openid-connect/token", urllib.parse.urlencode(form).encode())
        try:
            with urllib.request.urlopen(req, timeout=10, context=self.tls) as r:
                claims = token_claims(json.load(r)["access_token"])
        except urllib.error.HTTPError as e:
            if e.code not in (400, 401, 500):
                raise
            # Keycloak answers 500, not 401, to a correct password of a user without an enrolled
            # OTP. The same reply for both, otherwise the page confirms guessed passwords.
            if e.code == 500:
                log.warning("Keycloak 500 for user=%r: no authenticator enrolled?", user)
            return None
        return claims["preferred_username"] if self.role in claims.get("groups", ()) else None

    def cookie(self, user):
        now = int(time.time())
        return sign({"sub": user, "aud": "rdweb", "iat": now, "exp": now + self.ttl}, self.key)

    def client_page(self):
        url = f"https://{self.fqdn}/RDWeb/webclient/index.html"
        with urllib.request.urlopen(url, timeout=10, context=self.tls) as r:
            return inject(r.read())


class Handler(BaseHTTPRequestHandler):
    gate = None
    timeout = 15
    server_version, sys_version = "gate", ""

    def log_message(self, *args):
        pass  # HAProxy keeps the access log

    def reply(self, code, body, ctype="application/json", headers=()):
        self.send_response(code)
        for k, v in (("Content-Type", ctype), ("Content-Length", str(len(body))),
                     ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff"),
                     ("Referrer-Policy", "no-referrer"), *headers):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def fail(self, code, text):
        self.reply(code, json.dumps({"error": text}).encode())

    def do_GET(self):
        path = self.path.split("?")[0]
        if path in PAGES:
            name, ctype = PAGES[path]
            headers = [("Content-Security-Policy", CSP)] if name == "login.html" else []
            return self.reply(200, (STATIC / name).read_bytes(), ctype, headers)
        if path == "/gate/logout":
            return self.reply(200, SIGNED_OUT, "text/html; charset=utf-8", [
                ("Set-Cookie", f"{COOKIE}=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0")])
        # HAProxy sends the client page here only with a valid cookie
        if path.lower() in ("/rdweb/webclient/", "/rdweb/webclient/index.html"):
            try:
                page = self.gate.client_page()
            except (OSError, ValueError) as e:
                log.error("web client page: %s", e)
                return self.reply(502, ERROR_PAGE, "text/html; charset=utf-8")
            return self.reply(200, page, "text/html; charset=utf-8",
                              [("X-Frame-Options", "SAMEORIGIN")])
        self.fail(404, "Not found.")

    def do_POST(self):
        ip = self.headers.get("X-Forwarded-For", self.client_address[0])
        size = self.headers.get("Content-Length", "")
        if self.path != "/gate/login":
            return self.fail(404, "Not found.")
        if (self.headers.get("Origin") != f"https://{self.gate.fqdn}"
                or self.headers.get("Content-Type") != "application/json"
                or not size.isdigit() or int(size) > 4096):
            return self.fail(400, "Bad request.")
        try:
            data = json.loads(self.rfile.read(int(size)))
            user, password, otp = (data[k] for k in ("username", "password", "otp"))
            if not all(isinstance(v, str) and v for v in (user, password, otp)):
                raise ValueError
        except (ValueError, KeyError, TypeError):
            return self.fail(400, "Fill in all three fields.")
        attempt = self.gate.limiter.acquire(ip)
        if attempt is None:
            return self.fail(429, "Too many attempts. Try again in 5 minutes.")
        try:
            name = self.gate.check(user, password, otp)
        except OSError as e:
            self.gate.limiter.release(ip, attempt)
            log.error("Keycloak: %s", e)
            return self.fail(503, "Sign-in is not available now. Try again later.")
        if not name:
            log.warning("refused user=%r ip=%s", user, ip)
            return self.fail(403, "Wrong name, password or code, or no access.")
        self.gate.limiter.release(ip, attempt)
        log.info("signed in user=%r ip=%s", name, ip)
        cookie = f"{COOKIE}={self.gate.cookie(name)}; Path=/; Secure; HttpOnly; SameSite=Lax"
        self.reply(200, json.dumps({"username": name}).encode(), headers=[("Set-Cookie", cookie)])


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    Handler.gate = Gate(os.environ)
    ThreadingHTTPServer(("", 8080), Handler).serve_forever()
