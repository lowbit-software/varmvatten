"""myUplink API client - OAuth token handling plus hot water temperature lookup.

Authenticates with the OAuth client-credentials grant: the client_id and
client_secret in <config dir>/config.json are all it needs. No refresh token,
no browser login, nothing that expires on its own.

It used to depend on a refresh token from the browser login in
scripts/nibe_login.py. On 2026-12-03 myUplink stopped honouring that token
(invalid_grant) and the authorize endpoint started rejecting the login with
invalid_request, so the page showed "Ingen kontakt" until somebody noticed.
Client credentials still see the same system and points, and have no such
failure mode. scripts/nibe_login.py is still handy for --list.

The config dir defaults to ~/.config/myuplink and can be overridden with the
MYUPLINK_CONFIG_DIR environment variable (the Docker container mounts it at
/config).
"""
import json
import os
import socket
import time
import urllib.request
import urllib.parse
import urllib.error

API_BASE = "https://api.myuplink.com"
HOT_WATER_PARAMETER_ID = 50325  # "Hot water temp." - confirmed via --list

# Seconds to wait on any single myUplink request.
#
# Load-bearing, not a nicety. urlopen's default timeout is None, which means
# block forever, and on 2026-08-22 that is exactly what happened: the API's
# connection went quiet without a FIN or an RST - routine for a connection
# through a CDN edge - and the read never returned and never raised. The poll
# thread sat in that one call for 31 hours holding an ESTABLISHED socket, so
# the loop never came round again and the page served a day-old reading while
# reporting itself perfectly healthy.
#
# A blocked read cannot be caught, so it has to be prevented. 20s is generous
# for an API that normally answers in well under one, and a poll makes at most
# three requests, so a worst case still finishes inside the 60s poll interval.
REQUEST_TIMEOUT_SECONDS = 20

CONFIG_DIR = os.environ.get("MYUPLINK_CONFIG_DIR") or os.path.expanduser("~/.config/myuplink")
CONFIG_PATH = os.path.join(CONFIG_DIR, "config.json")

DEFAULT_HEADERS = {
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
    "Accept": "application/json",
}


def load_json(path):
    if not os.path.exists(path):
        return {}
    with open(path) as f:
        return json.load(f)


def save_json(path, data):
    with open(path, "w") as f:
        json.dump(data, f, indent=2)
    os.chmod(path, 0o600)


def http_request(url, data=None, headers=None, method=None):
    headers = {**DEFAULT_HEADERS, **(headers or {})}
    body = urllib.parse.urlencode(data).encode() if data else None
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT_SECONDS) as resp:
            return resp.status, json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        try:
            return e.code, json.loads(raw or "{}")
        except json.JSONDecodeError:
            return e.code, {"raw_response": raw}
    except (socket.timeout, TimeoutError) as e:
        # Deliberately raised rather than folded into a status code: a timeout
        # is not an answer from the API, and returning something like (0, {})
        # would let callers treat "no reply" as "replied with nothing".
        raise RuntimeError(
            f"myUplink did not answer within {REQUEST_TIMEOUT_SECONDS}s: {url}"
        ) from e


SCOPES = "READSYSTEM"

# Access tokens live an hour. Kept in memory only: getting a new one costs a
# single request and needs nothing from disk but config.json.
_token = {"access_token": None, "expires_at": 0.0}


def get_access_token(client_id, client_secret):
    if _token["access_token"] and time.time() < _token["expires_at"] - 60:
        return _token["access_token"]
    status, body = http_request(
        f"{API_BASE}/oauth/token",
        data={
            "grant_type": "client_credentials",
            "client_id": client_id,
            "client_secret": client_secret,
            "scope": SCOPES,
        },
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    if status != 200 or "access_token" not in body:
        raise RuntimeError(
            f"myUplink token request failed ({status}): {body}. Check "
            f"client_id/client_secret in {CONFIG_PATH} against dev.myuplink.com."
        )
    _token["access_token"] = body["access_token"]
    _token["expires_at"] = time.time() + body.get("expires_in", 3600)
    return _token["access_token"]


def api_get(path, token):
    status, body = http_request(
        f"{API_BASE}{path}",
        headers={"Authorization": f"Bearer {token}"},
        method="GET",
    )
    if status != 200:
        raise RuntimeError(f"API GET {path} failed ({status}): {body}")
    return body


def find_device_id(token):
    systems = api_get("/v2/systems/me", token)
    for system in systems.get("systems", []):
        for device in system.get("devices", []):
            return device["id"]
    raise RuntimeError("No devices found on this myUplink account.")


def get_hot_water_temp():
    config = load_json(CONFIG_PATH)
    client_id = config.get("client_id")
    client_secret = config.get("client_secret")
    if not client_id or not client_secret:
        raise RuntimeError(f"Missing client_id/client_secret in {CONFIG_PATH}")

    token = get_access_token(client_id, client_secret)
    device_id = find_device_id(token)
    for p in api_get(f"/v2/devices/{device_id}/points", token):
        if str(p.get("parameterId")) == str(HOT_WATER_PARAMETER_ID):
            return float(p["value"])
    raise RuntimeError(f"parameter {HOT_WATER_PARAMETER_ID} not found")
