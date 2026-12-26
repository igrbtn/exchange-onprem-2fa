"""pip install pytest cryptography && pytest config/rdweb/gate"""
import base64
import io
import json
import sys
import urllib.error
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

sys.path.insert(0, str(Path(__file__).parents[1]))
import gate as g  # noqa: E402

KEY = rsa.generate_private_key(65537, 2048)


@pytest.fixture
def gate(tmp_path):
    f = tmp_path / "gate.key"
    f.write_bytes(KEY.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                    serialization.NoEncryption()))
    return g.Gate({"RDS_FQDN": "rds.corp.example", "KC_FQDN": "kc.corp.example", "KC_REALM": "corp",
                   "CLIENT_SECRET": "x", "KEY_FILE": str(f)})


def answer(monkeypatch, claims=None, code=None):
    def urlopen(req, **_):
        if code:
            raise urllib.error.HTTPError(req.full_url, code, "", {}, None)
        return io.BytesIO(json.dumps({"access_token": g.sign(claims, KEY)}).encode())
    monkeypatch.setattr(g.urllib.request, "urlopen", urlopen)


def test_user_name_comes_from_keycloak(gate, monkeypatch):
    answer(monkeypatch, {"preferred_username": "a@corp.example", "groups": ["rdgw-users"]})
    assert gate.check("mail@corp.example", "p", "1") == "a@corp.example"


def test_role_is_required(gate, monkeypatch):
    answer(monkeypatch, {"preferred_username": "a@corp.example", "groups": ["other"]})
    assert gate.check("a", "p", "1") is None


@pytest.mark.parametrize("code", [400, 401, 500])
def test_refusals_look_the_same(gate, monkeypatch, code):
    answer(monkeypatch, code=code)
    assert gate.check("a", "p", "1") is None


@pytest.mark.parametrize("code", [429, 503])
def test_keycloak_trouble_is_not_a_refusal(gate, monkeypatch, code):
    answer(monkeypatch, code=code)
    with pytest.raises(OSError):
        gate.check("a", "p", "1")


def test_cookie_is_signed_and_expires(gate):
    head, body, sig = gate.cookie("a").split(".")
    raw = base64.urlsafe_b64decode(sig + "==")
    KEY.public_key().verify(raw, f"{head}.{body}".encode(), padding.PKCS1v15(), hashes.SHA256())
    claims = g.token_claims(f"{head}.{body}.")
    assert claims["aud"] == "rdweb" and claims["exp"] - claims["iat"] == 36000


def test_limiter_counts_attempts_in_flight():
    lim = g.Limiter(limit=2)
    first, second = lim.acquire("ip"), lim.acquire("ip")
    assert first and second and lim.acquire("ip") is None and lim.acquire("other")
    lim.release("ip", first)
    assert lim.acquire("ip")


def test_inject_fails_loudly():
    assert g.inject(b"<html><head><title>").startswith(b"<html><head><script src=")
    with pytest.raises(ValueError):
        g.inject(b"<html>")
