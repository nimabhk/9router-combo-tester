#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
9Router Combo Tester - interactive terminal client for a local 9Router instance.

Navigate combos with arrow keys, press Enter to run a real streaming request,
and read back round-trip time, server reply and the exact upstream model that
answered. Everything is ASCII so the terminal layout stays aligned.

CLI:
  9router-combo-tester.command                 interactive TUI
  9router-combo-tester.command --list          print combos and exit
  9router-combo-tester.command --self-test X   run one non-interactive test
  9router-combo-tester.command --self-test X --retry   retry on failure (10s/30s/180s)
  9router-combo-tester.command --test-members COMBO    test every member of a combo once
  9router-combo-tester.command --mode quick|long|heavy  pick the test profile
  9router-combo-tester.command --providers             list provider prefixes and exit
  9router-combo-tester.command --provider PREFIX       provider info + server model catalog
  9router-combo-tester.command --provider P [--model M | --all]  test one / all models of P
  9router-combo-tester.command --provider P --add-model M [--yes]  add M to P's 9Router list

  Interactive keys:
    up/down  pick a combo      enter  test the combo (fallback allowed)
    m        pick ONE member of the combo and test it directly (no combo fallback)
    a        test ALL members of the combo one by one and show one table
    p        providers section: all provider prefixes, their model lists, probes, batch
    l        cycle test mode   quick -> long -> heavy
    r        reload            ctrl-c quit

  Test modes (l in the TUI, --mode on the CLI):
    quick  short PONG prompt,  64 tokens, 90 s timeout, 1 run
    long   long answer prompt, 1500 tokens, 300 s timeout, 1 run
    heavy  3 long runs back to back, 4096 tokens each, 600 s timeout

  Provider section (p):
    - lists every provider prefix known to 9Router (/v1/models grouped by owned_by
      plus SQLite providerConnections / providerNodes)
    - enter: models of that provider (from /v1/models + ids known from locks/defaultModel)
    - inside a provider: enter = test one model, a = test all models (batch),
      c = fetch the server model catalog (live vendor list via 9Router management API
          + 9Router /api/models, direct {baseUrl}/models as fallback); models the
          server lists but 9Router does not are appended as yellow 'new' rows,
      + = add the selected 'new' model to 9Router's list for this provider (asks y/N;
          enables a disabled model or registers it as a custom model, verifies it in
          /v1/models and logs the change),
      b = add all 'new' candidates at once (one y/N for the whole list),
      d = direct upstream probe for the selected model (bypasses 9Router),
      e = export markdown report
    - every test, probe, catalog fetch and add is appended to
      logs/tests-YYYYMMDD.jsonl with an exact local timestamp (ms + offset),
      and every provider report is written to logs/provider-<prefix>-<timestamp>.md

  Project layout (all paths are relative to this file's folder, so the folder can
  be renamed or moved anywhere):
    <project>/9router-combo-tester.command   this script
    <project>/api-key.txt                   9Router API key (first line)
    <project>/logs/                         test log (jsonl) and provider reports (md)
  Env overrides: NINEROUTER_KEY_FILE, NINEROUTER_DB, NINEROUTER_HOST,
  NINEROUTER_TEST_TIMEOUT, NINEROUTER_COOLDOWNS.
  """

from __future__ import annotations

import argparse
import errno
import json
import os
import re
import datetime
import hashlib
import select
import shutil
import socket
import sqlite3
import subprocess
import sys
import termios
import threading
import time
import tty
import math
import signal
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

# ----------------------------------------------------------------------------
# configuration
#
# Every path below is resolved RELATIVE to this script's own folder, so the
# whole project folder can be renamed or moved anywhere and keep working.
#   NINEROUTER_KEY_FILE  override the key file (absolute, or relative to this folder)
#   NINEROUTER_DB        override the 9Router sqlite path
#   NINEROUTER_HOST      override the 9Router endpoint
# ----------------------------------------------------------------------------
def _script_dir():
    here = globals().get("__file__") or (sys.argv[0] if sys.argv else ".")
    return os.path.dirname(os.path.realpath(os.path.abspath(here)))


BASE_DIR = _script_dir()
PARENT_DIR = os.path.dirname(BASE_DIR)

HOST = (os.environ.get("NINEROUTER_HOST") or "http://127.0.0.1:20128").strip().rstrip("/") or "http://127.0.0.1:20128"
DB_PATH = os.path.expanduser(
    (os.environ.get("NINEROUTER_DB") or "").strip() or "~/.9router/db/data.sqlite"
)
HERMES_ENV = os.path.expanduser("~/.hermes/.env")

# key file names searched next to the script (project root), then one level up
KEY_NAMES = ("api-key.txt", "9router default key.txt", "key.txt", "api_key.txt")
_raw_env_key_file = (os.environ.get("NINEROUTER_KEY_FILE") or "").strip()
ENV_KEY_FILE = os.path.expanduser(_raw_env_key_file) if _raw_env_key_file else None


def _key_candidates():
    out = []
    if ENV_KEY_FILE:
        out.append(
            ENV_KEY_FILE
            if os.path.isabs(ENV_KEY_FILE)
            else os.path.join(BASE_DIR, ENV_KEY_FILE)
        )
    for base in (BASE_DIR, PARENT_DIR):
        for name in KEY_NAMES:
            out.append(os.path.join(base, name))
    return out


KEY_CANDIDATES = _key_candidates()
KEY_FILE = KEY_CANDIDATES[0]  # primary: <this folder>/api-key.txt
ENV_TIMEOUT = os.environ.get("NINEROUTER_TEST_TIMEOUT")

# test profiles: 'l' cycles them in the TUI, --mode picks one on the CLI.
# timeout is overridden by NINEROUTER_TEST_TIMEOUT when that env var is set.
PROFILES = {
    "quick": {
        "prompt": "reply with exactly PONG9",
        "max_tokens": 64,
        "timeout": 90,
        "repeats": 1,
        "summary": "short reply, 64 tokens, 90 s timeout, 1 run",
    },
    "long": {
        "prompt": (
            "Write a clear, detailed explanation of how HTTP streaming responses work, "
            "from chunked transfer encoding to server-sent events. Use at least 500 "
            "words of plain text without markdown, lists or headings."
        ),
        "max_tokens": 1500,
        "timeout": 300,
        "repeats": 1,
        "summary": "long answer, 1500 tokens, 300 s timeout, 1 run",
    },
    "heavy": {
        "prompt": (
            "Write a thorough technical report of at least 1200 words in plain text on "
            "how modern LLM gateways handle retries, fallbacks, timeouts and streaming "
            "errors. Cover failure modes, detection, backoff strategies and trade-offs."
        ),
        "max_tokens": 4096,
        "timeout": 600,
        "repeats": 3,
        "summary": "3 long runs back to back, 4096 tokens each, 600 s timeout",
    },
}
MODE_ORDER = ("quick", "long", "heavy")
ACTIVE_MODE = "quick"
PROBE = "PONG9"


def current_profile(mode=None):
    name = mode or ACTIVE_MODE
    prof = dict(PROFILES.get(name) or PROFILES["quick"])
    prof["name"] = name if name in PROFILES else "quick"
    if ENV_TIMEOUT:
        try:
            val = float(ENV_TIMEOUT)
            if math.isfinite(val) and val > 0:
                prof["timeout"] = val
        except ValueError:
            pass
    return prof


REQUEST_TIMEOUT = current_profile()["timeout"]
PROMPT = current_profile()["prompt"]

# retry policy: fail -> wait COOLDOWNS[0], fail again -> COOLDOWNS[1], fail again -> COOLDOWNS[2]
# override with NINEROUTER_COOLDOWNS="10,30,180" (used by --self-test in automated checks)
def _cooldowns():
    raw = os.environ.get("NINEROUTER_COOLDOWNS", "10,30,180")
    try:
        vals = tuple(max(0, int(float(part))) for part in raw.split(",") if part.strip())
        return vals or (10, 30, 180)
    except Exception:
        return (10, 30, 180)


COOLDOWNS = _cooldowns()
MAX_ATTEMPTS = 1 + len(COOLDOWNS)

# ----------------------------------------------------------------------------
# ansi helpers
# ----------------------------------------------------------------------------
ESC = "\033["
RESET = ESC + "0m"
BOLD = ESC + "1m"
DIM = ESC + "2m"
ITALIC = ESC + "3m"
REVERSE = ESC + "7m"
FG = {
    "cyan": ESC + "36m",
    "blue": ESC + "34m",
    "green": ESC + "32m",
    "red": ESC + "31m",
    "yellow": ESC + "33m",
    "magenta": ESC + "35m",
    "white": ESC + "97m",
    "grey": ESC + "90m",
}
HL = ESC + "48;5;24m"


def c(text, colour):
    return FG.get(colour, "") + str(text) + RESET


def bold(text):
    return BOLD + str(text) + RESET


def dim(text):
    return DIM + str(text) + RESET


_ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
_MAX_BODY_BYTES = 16 * 1024 * 1024
_MAX_ERROR_BYTES = 64 * 1024


def _char_width(ch):
    if unicodedata.combining(ch):
        return 0
    cat = unicodedata.category(ch)
    if cat in ("Cc", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def visible_len(text):
    clean = _ANSI_RE.sub("", str(text))
    return sum(_char_width(ch) for ch in clean)


def _truncate_ansi(text, max_vis):
    """Truncate text to at most max_vis display cols without splitting ANSI escapes."""
    text = str(text)
    if max_vis <= 0:
        return ""
    out = []
    vis = 0
    i = 0
    n = len(text)
    while i < n:
        if text[i] == "\x1b":
            m = _ANSI_RE.match(text, i)
            if m:
                out.append(m.group(0))
                i = m.end()
                continue
            # skip a lone/unrecognized ESC byte without dropping trailing text
            i += 1
            continue
        cw = _char_width(text[i])
        if vis + cw > max_vis:
            break
        out.append(text[i])
        vis += cw
        i += 1
    return "".join(out)


def fit(text, width):
    """Truncate/pad a (possibly coloured) string to an exact visible width."""
    text = str(text)
    if width <= 0:
        return ""
    vlen = visible_len(text)
    if vlen > width:
        if width == 1:
            return "~"
        return _truncate_ansi(text, width - 1) + RESET + "~"
    return text + " " * (width - vlen)


def hint_bar(sc, pairs, indent=2):
    """Bottom key-hint bar: bold keys, grey labels, faint separators, wrapped to width.

    pairs = [("key", "label"), ...]. Keeps one short line when it fits and wraps
    the rest onto a second/third line instead of squeezing everything together.
    """
    width = max(1, sc.width - indent)
    sep = c(" . ", "grey")
    lines, cur = [], ""
    for key, label in pairs:
        tok = bold(c(key, "yellow")) + " " + c(label, "grey")
        if visible_len(tok) > width:
            tok = _truncate_ansi(tok, max(0, width - 1)) + RESET + ("~" if width > 0 else "")
        nxt = tok if not cur else cur + sep + tok
        if visible_len(nxt) > width and cur:
            lines.append(cur)
            cur = tok
        else:
            cur = nxt
    if cur:
        lines.append(cur)
    for line in lines:
        sc.line(" " * indent + line)


def human_ms(seconds):
    if seconds is None:
        return "-"
    if seconds < 1:
        return "%d ms" % round(seconds * 1000)
    return "%.2f s" % seconds


def wrap(text, width):
    text = str(text or "")
    if width <= 0:
        return [text] if text else [""]
    lines = []
    for para in text.splitlines() or [""]:
        words = para.split()
        if not words:
            lines.append("")
            continue
        line = ""
        for w in words:
            while visible_len(w) > width:
                head = _truncate_ansi(w, width)
                if not head:
                    head = w[0]
                if line:
                    lines.append(line)
                    line = ""
                lines.append(head)
                w = w[len(head):]
            if not w:
                continue
            if not line:
                line = w
            elif visible_len(line) + 1 + visible_len(w) <= width:
                line += " " + w
            else:
                lines.append(line)
                line = w
        if line:
            lines.append(line)
    return lines or [""]


# ----------------------------------------------------------------------------
# data access
# ----------------------------------------------------------------------------
def pretty_path(path):
    """Readable, portable form of a path for the UI (project folder, ~, ..)."""
    if not path:
        return "(none)"
    full = os.path.realpath(os.path.abspath(path))
    home = os.path.realpath(os.path.expanduser("~"))
    for base, prefix in ((BASE_DIR, "."), (PARENT_DIR, "..")):
        if full == base or full.startswith(base + os.sep):
            return os.path.join(prefix, os.path.relpath(full, base))
    if full == home:
        return "~"
    if full.startswith(home + os.sep):
        return "~" + full[len(home):]
    return full


def load_key():
    """First readable candidate key file wins. Returns (key, source). Never prints the secret."""
    for candidate in KEY_CANDIDATES:
        try:
            with open(candidate, "r", encoding="utf-8") as fh:
                for line in fh:
                    val = line.strip()
                    if val and not val.startswith("#"):
                        return val, candidate
        except OSError:
            continue
    try:
        with open(HERMES_ENV, "r", encoding="utf-8") as fh:
            for line in fh:
                stripped = line.strip()
                if stripped.startswith("export "):
                    stripped = stripped[7:].strip()
                if stripped.startswith("NINEROUTER_KEY="):
                    val = stripped.split("=", 1)[1].strip().strip("'\"")
                    if val:
                        return val, HERMES_ENV
    except OSError:
        pass
    return None, None


def mask(key):
    if not key:
        return "(none)"
    if len(key) <= 6:
        return "***"
    if len(key) <= 12:
        return key[:3] + "..." + key[-2:]
    return key[:6] + "..." + key[-4:]


def http_get(path, key, timeout=15):
    headers = {"Authorization": "Bearer " + key} if key else {}
    req = urllib.request.Request(HOST + path, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read(_MAX_BODY_BYTES)


def fetch_models(key):
    status, body = http_get("/v1/models", key)
    payload = json.loads(body.decode("utf-8", "replace"))
    data = payload.get("data") if isinstance(payload, dict) else None
    return data if isinstance(data, list) else []


def fetch_health(key):
    """Best-effort server version/health metadata; returns dict."""
    info = {}
    for path in ("/api/health", "/api/status", "/api/version"):
        try:
            status, body = http_get(path, key, timeout=5)
            if status == 200:
                blob = json.loads(body.decode("utf-8", "replace"))
                if isinstance(blob, dict):
                    info = {k: blob[k] for k in list(blob)[:6]}
                break
        except Exception:
            continue
    return info


def _sqlite_ro_uri(path):
    return "file:%s?mode=ro" % urllib.parse.quote(os.path.abspath(path), safe="/")


def fetch_combo_members():
    """Read combo definitions straight from the 9Router SQLite file (read-only)."""
    members, updated = {}, {}
    rows, ok = _db_rows_checked("select name, models, updatedAt from combos")
    if not ok:
        return members, updated
    for name, models, upd in rows:
        try:
            parsed = json.loads(models) if isinstance(models, str) else models
        except Exception:
            parsed = []
        if not isinstance(parsed, list):
            parsed = []
        members[name] = [str(m) for m in parsed]
        updated[name] = str(upd or "")
    return members, updated


def fetch_connection_health():
    """Map provider prefix (and resolved alias) -> list of (label, status)."""
    _fetch_catalog_rows()
    aliases = effective_alias_map()
    out = {}
    for info in fetch_providers_raw():
        raw_prefix = info["prefix"]
        keys = [raw_prefix]
        alias = aliases.get(raw_prefix)
        if alias and alias != raw_prefix:
            keys.append(alias)
        for conn in info["connections"]:
            pair = (conn["name"], conn["status"])
            for k in keys:
                out.setdefault(k, []).append(pair)
    return out


# ----------------------------------------------------------------------------
# providers (new section): nodes + connections + per-provider model lists
# ----------------------------------------------------------------------------
LOGS_DIR = os.path.join(BASE_DIR, "logs")


_SECRET_LOCK = threading.Lock()
_LOG_LOCK = threading.Lock()
_KNOWN_SECRETS = None
_KNOWN_SECRETS_SIG = None
_KNOWN_SECRETS_TS = 0.0
_SECRET_KEY_NAMES = frozenset(
    ("apikey", "accesstoken", "refreshtoken", "idtoken", "clientsecret", "token", "secret", "password")
)
_SECRET_PATTERNS = (
    (r"\bsk-[A-Za-z0-9_\-]{8,}", "sk-***"),
    (r"\b(gsk_|hf_|nvapi-|tvly-|vck_|thk_|oc_|ydc-|cfut_|fc_|jina_)[A-Za-z0-9_\-]{20,}", r"\1***"),
    (r"\bAQ\.[A-Za-z0-9_\-]{20,}", "AQ.***"),
    (r"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}(?:\.[A-Za-z0-9_\-]+)?", "eyJ***"),
)


def _file_mtime(path):
    try:
        return os.stat(path).st_mtime_ns
    except OSError:
        return None


def _invalidate_secret_cache():
    global _KNOWN_SECRETS, _KNOWN_SECRETS_SIG, _KNOWN_SECRETS_TS
    with _SECRET_LOCK:
        _KNOWN_SECRETS = None
        _KNOWN_SECRETS_SIG = None
        _KNOWN_SECRETS_TS = 0.0


def _collect_secret_values(obj, found):
    if isinstance(obj, dict):
        for k, v in obj.items():
            kl = str(k).lower().replace("_", "").replace("-", "")
            if kl in _SECRET_KEY_NAMES and isinstance(v, str):
                s = v.strip()
                if len(s) >= 8:
                    found.add(s)
            elif isinstance(v, (dict, list)):
                _collect_secret_values(v, found)
    elif isinstance(obj, list):
        for item in obj:
            if isinstance(item, (dict, list)):
                _collect_secret_values(item, found)


def _known_secrets(force=False):
    """Every stored provider secret + 9Router/mgmt keys, cached with mtime & WAL invalidation."""
    global _KNOWN_SECRETS, _KNOWN_SECRETS_SIG, _KNOWN_SECRETS_TS
    now = time.time()
    with _SECRET_LOCK:
        if not force and _KNOWN_SECRETS is not None and (now - _KNOWN_SECRETS_TS) < 0.5:
            return _KNOWN_SECRETS
    key, key_src = None, None
    try:
        key, key_src = load_key()
    except Exception:
        pass
    mgmt = _MGMT_TOKEN if _MGMT_TOKEN else None
    sig = (
        _file_mtime(DB_PATH),
        _file_mtime(DB_PATH + "-wal"),
        _file_mtime(DB_PATH + "-shm"),
        key_src,
        _file_mtime(key_src) if key_src else None,
        hashlib.sha256(key.encode("utf-8")).hexdigest()[:12] if key else None,
        bool(mgmt),
    )
    with _SECRET_LOCK:
        if not force and _KNOWN_SECRETS is not None and _KNOWN_SECRETS_SIG == sig:
            _KNOWN_SECRETS_TS = now
            return _KNOWN_SECRETS
    found = set()
    rows, db_ok = _db_rows_checked("select data from providerConnections")
    if db_ok:
        for (blob,) in rows:
            try:
                parsed = json.loads(blob or "{}")
            except Exception:
                continue
            _collect_secret_values(parsed, found)
    if key and len(key.strip()) >= 8:
        found.add(key.strip())
    if mgmt and len(mgmt) >= 8:
        found.add(mgmt)
    ordered = sorted(found, key=len, reverse=True)
    with _SECRET_LOCK:
        _KNOWN_SECRETS = ordered
        if db_ok or not os.path.exists(DB_PATH):
            _KNOWN_SECRETS_SIG = sig
        else:
            _KNOWN_SECRETS_SIG = None
        _KNOWN_SECRETS_TS = now
    return ordered


def _scrub(text):
    """Never let a key or bearer token reach a log file or the screen."""
    if not text:
        return ""
    text = re.sub(r"(?i)(bearer\s+)\S{8,}", r"\1***", str(text))
    for pattern, repl in _SECRET_PATTERNS:
        text = re.sub(pattern, repl, text)
    for secret in _known_secrets():
        if secret in text:
            text = text.replace(secret, "***")
    return text


def _scrub_obj(val):
    if isinstance(val, str):
        return _scrub(val)
    if isinstance(val, dict):
        return {k: _scrub_obj(v) for k, v in val.items()}
    if isinstance(val, (list, tuple)):
        return [_scrub_obj(v) for v in val]
    return val


def _now_stamp():
    return time.strftime("%Y%m%d-%H%M%S")


def iso_now():
    """Exact local timestamp with milliseconds and UTC offset."""
    return datetime.datetime.now().astimezone().isoformat(timespec="milliseconds")


def log_event(record):
    """Append one JSON line per event to logs/tests-YYYYMMDD.jsonl (created on demand).

    Every line carries an exact timestamp in 'ts' (local time, milliseconds, offset).
    """
    try:
        os.makedirs(LOGS_DIR, exist_ok=True)
        now = datetime.datetime.now().astimezone()
        path = os.path.join(LOGS_DIR, "tests-%s.jsonl" % now.strftime("%Y%m%d"))
        row = {"ts": now.isoformat(timespec="milliseconds")}
        for key, val in record.items():
            row[key] = _scrub_obj(val)
        line = json.dumps(row, ensure_ascii=False) + "\n"
        with _LOG_LOCK:
            with open(path, "a", encoding="utf-8") as fh:
                fh.write(line)
            try:
                os.chmod(path, 0o600)
            except OSError:
                pass
        return path
    except Exception:
        return ""


def _db_rows_checked(sql, args=()):
    if not os.path.exists(DB_PATH):
        return [], False
    try:
        con = sqlite3.connect(_sqlite_ro_uri(DB_PATH), uri=True, timeout=5.0)
        try:
            return con.execute(sql, args).fetchall(), True
        finally:
            con.close()
    except Exception:
        return [], False


def _db_rows(sql, args=()):
    rows, _ = _db_rows_checked(sql, args)
    return rows


def fetch_provider_nodes():
    """providerNodes id -> {type, name, prefix, baseUrl, apiType}."""
    nodes = {}
    for nid, ntype, name, data in _db_rows("select id, type, name, data from providerNodes"):
        try:
            blob = json.loads(data or "{}")
            if not isinstance(blob, dict):
                blob = {}
        except Exception:
            blob = {}
        nodes[str(nid)] = {
            "id": str(nid),
            "type": str(ntype or ""),
            "name": str(name or ""),
            "prefix": str(blob.get("prefix") or ""),
            "baseUrl": str(blob.get("baseUrl") or ""),
            "apiType": str(blob.get("apiType") or ""),
        }
    return nodes


def _normalize_iso_frac(raw):
    m = re.match(r"^(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2})\.(\d+)(.*)$", raw)
    if not m:
        return raw
    frac = (m.group(2) + "000000")[:6]
    return "%s.%s%s" % (m.group(1), frac, m.group(3))


def _parse_iso_ts(val):
    """Parse an ISO-8601 or numeric epoch timestamp to an aware UTC datetime, or None."""
    if val is None or isinstance(val, bool):
        return None
    if isinstance(val, (int, float)):
        if not math.isfinite(val) or val <= 0:
            return None
        secs = val / 1000.0 if val > 1e11 else float(val)
        try:
            return datetime.datetime.fromtimestamp(secs, tz=datetime.timezone.utc)
        except (OSError, OverflowError, ValueError):
            return None
    raw = str(val).strip()
    if not raw or raw.lower() in ("none", "null", "false", "0"):
        return None
    if re.fullmatch(r"\d+(?:\.\d+)?", raw):
        return _parse_iso_ts(float(raw))
    if raw.endswith(("Z", "z")):
        raw = raw[:-1] + "+00:00"
    raw = _normalize_iso_frac(raw)
    try:
        dt = datetime.datetime.fromisoformat(raw)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.astimezone(datetime.timezone.utc)


def _is_future_ts(val, now_utc=None):
    """Return True if val is an unexpired timestamp or a non-empty unparsable string."""
    if val is None or isinstance(val, bool):
        return False
    raw = str(val).strip()
    if not raw or raw.lower() in ("none", "null", "false", "0"):
        return False
    dt = _parse_iso_ts(val)
    if dt is None:
        return True
    ref = now_utc or datetime.datetime.now(datetime.timezone.utc)
    return dt > ref


def _safe_float(val, default=0.0):
    try:
        num = float(val)
        return num if math.isfinite(num) else default
    except (TypeError, ValueError):
        return default


def fetch_providers_raw():
    """Merge providerConnections with providerNodes; returns a list of provider dicts.

    Keys stay in memory only (conn['key']) and are never rendered or logged.
    """
    nodes = fetch_provider_nodes()
    merged = {}
    now_utc = datetime.datetime.now(datetime.timezone.utc)
    for cid, provider, name, is_active, priority, data in _db_rows(
        "select id, provider, name, isActive, priority, data from providerConnections order by isActive desc, priority desc"
    ):
        try:
            blob = json.loads(data or "{}")
            if not isinstance(blob, dict):
                blob = {}
        except Exception:
            blob = {}
        psd = blob.get("providerSpecificData")
        if not isinstance(psd, dict):
            psd = {}
        node = nodes.get(str(provider or "")) or {}
        prefix = str(psd.get("prefix") or node.get("prefix") or provider or "")
        if not prefix:
            continue
        all_locks = sorted(
            str(k)[len("modelLock_"):]
            for k, v in blob.items()
            if str(k).startswith("modelLock_") and v not in (None, "", "None", "null", "false", 0, "0", False)
        )
        locks = sorted(
            str(k)[len("modelLock_"):]
            for k, v in blob.items()
            if str(k).startswith("modelLock_") and _is_future_ts(v, now_utc)
        )
        rate_until = str(blob.get("rateLimitedUntil") or "")
        conn = {
            "id": str(cid or ""),
            "name": str(name or ""),
            "provider": str(provider or ""),
            "active": bool(is_active),
            "priority": _safe_float(priority, 0.0),
            "status": str(blob.get("testStatus") or "unknown"),
            "errorCode": str(blob.get("errorCode") or ""),
            "lastError": str(blob.get("lastError") or ""),
            "lastErrorAt": str(blob.get("lastErrorAt") or ""),
            "rateLimitedUntil": rate_until,
            "rateLimitedActive": _is_future_ts(rate_until, now_utc),
            "backoffLevel": str(blob.get("backoffLevel") or "0"),
            "defaultModel": str(blob.get("defaultModel") or ""),
            "locks": locks,
            "all_locks": all_locks,
            "key": str(blob.get("apiKey") or ""),
            "baseUrl": str(psd.get("baseUrl") or node.get("baseUrl") or ""),
            "apiType": str(psd.get("apiType") or node.get("apiType") or "chat"),
        }
        rec = merged.setdefault(
            prefix,
            {
                "prefix": prefix,
                "nodeName": node.get("name") or psd.get("nodeName") or "",
                "baseUrl": conn["baseUrl"],
                "apiType": conn["apiType"],
                "connections": [],
            },
        )
        if not rec["baseUrl"] and conn["baseUrl"]:
            rec["baseUrl"] = conn["baseUrl"]
        # connections are ordered active desc, priority desc: do not let inactive override active
        if rec["apiType"] == "chat" and conn["apiType"] and conn["apiType"] != "chat":
            if conn["active"] or not any(c["active"] for c in rec["connections"]):
                rec["apiType"] = conn["apiType"]
        rec["connections"].append(conn)
    return sorted(merged.values(), key=lambda x: x["prefix"])


def fetch_provider_models(key):
    """9Router /v1/models grouped by provider prefix; combos excluded."""
    grouped = {}
    for m in fetch_models(key):
        if not isinstance(m, dict):
            continue
        owned = str(m.get("owned_by") or "")
        if owned.lower() == "combo":
            continue
        mid = str(m.get("id") or "")
        prefix = owned or (mid.split("/", 1)[0] if "/" in mid else "")
        if not prefix:
            continue
        grouped.setdefault(prefix, []).append(mid)
    for prefix in grouped:
        grouped[prefix].sort()
    return grouped


_ALIAS_MAP = None


def provider_id_alias_map():
    """provider id -> short alias used in /v1/models (reads 9Router's own CLI map if installed).

    Example: codex -> cx. If the file is not found the map is empty and prefixes stay as-is.
    """
    global _ALIAS_MAP
    if _ALIAS_MAP is not None:
        return _ALIAS_MAP
    found = {}
    candidates = []
    exe = shutil.which("9router")
    if exe:
        pkg = os.path.dirname(os.path.realpath(exe))
        candidates.append(os.path.join(pkg, "src", "cli", "utils", "modelSelector.js"))
    for fallback_exe in ("/opt/homebrew/bin/9router", "/usr/local/bin/9router", os.path.expanduser("~/.local/bin/9router")):
        if os.path.exists(fallback_exe):
            pkg = os.path.dirname(os.path.realpath(fallback_exe))
            p = os.path.join(pkg, "src", "cli", "utils", "modelSelector.js")
            if p not in candidates:
                candidates.append(p)
    read_any = False
    for path in candidates:
        try:
            with open(path, "r", encoding="utf-8") as fh:
                src = fh.read()
            read_any = True
        except OSError:
            continue
        block = re.search(r"PROVIDER_ID_TO_ALIAS\s*=\s*\{(.*?)\}", src, re.S)
        if not block:
            continue
        for k, v in re.findall(r"""["']?([\w.-]+)["']?\s*:\s*["']([\w.-]+)["']""", block.group(1)):
            found[k] = v
        break
    if read_any:
        _ALIAS_MAP = found
    return found


def _catalog_alias_map():
    """Derive provider id -> routed prefix from cached /api/models rows."""
    seen = {}
    for m in _CATALOG_CACHE.get("rows") or []:
        if not isinstance(m, dict):
            continue
        prov = str(m.get("provider") or "").strip()
        rm = str(m.get("routedModel") or "").strip()
        if not prov or "/" not in rm:
            continue
        rp = rm.split("/", 1)[0].strip()
        if rp and rp != prov:
            seen.setdefault(prov, set()).add(rp)
    return {prov: next(iter(rps)) for prov, rps in seen.items() if len(rps) == 1}


def effective_alias_map():
    """Combine 9Router's CLI alias map with unambiguous prefixes observed in /api/models."""
    merged = dict(provider_id_alias_map())
    merged.update(_catalog_alias_map())
    return merged


def _provider_prefixes(prefix, aliases=None):
    """All provider ids/aliases that resolve to `prefix`, longest first."""
    amap = effective_alias_map() if aliases is None else aliases
    prefs = {prefix}
    for pid, alias in amap.items():
        if alias == prefix:
            prefs.add(pid)
    return sorted(prefs, key=len, reverse=True)


def _bare_model_id(prefix, model_id, aliases=None):
    """Strip only this provider's own prefix (or alias), preserving vendor namespaces."""
    mid = str(model_id or "").strip()
    if not mid:
        return ""
    for pref in _provider_prefixes(prefix, aliases):
        head = pref + "/"
        if mid.startswith(head):
            return mid[len(head):]
    return mid


def _full_model_id(prefix, model_id, aliases=None):
    """Ensure model_id is prefixed with `prefix/` without clobbering inner slashes."""
    mid = str(model_id or "").strip()
    if not mid:
        return ""
    return prefix + "/" + _bare_model_id(prefix, mid, aliases)


def fetch_providers(key):
    """prefix -> provider info with models, connections, stale ids; plus ordered list."""
    # warm /api/models cache so routedModel aliases (e.g. cloudflare-ai -> cf) resolve
    _fetch_catalog_rows()
    grouped = {}
    try:
        grouped = fetch_provider_models(key)
    except Exception:
        grouped = {}
    infos = {}
    for info in fetch_providers_raw():
        infos[info["prefix"]] = info
    for prefix, mids in grouped.items():
        if prefix not in infos:
            infos[prefix] = {
                "prefix": prefix,
                "nodeName": "",
                "baseUrl": "",
                "apiType": "chat",
                "_apiType_default": True,
                "connections": [],
            }
    # builtin providers are stored under their provider id (codex, cloudflare-ai)
    # but exposed in /v1/models under a short alias (cx, cf): merge into the alias row
    aliases = effective_alias_map()
    for pid in list(infos):
        alias = aliases.get(pid)
        if not alias or alias == pid:
            continue
        src = infos.pop(pid)
        if alias not in infos:
            src["prefix"] = alias
            infos[alias] = src
            continue
        dst = infos[alias]
        dst["connections"] = (dst.get("connections") or []) + (src.get("connections") or [])
        for fld in ("baseUrl", "nodeName"):
            if not dst.get(fld) and src.get(fld):
                dst[fld] = src[fld]
        if src.get("apiType") and (not dst.get("apiType") or dst.get("_apiType_default")):
            dst["apiType"] = src["apiType"]
            dst["_apiType_default"] = False
    for prefix, info in infos.items():
        info.pop("_apiType_default", None)
        srv = list(grouped.get(prefix, []))
        listed = set(srv)
        stale = []
        for conn in info["connections"]:
            for lock in conn.get("all_locks") or conn["locks"]:
                full = _full_model_id(prefix, lock, aliases)
                if full not in listed and full not in stale:
                    stale.append(full)
            if conn["defaultModel"]:
                full = _full_model_id(prefix, conn["defaultModel"], aliases)
                if full not in listed and full not in stale:
                    stale.append(full)
        info["models"] = srv
        info["stale"] = sorted(stale)
        info["status"] = ", ".join(sorted({c["status"] for c in info["connections"]})) or "unknown"
        info["active"] = any(c["active"] for c in info["connections"])
        info["lastError"] = next((c["lastError"] for c in info["connections"] if c["lastError"]), "")
    return infos


def _join_api_url(base_url, suffix):
    """Join an API suffix (e.g. '/models') safely onto base_url, validating http/https."""
    parts = urllib.parse.urlsplit(str(base_url or "").strip())
    if parts.scheme not in ("http", "https") or not parts.netloc:
        return ""
    path = parts.path.rstrip("/")
    if not path.endswith(suffix):
        path = path + suffix
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, path, parts.query, ""))


def _is_codex_conn(conn):
    api_type = str(conn.get("apiType") or "").lower()
    prov = str(conn.get("provider") or "").lower()
    return api_type == "responses" or prov in ("codex", "cx")


def _probe_models_one(conn):
    out = {"name": _scrub(conn.get("name") or ""), "ok": False, "http": None, "sec": None, "count": 0, "ids": [], "error": "", "url": ""}
    url = _join_api_url(conn.get("baseUrl"), "/models")
    out["url"] = url
    if not url:
        out["error"] = "invalid baseUrl scheme or host"
        return out
    started = time.time()
    try:
        headers = {
            "Authorization": "Bearer " + conn["key"],
            "Accept": "application/json",
        }
        if _is_codex_conn(conn):
            headers.update(
                {
                    "User-Agent": "codex_cli_rs/0.200.0",
                    "originator": "codex_cli_rs",
                    "version": "0.200.0",
                }
            )
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=25) as resp:
            body = resp.read(_MAX_BODY_BYTES)
            out["http"] = resp.status
        out["sec"] = time.time() - started
        blob = json.loads(body.decode("utf-8", "replace"))
        data = blob.get("data") if isinstance(blob, dict) else None
        ids = []
        for item in data if isinstance(data, list) else []:
            if isinstance(item, dict) and item.get("id"):
                ids.append(str(item["id"]))
        out["ids"] = ids
        out["count"] = len(ids)
        out["ok"] = out["http"] == 200
    except urllib.error.HTTPError as exc:
        out["http"] = exc.code
        out["sec"] = time.time() - started
        try:
            raw_err = exc.read(_MAX_ERROR_BYTES).decode("utf-8", "replace")
            out["error"] = _scrub(raw_err)[:400]
        except Exception:
            out["error"] = _scrub(str(exc.reason))
        finally:
            try:
                exc.close()
            except Exception:
                pass
    except Exception as exc:
        out["sec"] = time.time() - started
        out["error"] = _scrub("%s: %s" % (type(exc).__name__, exc))
    return out


def upstream_catalog_probe(info):
    """GET {baseUrl}/models with each connection key: what does the vendor itself list?"""
    out = {"ok": False, "http": None, "sec": None, "count": 0, "ids": [], "error": "", "url": "", "per_conn": []}
    conns = [c for c in info["connections"] if c["baseUrl"] and c["key"]]
    if not conns:
        out["error"] = "no connection with baseUrl + API key (builtin OAuth provider: use enter = test through 9Router)"
        return out
    out["per_conn"] = [_probe_models_one(conn) for conn in conns]
    ok_conns = [p for p in out["per_conn"] if p["ok"]]
    merged_ids = []
    seen_ids = set()
    for p in ok_conns:
        for mid in p.get("ids") or []:
            if mid not in seen_ids:
                seen_ids.add(mid)
                merged_ids.append(mid)
    anchor = ok_conns[0] if ok_conns else out["per_conn"][0]
    out["ok"] = bool(ok_conns)
    out["http"] = anchor["http"]
    out["url"] = anchor["url"]
    out["sec"] = sum((p.get("sec") or 0.0) for p in out["per_conn"])
    out["ids"] = merged_ids
    out["count"] = len(merged_ids)
    if not ok_conns:
        errs = [
            "%s: %s" % (p.get("name") or "?", p.get("error") or ("http %s" % p.get("http")))
            for p in out["per_conn"]
            if p.get("error") or not p.get("ok")
        ]
        out["error"] = _scrub("; ".join(errs)[:400])
    return out


# ---------------------------------------------------------------------------
# 9Router management API (localhost, CLI token) + server model catalog + add
# ---------------------------------------------------------------------------
_MGMT_TOKEN = None
_CATALOG_LOCK = threading.Lock()
_CATALOG_CACHE = {"ts": 0.0, "fail_ts": 0.0, "rows": [], "ok": False}


def _nine_data_dir():
    derived = os.path.dirname(os.path.dirname(os.path.abspath(DB_PATH)))
    if os.path.exists(os.path.join(derived, "machine-id")) or os.path.exists(
        os.path.join(derived, "auth", "cli-secret")
    ):
        return derived
    fallback = os.path.expanduser("~/.9router")
    if os.path.exists(os.path.join(fallback, "machine-id")):
        return fallback
    return derived


def mgmt_token():
    """Token 9Router's own CLI sends: sha256(machine-id + salt + cli-secret)[:16].

    Built from local files only and never printed or logged.
    """
    global _MGMT_TOKEN
    if _MGMT_TOKEN:
        return _MGMT_TOKEN
    base = _nine_data_dir()
    try:
        with open(os.path.join(base, "machine-id"), "r", encoding="utf-8") as fh:
            raw = fh.read().strip()
        with open(os.path.join(base, "auth", "cli-secret"), "r", encoding="utf-8") as fh:
            sec = fh.read().strip()
    except OSError:
        return ""
    if raw and sec:
        _MGMT_TOKEN = hashlib.sha256((raw + "9r-cli-auth" + sec).encode("utf-8")).hexdigest()[:16]
        _invalidate_secret_cache()
        return _MGMT_TOKEN
    return ""


def mgmt_call(method, path, body=None, timeout=25):
    """Call a 9Router dashboard /api/... endpoint with the local CLI token.

    Returns (http_status, parsed_json_or_text, error_string). 0 means no response.
    """
    tok = mgmt_token()
    if not tok:
        return 0, None, "9Router CLI token files not readable (machine-id / auth/cli-secret)"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(
        HOST + path,
        data=data,
        method=method,
        headers={
            "x-9r-cli-token": tok,
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = resp.status
            raw = resp.read(_MAX_BODY_BYTES).decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        status = exc.code
        try:
            raw = exc.read(_MAX_ERROR_BYTES).decode("utf-8", "replace")
        except Exception:
            raw = ""
        finally:
            try:
                exc.close()
            except Exception:
                pass
    except Exception as exc:
        return 0, None, _scrub("%s: %s" % (type(exc).__name__, exc))
    try:
        parsed = json.loads(raw) if raw else {}
    except Exception:
        return status, raw, "" if 200 <= status < 300 else _scrub(str(raw))[:200]
    err = ""
    if not (200 <= status < 300):
        err = _extract_error_msg(raw, "http %s" % status)
    return status, parsed, err


def fetch_vendor_models(info):
    """Live model list from the provider's own server, per connection.

    Uses 9Router's /api/providers/<connectionId>/models (it holds the OAuth/API
    credentials, so it works for builtin providers like codex/cx and custom nodes).
    """
    out = {"name": "live", "ids": [], "names": {}, "conns": [], "sec": None, "error": ""}
    started = time.time()
    seen = []
    names = {}
    errors = []
    aliases = effective_alias_map()
    for conn in info.get("connections") or []:
        cid = conn.get("id") or ""
        if not cid:
            continue
        cname = _scrub(conn.get("name") or "")
        cid_q = urllib.parse.quote(str(cid), safe="")
        st, blob, err = mgmt_call("GET", "/api/providers/%s/models" % cid_q)
        entry = {"name": cname, "http": st, "count": 0, "error": ""}
        models = blob.get("models") if isinstance(blob, dict) else None
        if st == 200 and isinstance(models, list):
            for m in models:
                if not isinstance(m, dict):
                    continue
                mid = str(m.get("id") or m.get("slug") or "").strip()
                if not mid:
                    continue
                bare = _bare_model_id(info["prefix"], mid, aliases)
                if bare not in names:
                    seen.append(bare)
                    names[bare] = str(m.get("name") or m.get("display_name") or bare)
                entry["count"] += 1
        else:
            if not err:
                err = "http %s" % st if st else "no response"
                if isinstance(blob, dict) and blob.get("error"):
                    eobj = blob["error"]
                    emsg = eobj.get("message") if isinstance(eobj, dict) else eobj
                    if emsg is not None:
                        err = _scrub(str(emsg))[:160]
            entry["error"] = _scrub(err)
            errors.append("%s: %s" % (cname or cid[:8], entry["error"]))
        out["conns"].append(entry)
    out["ids"] = seen
    out["names"] = names
    out["sec"] = time.time() - started
    if not seen and errors:
        out["error"] = _scrub("; ".join(errors))[:300]
    return out


def invalidate_catalog_cache():
    global _CATALOG_CACHE
    with _CATALOG_LOCK:
        _CATALOG_CACHE = {"ts": 0.0, "fail_ts": 0.0, "rows": [], "ok": False}


def _fetch_catalog_rows(force=False):
    global _CATALOG_CACHE
    now = time.time()
    with _CATALOG_LOCK:
        snap = dict(_CATALOG_CACHE)
    fresh = snap["ok"] and (now - snap["ts"] <= 300.0)
    backing_off = snap["fail_ts"] > 0 and (now - snap["fail_ts"] <= 15.0)
    if force or (not fresh and not backing_off):
        st, blob, _ = mgmt_call("GET", "/api/models", timeout=10)
        rows = blob.get("models") if isinstance(blob, dict) else None
        if st == 200 and isinstance(rows, list):
            with _CATALOG_LOCK:
                _CATALOG_CACHE = {"ts": time.time(), "fail_ts": 0.0, "rows": rows, "ok": True}
            return rows
        with _CATALOG_LOCK:
            _CATALOG_CACHE = {
                "ts": snap["ts"],
                "fail_ts": time.time(),
                "rows": snap["rows"],
                "ok": False,
            }
        return snap["rows"]
    return snap["rows"]


def fetch_9router_catalog(prefix):
    """Models 9Router itself knows for a provider alias (GET /api/models, cached 5 min)."""
    rows = _fetch_catalog_rows()
    with _CATALOG_LOCK:
        fetch_ok = _CATALOG_CACHE["ok"]
    aliases = effective_alias_map()
    valid_provs = set(_provider_prefixes(prefix, aliases))
    head = prefix + "/"
    out = {"name": "catalog", "ids": [], "names": {}, "error": ""}
    for m in rows:
        if not isinstance(m, dict):
            continue
        prov = str(m.get("provider") or "")
        rm = str(m.get("routedModel") or "")
        if prov not in valid_provs and not rm.startswith(head):
            continue
        raw_mid = str(m.get("model") or m.get("id") or "").strip()
        mid = _bare_model_id(prefix, raw_mid, aliases)
        if mid and mid not in out["ids"]:
            out["ids"].append(mid)
            out["names"][mid] = str(m.get("name") or mid)
    if not rows and not fetch_ok:
        out["error"] = "9Router /api/models unavailable"
    return out


def fetch_provider_catalog(info):
    """Every model id the provider's server reports, compared with /v1/models.

    Sources: 'live' (per-connection vendor list), 'catalog' (9Router /api/models)
    and 'direct' (GET {baseUrl}/models) when live returned nothing.
    Returns dict with sources, new candidates (not in 9Router list) and the
    disabled list so the UI can show whether adding = enabling.
    """
    prefix = info["prefix"]
    aliases = effective_alias_map()
    cur = [_bare_model_id(prefix, m, aliases) for m in (info.get("models") or [])]
    cur_set = set(cur)
    live = fetch_vendor_models(info)
    cat = fetch_9router_catalog(prefix)
    sources = [
        {
            "name": "live",
            "count": len(live["ids"]),
            "sec": live["sec"],
            "ids": live["ids"],
            "conns": live["conns"],
            "names": live["names"],
            "error": live.get("error") or "",
        },
        {
            "name": "catalog",
            "count": len(cat["ids"]),
            "sec": None,
            "ids": cat["ids"],
            "conns": [],
            "names": cat["names"],
            "error": cat.get("error") or "",
        },
    ]
    if not live["ids"]:
        probe = upstream_catalog_probe(info)
        dids = []
        dseen = set()
        for i in probe.get("ids") or []:
            b = _bare_model_id(prefix, i, aliases)
            if b and b not in dseen:
                dseen.add(b)
                dids.append(b)
        sources.append(
            {
                "name": "direct",
                "count": len(dids),
                "sec": probe.get("sec"),
                "ids": dids,
                "conns": probe.get("per_conn") or [],
                "names": {},
                "error": probe.get("error") or "",
            }
        )
    tags, names = {}, {}
    for src in sources:
        for mid in src["ids"]:
            tl = tags.setdefault(mid, [])
            if src["name"] not in tl:
                tl.append(src["name"])
            if mid not in names:
                names[mid] = (src.get("names") or {}).get(mid) or mid
    disabled = []
    disabled_error = ""
    st, blob, derr = mgmt_call("GET", "/api/models/disabled?providerAlias=" + urllib.parse.quote(prefix, safe=""))
    if st == 200 and isinstance(blob, dict) and isinstance(blob.get("ids"), list):
        disabled = [_bare_model_id(prefix, str(x), aliases) for x in blob["ids"] if x]
    else:
        disabled_error = derr or ("http %s" % st if st else "invalid response")
    new = []
    for mid in sorted(tags):
        if mid in cur_set:
            continue
        new.append({"id": mid, "name": names.get(mid, mid), "sources": tags[mid], "disabled": mid in disabled})
    out = {
        "ts": iso_now(),
        "prefix": prefix,
        "current": cur,
        "sources": sources,
        "new": new,
        "disabled": disabled,
        "disabled_error": _scrub(disabled_error),
    }
    log_event(
        {
            "kind": "provider-catalog",
            "prefix": prefix,
            "ok": any(s["ids"] for s in sources),
            "count": len(tags),
            "new": len(new),
            "new_ids": [x["id"] for x in new][:80],
            "sources": [{"name": s["name"], "count": s["count"], "error": s["error"]} for s in sources],
        }
    )
    return out


def add_model_to_provider(prefix, model_id, name=None):
    """Add one model to a provider's list in 9Router. The caller MUST have approval.

    - model sitting in 9Router's disabled list -> enable it (DELETE /api/models/disabled)
    - otherwise -> register it as a custom model (POST /api/models/custom)
    Then verify by re-reading /v1/models and append a 'provider-add' log line.
    """
    _fetch_catalog_rows()
    aliases = effective_alias_map()
    bare = _bare_model_id(prefix, model_id, aliases)
    result = {"prefix": prefix, "model": bare, "action": "", "ok": False, "http": None, "detail": ""}
    if not bare:
        result.update(action="abort", ok=False, detail="empty model id - aborting write")
        log_event(dict({"kind": "provider-add"}, **result))
        return result
    key, _ = load_key()
    try:
        listed = {_bare_model_id(prefix, m, aliases) for m in (fetch_provider_models(key).get(prefix) or [])}
    except Exception as exc:
        result.update(action="abort", ok=False, detail=_scrub("cannot read /v1/models before write: %s" % exc))
        log_event(dict({"kind": "provider-add"}, **result))
        return result
    if bare in listed:
        result.update(action="already", ok=True, detail="already in 9Router /v1/models")
        log_event(dict({"kind": "provider-add"}, **result))
        return result
    prefix_q = urllib.parse.quote(prefix, safe="")
    bare_q = urllib.parse.quote(bare, safe="")
    st, blob, err = mgmt_call("GET", "/api/models/disabled?providerAlias=" + prefix_q)
    if err or st != 200 or not isinstance(blob, dict) or not isinstance(blob.get("ids"), list):
        reason = err or ("http %s" % st if st else "invalid response")
        result.update(
            action="abort",
            ok=False,
            http=st or None,
            detail=_scrub("cannot verify disabled list (%s) - aborting write" % reason),
        )
        log_event(dict({"kind": "provider-add"}, **result))
        return result
    disabled = [_bare_model_id(prefix, str(x), aliases) for x in blob["ids"] if x]
    if bare in disabled:
        action = "enable"
        st, blob, err = mgmt_call("DELETE", "/api/models/disabled?providerAlias=%s&id=%s" % (prefix_q, bare_q))
    else:
        action = "custom"
        st, blob, err = mgmt_call(
            "POST",
            "/api/models/custom",
            {"providerAlias": prefix, "id": bare, "type": "llm", "name": name or bare},
        )
    detail = ""
    if err:
        detail = err
    elif not (200 <= (st or 0) < 300):
        detail = "http %s" % st
        if isinstance(blob, dict) and blob.get("error"):
            detail = _scrub("%s: %s" % (detail, blob["error"]))[:200]
    elif isinstance(blob, dict) and blob.get("error"):
        detail = _scrub(str(blob["error"]))[:200]
    ok = False
    if not detail:
        invalidate_catalog_cache()
        last_exc = None
        for attempt in (0, 1, 2):
            try:
                after = {_bare_model_id(prefix, m, aliases) for m in (fetch_provider_models(key).get(prefix) or [])}
                if bare in after:
                    ok = True
                    last_exc = None
                    break
            except Exception as exc:
                last_exc = exc
            if attempt < 2:
                time.sleep(1.0)
        if not ok:
            if last_exc is not None:
                detail = _scrub("verify failed: %s" % last_exc)
            else:
                detail = "write accepted (http %s) but model still missing from /v1/models after 2s - check the 9Router dashboard" % st
    result.update(action=action, ok=ok, http=st, detail=_scrub(detail))
    log_event(dict({"kind": "provider-add"}, **result))
    return result


def _extract_error_msg(body, fallback=""):
    """Extract a readable error string from an HTTP error body without returning 'None'."""
    if isinstance(body, (bytes, bytearray)):
        text = body.decode("utf-8", "replace")
    else:
        text = str(body or "")
    try:
        blob = json.loads(text)
    except Exception:
        return _scrub((text or fallback or "").strip())[:400]
    if isinstance(blob, dict):
        err = blob.get("error")
        if isinstance(err, dict):
            msg = err.get("message") or json.dumps(err, ensure_ascii=False)
            return _scrub(str(msg))[:400]
        if err is not None and str(err).strip():
            return _scrub(str(err))[:400]
        if blob.get("message"):
            return _scrub(str(blob["message"]))[:400]
    return _scrub((text or fallback or "").strip())[:400]


def _extract_message_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, dict) and part.get("text"):
                parts.append(str(part["text"]))
            elif isinstance(part, str):
                parts.append(part)
        return "".join(parts)
    return ""


def _parse_json_completion(body_bytes, result):
    """Parse a non-streaming JSON chat/responses reply safely into result."""
    result["raw_bytes"] = len(body_bytes)
    text = body_bytes.decode("utf-8", "replace")
    try:
        blob = json.loads(text)
    except Exception:
        result["content"] = _scrub(text)[:4000]
        result["error"] = "unparsable body"
        return result
    if not isinstance(blob, dict):
        result["content"] = _scrub(text)[:4000]
        result["error"] = "unexpected JSON response type (%s)" % type(blob).__name__
        return result
    if blob.get("error"):
        err = blob["error"]
        result["error"] = _scrub(
            json.dumps(err, ensure_ascii=False) if isinstance(err, dict) else str(err)
        )[:600]
        return result
    models = result.setdefault("models", [])
    if isinstance(blob.get("model"), str) and blob["model"] and blob["model"] not in models:
        models.append(blob["model"])
    choices = blob.get("choices")
    if isinstance(choices, list) and choices and isinstance(choices[0], dict):
        msg = choices[0].get("message")
        if isinstance(msg, dict):
            result["content"] = _extract_message_text(msg.get("content"))
    if not result["content"] and isinstance(blob.get("output_text"), str):
        result["content"] = blob["output_text"]
    if not result["content"] and isinstance(blob.get("output"), list):
        for item in blob["output"]:
            if not isinstance(item, dict):
                continue
            for part in (item.get("content") or []) if isinstance(item.get("content"), list) else []:
                if isinstance(part, dict) and part.get("text"):
                    result["content"] += str(part["text"])
    if isinstance(blob.get("usage"), dict):
        result["usage"] = blob["usage"]
    if result["content"].lstrip().startswith("[Error] "):
        result["embedded_error"] = _scrub(result["content"].strip())[:500]
    result["ok"] = (
        (not result["error"])
        and (not result["embedded_error"])
        and bool(result["content"].strip())
    )
    return result


def upstream_direct_probe(info, model):
    """Call the vendor endpoint directly (bypassing 9Router) with one tiny request."""
    out = {
        "model": model,
        "ok": False,
        "http": None,
        "ttft": None,
        "total": None,
        "content": "",
        "error": "",
        "embedded_error": "",
        "mode": "direct-probe",
        "max_tokens": 32,
        "timeout": 40,
        "raw_bytes": 0,
    }
    conn = next((c for c in info["connections"] if c["baseUrl"] and c["key"]), None)
    if not conn:
        out["error"] = "no connection with baseUrl + API key (builtin OAuth provider: use enter = test through 9Router)"
        return out
    bare = _bare_model_id(info["prefix"], model)
    api_type = (conn.get("apiType") or info.get("apiType") or "chat").lower()
    if api_type == "responses":
        url = _join_api_url(conn.get("baseUrl"), "/responses")
        payload = {
            "model": bare,
            "input": "reply with exactly PONG9",
            "max_output_tokens": 32,
            "stream": True,
            "store": False,
        }
        headers = {
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
            "User-Agent": "codex_cli_rs/0.200.0",
            "originator": "codex_cli_rs",
            "version": "0.200.0",
        }
    else:
        url = _join_api_url(conn.get("baseUrl"), "/chat/completions")
        payload = {
            "model": bare,
            "messages": [{"role": "user", "content": "reply with exactly PONG9"}],
            "stream": True,
            "max_tokens": 32,
        }
        headers = {"Content-Type": "application/json", "Accept": "text/event-stream"}
    if not url:
        out["error"] = "invalid baseUrl scheme or host"
        return out
    headers["Authorization"] = "Bearer " + conn["key"]
    started = time.time()
    try:
        req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=out["timeout"]) as resp:
            out["http"] = resp.status
            result = {
                "http": resp.status,
                "ttft": None,
                "total": None,
                "content": "",
                "models": [],
                "usage": {},
                "error": "",
                "ok": False,
                "raw_bytes": 0,
                "embedded_error": "",
            }
            ctype = (resp.headers.get("content-type") or "").lower()
            if "event-stream" not in ctype:
                body = resp.read(_MAX_BODY_BYTES)
                result["total"] = time.time() - started
                _parse_json_completion(body, result)
            else:
                _read_stream_lines(resp, result, {}, started)
                result["total"] = time.time() - started
                result["models"] = result.get("models") or []
                if result["content"].lstrip().startswith("[Error] "):
                    result["embedded_error"] = _scrub(result["content"].strip())[:500]
                result["ok"] = (
                    (not result["error"])
                    and not result["embedded_error"]
                    and bool(result["content"].strip())
                )
            out.update(result)
            out["mode"] = "direct-probe"
    except urllib.error.HTTPError as exc:
        out["http"] = exc.code
        out["total"] = time.time() - started
        try:
            body = exc.read(_MAX_ERROR_BYTES).decode("utf-8", "replace")
        except Exception:
            body = ""
        finally:
            try:
                exc.close()
            except Exception:
                pass
        out["error"] = _extract_error_msg(body, str(exc.reason))
    except Exception as exc:
        elapsed = time.time() - started
        out["total"] = elapsed
        name = type(exc).__name__
        if isinstance(exc, urllib.error.URLError):
            reason = getattr(exc, "reason", exc)
            name = type(reason).__name__ if not isinstance(reason, str) else "URLError"
            detail = str(reason)
        else:
            detail = str(exc) or name
        if "timed out" in detail.lower() or "timeout" in name.lower():
            out["error"] = "TIMEOUT after %.0fs (%s)" % (elapsed, name)
        else:
            out["error"] = _scrub("%s: %s" % (name, detail))
    return out


def build_provider_report(info, catalog=None, direct=None, jobs=None, results=None):
    """Markdown report for one provider: info, connections, catalog diff, test table."""
    lines = []
    lines.append("# provider report - %s" % info["prefix"])
    lines.append("")
    lines.append("time: %s" % time.strftime("%Y-%m-%d %H:%M:%S %z"))
    lines.append("")
    lines.append("## provider")
    lines.append("")
    lines.append("- prefix: `%s`" % info["prefix"])
    lines.append("- node: %s" % (info.get("nodeName") or "-"))
    lines.append("- baseUrl: %s" % (info.get("baseUrl") or "-"))
    lines.append("- apiType: %s" % (info.get("apiType") or "-"))
    lines.append("- status: %s" % (info.get("status") or "unknown"))
    lines.append("- active: %s" % ("yes" if info.get("active") else "no"))
    lines.append("")
    lines.append("## connections")
    lines.append("")
    lines.append("| name | active | testStatus | errorCode | locks | lastError |")
    lines.append("|---|---|---|---|---|---|")
    for conn in info["connections"]:
        lines.append(
            "| %s | %s | %s | %s | %s | %s |"
            % (
                conn["name"] or "-",
                "yes" if conn["active"] else "no",
                conn["status"],
                conn["errorCode"] or "-",
                ", ".join(conn["locks"]) or "-",
                _scrub(conn["lastError"] or "-")[:140].replace("|", "/").replace("\r", " ").replace("\n", " "),
            )
        )
    lines.append("")
    lines.append("## 9Router model list for this provider (%d)" % len(info.get("models") or []))
    lines.append("")
    if info.get("models"):
        lines.append("```")
        lines.extend(info["models"])
        lines.append("```")
    else:
        lines.append("(none)")
    if info.get("stale"):
        lines.append("")
        lines.append("stale ids (known from locks/defaultModel, not in /v1/models): " + ", ".join(info["stale"]))
    lines.append("")
    lines.append("## server model catalog (live vendor list + 9Router catalog)")
    lines.append("")
    if not catalog:
        lines.append("not run")
    elif catalog.get("sources") is not None:
        lines.append("- fetched: %s" % (catalog.get("ts") or "-"))
        lines.append("")
        lines.append("| source | ids | time | error |")
        lines.append("|---|---|---|---|")
        for src in catalog.get("sources") or []:
            lines.append(
                "| %s | %s | %s | %s |"
                % (
                    src.get("name"),
                    src.get("count"),
                    human_ms(src.get("sec")),
                    _scrub(src.get("error") or "-").replace("|", "/").replace("\r", " ").replace("\n", " "),
                )
            )
        for src in catalog.get("sources") or []:
            for one in src.get("conns") or []:
                lines.append(
                    "  - %s conn %s: http %s, models %s, %s%s"
                    % (
                        src.get("name"),
                        one.get("name") or "-",
                        one.get("http"),
                        one.get("count"),
                        human_ms(one.get("sec")),
                        (", error: " + _scrub(one.get("error") or "")) if one.get("error") else "",
                    )
                )
        lines.append("")
        new = catalog.get("new") or []
        lines.append("new on server but not in 9Router /v1/models: %d" % len(new))
        lines.append("")
        if new:
            lines.append("| model | name | sources | disabled in 9Router |")
            lines.append("|---|---|---|---|")
            for cand in new:
                lines.append(
                    "| %s | %s | %s | %s |"
                    % (
                        cand.get("id"),
                        str(cand.get("name") or "").replace("|", "/"),
                        ",".join(cand.get("sources") or []),
                        "yes" if cand.get("disabled") else "no",
                    )
                )
    else:
        lines.append("### upstream probe (direct {baseUrl}/models)")
        lines.append("")
        lines.append("- url: %s" % (catalog.get("url") or "-"))
        lines.append("- http: %s   time: %s   ids: %s" % (catalog.get("http"), human_ms(catalog.get("sec")), catalog.get("count")))
        for one in catalog.get("per_conn") or []:
            lines.append(
                "  - conn %s: http %s, ids %s, time %s%s"
                % (
                    one.get("name") or "-",
                    one.get("http"),
                    one.get("count"),
                    human_ms(one.get("sec")),
                    (", error: " + _scrub(one.get("error") or "")) if one.get("error") else "",
                )
            )
        if catalog.get("error"):
            lines.append("- error: %s" % _scrub(catalog["error"]))
        up = [i for i in catalog.get("ids") or []]
        if up or info.get("models"):
            bare_srv = sorted(_bare_model_id(info["prefix"], i) for i in info.get("models") or [])
            up_bare = sorted(_bare_model_id(info["prefix"], i) for i in up)
            missing = sorted(set(bare_srv) - set(up_bare))
            extra = sorted(set(up_bare) - set(bare_srv))
            lines.append("- listed upstream but not in 9Router: %s" % (", ".join(extra) or "-"))
            lines.append("- listed in 9Router but not upstream: %s" % (", ".join(missing) or "-"))
            if up_bare:
                lines.append("- upstream ids: " + ", ".join(up_bare))
    if direct:
        lines.append("")
        lines.append("## direct upstream probe (bypasses 9Router)")
        lines.append("")
        label, hint = diagnose(direct)
        lines.append("- model: %s   ok: %s   http: %s   diagnosis: %s" % (direct.get("model"), direct.get("ok"), direct.get("http"), label))
        if direct.get("error"):
            lines.append("- error: %s" % _scrub(direct["error"]))
        if direct.get("content"):
            lines.append("- reply: %s" % _scrub(direct["content"].strip()).replace("\r", " ").replace("\n", " ")[:300])
    if jobs is not None and results is not None:
        lines.append("")
        lines.append("## test results via 9Router")
        lines.append("")
        lines.append("| # | model | run | status | http | ttft | total | chars | diagnosis / note |")
        lines.append("|---|---|---|---|---|---|---|---|---|")
        ok_n = 0
        ran_n = 0
        for i, ((model, rep, tot), res) in enumerate(zip(jobs, results), start=1):
            if res is None:
                lines.append("| %d | %s | - | not run | - | - | - | - | - |" % (i, model))
                continue
            ran_n += 1
            if res["ok"]:
                ok_n += 1
                label = _scrub((res.get("content") or "").strip()).replace("\r", " ").replace("\n", " ")[:40]
            else:
                label = _scrub(diagnose(res)[0]).replace("\r", " ").replace("\n", " ")
            lines.append(
                "| %d | %s | %s | %s | %s | %s | %s | %d | %s |"
                % (
                    i,
                    model,
                    ("%d/%d" % (rep, tot)) if tot > 1 else "-",
                    "PASS" if res["ok"] else "FAIL",
                    res.get("http") or "-",
                    human_ms(res.get("ttft")),
                    human_ms(res.get("total")),
                    len(res.get("content") or ""),
                    label.replace("|", "/"),
                )
            )
        lines.append("")
        not_run = len(jobs) - ran_n
        summary = "summary: %d/%d pass" % (ok_n, ran_n)
        if not_run:
            summary += " (%d fail, %d not run of %d total)" % (ran_n - ok_n, not_run, len(jobs))
        elif ran_n - ok_n:
            summary += " (%d fail)" % (ran_n - ok_n)
        lines.append(summary)
    lines.append("")
    return "\n".join(lines)


def save_provider_report(text, prefix):
    try:
        os.makedirs(LOGS_DIR, exist_ok=True)
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")[:-3]
        safe_prefix = re.sub(r"[^A-Za-z0-9._-]+", "_", str(prefix or "")).strip("._-") or "provider"
        base = os.path.join(LOGS_DIR, "provider-%s-%s" % (safe_prefix, stamp))
        n = 1
        while True:
            path = (base + ".md") if n == 1 else ("%s-%d.md" % (base, n))
            try:
                with open(path, "x", encoding="utf-8") as fh:
                    fh.write(text)
                try:
                    os.chmod(path, 0o600)
                except OSError:
                    pass
                return path
            except FileExistsError:
                n += 1
    except Exception:
        return ""


# ----------------------------------------------------------------------------
# the actual test
# ----------------------------------------------------------------------------
def diagnose(res):
    """Map a result dict to a (label, hint) pair using known 9Router/vendor patterns."""
    if not res:
        return ("no result", "")
    http = res.get("http")
    err = (res.get("error") or "").strip()
    low = err.lower()
    content = (res.get("content") or "").strip()
    if res.get("cancelled") or low.startswith("cancelled"):
        return ("cancelled by user", "")
    if low.startswith("timeout") or "timed out" in low or "read operation timed out" in low or "connect timeout" in low:
        return (
            "timeout - no complete answer",
            "the stream did not finish inside the response timeout; try the next mode or check the provider",
        )
    if res.get("embedded_error") or (not (http and http >= 400) and content.startswith("[Error] ")):
        return (
            "upstream error inside the stream",
            "9Router turned an upstream response.failed event into reply text; treat it as FAIL, retry or fix the upstream",
        )
    if "model_not_found" in low or (http == 404 and "model" in low):
        return (
            "model not offered in this account group",
            "the vendor /v1/models list is the source of truth; only the ids it lists can answer",
        )
    if "client_not_allowed" in low or (http == 403 and any(k in low for k in ("user-agent", "client", "originator"))):
        return (
            "client identity rejected (403)",
            "vendor-side User-Agent/version gate; an allowed client identity is required",
        )
    if http == 403:
        return (
            "forbidden (403)",
            "access denied by upstream (key permissions, billing, region block, or client identity gate)",
        )
    if "service temporarily unavailable" in low:
        return (
            "vendor service unavailable (503)",
            "service-level outage on the vendor side - not the key, the UA or the model",
        )
    if "chat_completions_disabled" in low:
        return (
            "vendor disabled /v1/chat/completions",
            "this vendor only accepts the responses endpoint; reach it through a 9Router combo",
        )
    if "reasoning effort" in low:
        return (
            "reasoning_effort not accepted",
            "the upstream model does not support the reasoning effort that was sent",
        )
    if "insufficient" in low and "balance" in low:
        return ("vendor account out of balance/quota", "top up the vendor key or use another connection")
    if http == 401 or "invalid api key" in low or "unauthorized" in low:
        if res.get("mode") == "direct-probe":
            return ("vendor rejected the API key (401)", "check the provider connection API key in 9Router")
        return ("rejected API key (401)", "check api-key.txt or the upstream provider connection key")
    if http == 429 or "rate limit" in low or "quota" in low:
        return ("rate limited / quota exhausted", "wait for the reset window or fall back")
    if any(k in low for k in ("nodename", "name or service not known", "getaddrinfo", "temporary failure in name resolution")):
        return ("DNS resolution failed", "check network/DNS or the provider baseUrl")
    if any(k in low for k in ("connection reset", "connection refused", "remotedisconnected")):
        return ("connection dropped before completion", "9Router or the upstream closed the socket; retry")
    if "upstream request failed" in low:
        return ("upstream request failed", "vendor upstream rejected the call; retry or fall back")
    if http == 404:
        return ("404 not found", "check the model id or the endpoint")
    if http and http >= 500:
        return ("server error %s" % http, "upstream or gateway failed")
    if http == 400:
        return ("bad request (400)", "the upstream rejected the payload")
    if res.get("ok"):
        return ("ok", "")
    if not content and not err:
        return ("empty reply", "no content and no error captured")
    return ("failed", "")


def _read_stream_lines(resp, result, state, started, cancel=None):
    """Consume an SSE stream (chat-completions or responses style) into result.

    Handles: chat `choices[].delta.content`, responses `response.output_text.delta`,
    error objects, `response.failed` / `response.incomplete` events, multi-line
    `data:` blocks, and `[DONE]`.
    """
    seen_models = result.setdefault("models", [])
    data_buf = []

    def _process_chunk(chunk):
        if chunk == "[DONE]":
            return True
        try:
            obj = json.loads(chunk)
        except Exception:
            return False
        if not isinstance(obj, dict):
            return False
        if obj.get("error"):
            err = obj["error"]
            if not result["error"]:
                result["error"] = _scrub(
                    json.dumps(err, ensure_ascii=False) if isinstance(err, dict) else str(err)
                )[:600]
            return True
        kind = str(obj.get("type") or "")
        resp_obj = obj.get("response") if isinstance(obj.get("response"), dict) else None
        if kind in ("error", "response.failed"):
            detail = obj.get("error") or (resp_obj or {}).get("error") or obj
            if not result["error"]:
                result["error"] = _scrub(json.dumps(detail, ensure_ascii=False))[:600]
            return True
        if kind == "response.incomplete":
            inc = (resp_obj or {}).get("incomplete_details") or obj.get("incomplete_details") or {}
            reason = str((inc.get("reason") if isinstance(inc, dict) else "") or "unknown")
            if reason == "max_output_tokens" and result["content"].strip():
                result["incomplete_reason"] = reason
            elif not result["error"]:
                detail = obj.get("error") or (resp_obj or {}).get("error")
                result["error"] = _scrub(
                    json.dumps(detail, ensure_ascii=False)
                    if detail
                    else "response.incomplete (%s)" % reason
                )[:600]
            return False
        model_id = obj.get("model") or (resp_obj or {}).get("model")
        if isinstance(model_id, str) and model_id and model_id not in seen_models:
            seen_models.append(model_id)
        if obj.get("usage"):
            result["usage"] = obj["usage"]
        if (resp_obj or {}).get("usage"):
            result["usage"] = resp_obj["usage"]
        prev_len = len(result["content"])
        if kind in ("response.output_text.delta", "response.text.delta") and isinstance(obj.get("delta"), str):
            result["content"] += obj["delta"]
        elif kind == "response.output_text.done" and not result["content"] and obj.get("text"):
            result["content"] = str(obj["text"])
        choices = obj.get("choices")
        if isinstance(choices, list):
            for choice in choices:
                if not isinstance(choice, dict):
                    continue
                delta = choice.get("delta")
                if isinstance(delta, dict) and isinstance(delta.get("content"), str) and delta["content"]:
                    result["content"] += delta["content"]
                if choice.get("finish_reason"):
                    result["usage"] = obj.get("usage") or result["usage"]
        if kind in ("response.completed", "response.done") and resp_obj and not result["content"]:
            output_items = resp_obj.get("output")
            if isinstance(output_items, list):
                for item in output_items:
                    if not isinstance(item, dict):
                        continue
                    parts = item.get("content")
                    if not isinstance(parts, list):
                        continue
                    for part in parts:
                        if isinstance(part, dict) and part.get("text"):
                            result["content"] += str(part["text"])
        if result["ttft"] is None and len(result["content"]) > prev_len and result["content"][prev_len:].strip():
            result["ttft"] = time.time() - started
        if state is not None:
            state.update(
                {
                    "phase": "streaming",
                    "bytes": result["raw_bytes"],
                    "content": result["content"],
                    "ttft": result["ttft"],
                    "models": list(seen_models),
                }
            )
        return False

    stop = False
    for raw in resp:
        if cancel is not None and cancel.is_set():
            result["cancelled"] = True
            break
        result["raw_bytes"] += len(raw)
        line = raw.decode("utf-8", "replace").rstrip("\r\n")
        if not line:
            if data_buf:
                stop = _process_chunk("\n".join(data_buf).strip())
                data_buf.clear()
                if stop:
                    break
            continue
        if line.startswith("data:"):
            part = line[5:].lstrip(" ")
            if part == "[DONE]":
                if data_buf:
                    _process_chunk("\n".join(data_buf).strip())
                    data_buf.clear()
                break
            data_buf.append(part)
            # handle single-line SSE payloads emitted without a trailing blank line
            if len(data_buf) == 1:
                try:
                    json.loads(part)
                except Exception:
                    continue
                stop = _process_chunk(data_buf.pop())
                if stop:
                    break
    if not stop and data_buf and not result.get("cancelled"):
        _process_chunk("\n".join(data_buf).strip())
        data_buf.clear()
    result["models"] = seen_models
    return result


# ----------------------------------------------------------------------------
# the actual test
# ----------------------------------------------------------------------------
def _abort_response(cancel_ref):
    """Best-effort thread-safe immediate abort of an in-flight HTTP stream socket."""
    if not isinstance(cancel_ref, dict):
        return
    lock = cancel_ref.get("lock")
    if lock is not None:
        with lock:
            cancel_ref["aborted"] = True
            resp = cancel_ref.get("resp")
    else:
        cancel_ref["aborted"] = True
        resp = cancel_ref.get("resp")
    if resp is None:
        return
    try:
        fp = getattr(resp, "fp", None)
        raw = getattr(fp, "raw", None) if fp is not None else None
        sock = getattr(raw, "_sock", None) if raw is not None else None
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
    except Exception:
        pass
    try:
        resp.close()
    except Exception:
        pass


def run_test(model, key, timeout=None, cancel=None, state=None, cancel_ref=None):
    """Streaming chat request; returns a result dict with timings and payload.

    When `state` is a dict it is updated live ("phase", "bytes", "content",
    "ttft", "models") so the caller can render progress while the request runs.
    Prompt, max_tokens and timeout come from the active profile (see PROFILES).
    """
    prof = current_profile()
    timeout = prof["timeout"] if timeout is None else timeout
    if state is not None:
        state.update({"phase": "connecting", "bytes": 0, "content": "", "ttft": None, "models": []})
    result = {
        "model": model,
        "mode": prof["name"],
        "timeout": timeout,
        "max_tokens": prof["max_tokens"],
        "ok": False,
        "http": None,
        "ttft": None,
        "total": None,
        "content": "",
        "models": [],
        "usage": {},
        "error": "",
        "cancelled": False,
        "embedded_error": "",
        "incomplete_reason": "",
        "raw_bytes": 0,
    }
    payload = json.dumps(
        {
            "model": model,
            "messages": [{"role": "user", "content": prof["prompt"]}],
            "stream": True,
            "max_tokens": prof["max_tokens"],
        }
    ).encode()
    req = urllib.request.Request(
        HOST + "/v1/chat/completions",
        data=payload,
        headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"},
        method="POST",
    )
    started = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            already_aborted = False
            if isinstance(cancel_ref, dict):
                lock = cancel_ref.get("lock")
                if lock is not None:
                    with lock:
                        already_aborted = bool(cancel_ref.get("aborted"))
                        if not already_aborted:
                            cancel_ref["resp"] = resp
                else:
                    already_aborted = bool(cancel_ref.get("aborted"))
                    if not already_aborted:
                        cancel_ref["resp"] = resp
            if already_aborted or (cancel is not None and cancel.is_set()):
                result["cancelled"] = True
                result["error"] = "cancelled"
                result["total"] = time.time() - started
                return result
            result["http"] = resp.status
            ctype = (resp.headers.get("content-type") or "").lower()
            if "event-stream" not in ctype:
                body = resp.read(_MAX_BODY_BYTES)
                result["total"] = time.time() - started
                if cancel is not None and cancel.is_set():
                    result["cancelled"] = True
                    result["error"] = "cancelled"
                    return result
                _parse_json_completion(body, result)
                return result
            _read_stream_lines(resp, result, state, started, cancel=cancel)
        result["total"] = time.time() - started
        if result["content"].lstrip().startswith("[Error] "):
            result["embedded_error"] = _scrub(result["content"].strip())[:500]
        result["ok"] = (
            (not result["error"])
            and (not result["cancelled"])
            and not result["embedded_error"]
            and bool(result["content"].strip())
        )
    except urllib.error.HTTPError as exc:
        result["http"] = exc.code
        result["total"] = time.time() - started
        try:
            body = exc.read(_MAX_ERROR_BYTES).decode("utf-8", "replace")
        except Exception:
            body = ""
        finally:
            try:
                exc.close()
            except Exception:
                pass
        result["content"] = _scrub(body)[:4000]
        result["error"] = _extract_error_msg(body, str(exc.reason))
    except Exception as exc:  # timeout, reset, refused, cancelled
        elapsed = time.time() - started
        result["total"] = elapsed
        if cancel is not None and cancel.is_set():
            result["cancelled"] = True
            result["error"] = "cancelled"
        else:
            name = type(exc).__name__
            if isinstance(exc, urllib.error.URLError):
                reason = getattr(exc, "reason", exc)
                name = type(reason).__name__ if not isinstance(reason, str) else "URLError"
                detail = str(reason)
            else:
                detail = str(exc) or name
            if "timed out" in detail.lower() or "timeout" in name.lower():
                result["error"] = "TIMEOUT after %.0fs (%s)" % (elapsed, name)
            else:
                result["error"] = _scrub("%s: %s" % (name, detail))
    finally:
        if isinstance(cancel_ref, dict):
            lock = cancel_ref.get("lock")
            if lock is not None:
                with lock:
                    cancel_ref["resp"] = None
            else:
                cancel_ref["resp"] = None
    return result


# ----------------------------------------------------------------------------
# terminal
# ----------------------------------------------------------------------------
class Screen:
    def __init__(self):
        self.cols, self.rows = shutil.get_terminal_size((100, 32))
        self.width = max(20, min(self.cols - 2, 108))

    def refresh_size(self):
        self.cols, self.rows = shutil.get_terminal_size((100, 32))
        self.width = max(20, min(self.cols - 2, 108))
        return self

    def clear(self):
        sys.stdout.write(ESC + "H" + ESC + "2J")

    def line(self, text=""):
        sys.stdout.write(text + "\n")

    def rule(self, char="-" ):
        self.line(dim(char * self.width))

    def box_top(self, title=""):
        head = "--[ " + title + " ]" if title else ""
        pad = max(0, self.width - 2 - visible_len(head))
        self.line(c("+" + head + "-" * pad + "+", "blue"))

    def box_bottom(self):
        self.line(c("+" + "-" * (self.width - 2) + "+", "blue"))

    def box_line(self, text, colour=None):
        inner = max(1, self.width - 4)
        body = fit(text, inner)
        if colour:
            body = c(body, colour)
        self.line(c("| ", "blue") + body + c(" |", "blue"))

    def flush(self):
        sys.stdout.flush()


def read_key(fd):
    def _read_byte():
        return os.read(fd, 1)

    try:
        raw = _read_byte()
    except OSError as exc:
        if exc.errno in (errno.EIO, errno.EBADF):
            return "quit"
        raise
    if not raw:
        return "quit"
    b0 = raw[0]
    if b0 == 0x1B:
        ready, _, _ = select.select([fd], [], [], 0.08)
        if not ready:
            return "esc"
        nxt = _read_byte()
        if not nxt:
            return "esc"
        if nxt == b"O":
            ready, _, _ = select.select([fd], [], [], 0.08)
            if not ready:
                return ""
            final = _read_byte()
            return {
                b"A": "up",
                b"B": "down",
                b"C": "right",
                b"D": "left",
                b"H": "home",
                b"F": "end",
            }.get(final, "")
        if nxt == b"[":
            buf = bytearray()
            final = b""
            for _ in range(16):
                ready, _, _ = select.select([fd], [], [], 0.08)
                if not ready:
                    return ""
                part = _read_byte()
                if not part:
                    return ""
                byte = part[0]
                if 0x40 <= byte <= 0x7E:
                    final = part
                    break
                buf.append(byte)
            if not final:
                return ""
            params = buf.decode("ascii", "ignore")
            if final == b"~":
                code = params.split(";", 1)[0]
                return {
                    "1": "home",
                    "4": "end",
                    "5": "pgup",
                    "6": "pgdown",
                    "7": "home",
                    "8": "end",
                    "3": "delete",
                }.get(code, "")
            return {
                b"A": "up",
                b"B": "down",
                b"C": "right",
                b"D": "left",
                b"H": "home",
                b"F": "end",
            }.get(final, "")
        # Alt+<key> or unrecognized escape prefix: ignore instead of cancelling
        return ""
    if b0 >= 0xC0:
        need = 1 if b0 < 0xE0 else (2 if b0 < 0xF0 else 3)
        buf = bytearray(raw)
        for _ in range(need):
            ready, _, _ = select.select([fd], [], [], 0.05)
            if not ready:
                break
            part = _read_byte()
            if not part:
                break
            buf.extend(part)
        ch = buf.decode("utf-8", "replace")
    else:
        ch = raw.decode("utf-8", "replace")
    if ch in ("\r", "\n"):
        return "enter"
    if ch == "\t":
        return "tab"
    if ch == "\x03":
        return "quit"
    if ch == "\x04":
        return "quit"
    if ch == "\x0c":
        return "refresh"
    return ch


class App:
    def __init__(self, key, key_source):
        self.key = key
        self.key_source = key_source
        self.screen = Screen()
        self.models = []
        self.combos = []
        self.members = {}
        self.members_updated = {}
        self.conn_health = {}
        self.index = 0
        self.offset = 0
        self.status = ""
        self.health = {}
        self.last_result = None
        self.last_model = None
        self.cancelled = None
        self.note = ""
        self.providers = {}
        self.prov_index = 0
        self.provider_probes = {}
        self.provider_direct = {}
        self.provider_results = {}
        self.provider_catalogs = {}
        self.report_path = ""
        self.reload_ok = False
        self.last_batch_cancelled = False

    # -- data ---------------------------------------------------------------
    def reload(self, render=True):
        self.reload_ok = False
        invalidate_catalog_cache()
        _invalidate_secret_cache()
        self.status = "loading models ..."
        if render:
            self.render_list()
        try:
            raw = fetch_models(self.key)
        except urllib.error.HTTPError as exc:
            self.status = "9Router replied HTTP %s - check the API key" % exc.code
            self.combos = []
            self.health = {}
            self.members = {}
            self.members_updated = {}
            self.providers = {}
            self.conn_health = {}
            return
        except Exception as exc:
            self.status = _scrub("cannot reach 9Router at %s (%s)" % (HOST, type(exc).__name__))
            self.combos = []
            self.health = {}
            self.members = {}
            self.members_updated = {}
            self.providers = {}
            self.conn_health = {}
            return
        self.members, self.members_updated = fetch_combo_members()
        try:
            self.providers = fetch_providers(self.key)
        except Exception:
            self.providers = {}
        self.conn_health = fetch_connection_health()
        self.health = fetch_health(self.key)
        combos = [m for m in raw if str(m.get("owned_by", "")).lower() == "combo"]
        for item in combos:
            name = str(item.get("id"))
            if name not in self.members:
                self.members[name] = []
        combos.sort(key=lambda m: str(m.get("id")).lower())
        self.combos = combos
        self.index = max(0, min(self.index, max(0, len(self.combos) - 1)))
        self.reload_ok = True
        self.status = "%d combos loaded" % len(self.combos)

    def selected(self):
        if not self.combos or not (0 <= self.index < len(self.combos)):
            return None
        return str(self.combos[self.index].get("id"))

    # -- layout -------------------------------------------------------------
    def visible_rows(self):
        return max(6, self.screen.rows - 16)

    def clamp_scroll(self):
        vis = self.visible_rows()
        if self.index < self.offset:
            self.offset = self.index
        elif self.index >= self.offset + vis:
            self.offset = self.index - vis + 1
        if self.offset < 0:
            self.offset = 0

    def header(self):
        sc = self.screen
        sc.clear()
        sc.line()
        title = " 9ROUTER  COMBO  TESTER "
        pad = max(0, (sc.width - len(title)) // 2)
        sc.line(c("=" * sc.width, "blue"))
        sc.line(bold(c(" " * pad + title, "cyan")))
        sc.line(c("=" * sc.width, "blue"))
        host_line = "  endpoint  %s" % HOST
        key_line = "  api key   %s  %s" % (
            mask(self.key),
            dim("(%s)" % pretty_path(self.key_source) if self.key_source else "(not found)"),
        )
        sc.line(host_line)
        sc.line(key_line)
        sc.line("  project   %s  %s" % (os.path.basename(BASE_DIR) or BASE_DIR, dim("(all paths relative to this folder)")))
        meta = "  time      %s" % time.strftime("%Y-%m-%d %H:%M:%S")
        sc.line(meta)
        if self.health:
            extra = "  server    " + ", ".join("%s=%s" % (k, v) for k, v in list(self.health.items())[:4])
            sc.line(dim(_scrub(extra)[: max(0, sc.width - 2)]))
        sc.rule()

    def row_text(self, item, width):
        name = str(item.get("id"))
        caps = item.get("capabilities") or {}
        flags = "".join(
            ch
            for ch, ok in (
                ("v", caps.get("vision")),
                ("p", caps.get("pdf")),
                ("a", caps.get("audioInput")),
                ("i", caps.get("imageOutput")),
            )
            if ok
        ) or "-"
        mem = self.members.get(name) or []
        mem_txt = ", ".join(mem) if mem else dim("members unknown")
        left = "%-22s" % name[:22]
        mid = "%2d  %-4s " % (len(mem), flags)
        body = "  " + left + dim("|") + " " + mid + "| " + mem_txt
        return fit(body, width)

    def render_list(self):
        self.header()
        sc = self.screen
        vis = self.visible_rows()
        self.clamp_scroll()
        if not self.combos:
            sc.box_top("no combos")
            sc.box_line(c(self.status or "empty list", "yellow"))
            sc.box_bottom()
        else:
            sc.line(
                dim("    %-22s  %-11s %s" % ("COMBO", "MEMBERS", "MODELS INSIDE THE COMBO"))
            )
            sc.rule("-")
            for pos in range(self.offset, min(len(self.combos), self.offset + vis)):
                text = self.row_text(self.combos[pos], sc.width)
                if pos == self.index:
                    sc.line(HL + BOLD + text + RESET)
                else:
                    sc.line(text)
            sc.rule("-")
            sel = self.selected()
            mem = self.members.get(sel) or []
            sc.line(
                "  selected  %s   %s"
                % (bold(sel), dim("%d member(s): %s" % (len(mem), ", ".join(mem) if mem else "-")))
            )
        sc.line()
        prof = current_profile()
        hint_bar(
            sc,
            [
                ("up/down", "move"),
                ("enter", "test combo"),
                ("m", "member"),
                ("a", "all members"),
                ("p", "providers"),
                ("l", "mode: " + prof["name"]),
                ("r", "reload"),
                ("ctrl-c", "quit"),
            ],
        )
        sc.line(
            "  " + dim("retry on failure: %s s" % " / ".join(str(x) for x in COOLDOWNS))
            + "    " + dim(_scrub(self.status))
        )
        sc.flush()

    def render_result(self, result, attempt=1, history=None):
        sc = self.screen
        self.header()
        ok = result["ok"]
        tag = c(" PASS ", "green") if ok else c(" FAIL ", "red")
        sc.box_top("result")
        sc.box_line(
            "  %s  %s   %s   %s"
            % (
                tag,
                bold(result["model"]),
                dim("mode %s" % result.get("mode", current_profile()["name"])),
                dim("attempt %d of %d" % (attempt, MAX_ATTEMPTS)),
            )
        )
        sc.box_bottom()
        if self.note:
            sc.line(dim("  " + self.note))
        sc.line()
        sc.line(
            "  http       %s     ttft %s     total %s"
            % (
                c(result["http"], "green" if ok else "red"),
                human_ms(result["ttft"]),
                bold(human_ms(result["total"])),
            )
        )
        sc.line(
            dim(
                "  profile    %s   max_tokens %s   timeout %s s"
                % (
                    result.get("mode", "?"),
                    result.get("max_tokens", "-"),
                    result.get("timeout", "-"),
                )
            )
        )
        answered = result.get("models") or []
        if answered:
            sc.line("  answered   " + c(", ".join(answered), "magenta"))
            if len(answered) > 1:
                sc.line(dim("             (several models answered in this stream)"))
        else:
            sc.line("  answered   " + dim("nothing - no chunk carried a model id"))
        usage = result.get("usage") or {}
        if usage:
            sc.line(
                dim(
                    "  tokens     prompt %s / completion %s / total %s"
                    % (
                        usage.get("prompt_tokens", "?"),
                        usage.get("completion_tokens", "?"),
                        usage.get("total_tokens", "?"),
                    )
                )
            )
        if result.get("incomplete_reason"):
            sc.line(dim("  note       truncated (%s)" % result["incomplete_reason"]))
        sc.line(
            "  received   %s bytes   reply %s chars"
            % (result["raw_bytes"], len(result.get("content") or ""))
        )
        sc.rule()
        if result["error"]:
            sc.line(c("  server error", "red"))
            for line in wrap(_scrub(result["error"]), sc.width - 4):
                sc.line("    " + c(line, "yellow"))
            sc.rule()
        content = _scrub((result.get("content") or "").strip())
        if content:
            sc.line(c("  server reply", "cyan"))
            shown = content[:2000]
            lines = wrap(shown, sc.width - 4)
            for line in lines[:14]:
                sc.line("    " + line)
            if len(lines) > 14 or len(content) > 2000:
                sc.line(dim("    ... (%d chars total, press c to copy the whole reply)" % len(content)))
        elif not result["error"]:
            sc.line(dim("  empty reply body"))
        label, hint = diagnose(result)
        if label != "ok":
            sc.rule()
            sc.line("  diagnosis  " + c(label, "yellow" if not ok else "green"))
            if hint:
                for line in wrap(hint, sc.width - 8):
                    sc.line("    " + dim(line))
        mem = self.members.get(result["model"]) or []
        if mem:
            sc.rule()
            sc.line(dim("  combo members"))
            for member in mem:
                sc.line("    - " + member + self.member_hint(member))
        if history:
            sc.rule()
            sc.line(dim("  attempts"))
            for idx, (att, res) in enumerate(history, start=1):
                state = c("PASS", "green") if res["ok"] else c("FAIL", "red")
                brief = _scrub(res["error"] or res["content"].strip() or "-")
                sc.line(
                    "    %d  attempt %d  %s  %s  %s"
                    % (idx, att, state, human_ms(res["total"]), dim(brief[:60]))
                )
        sc.line()
        pairs = []
        if not ok and attempt <= len(COOLDOWNS):
            pairs.append(("t", "retry after %ds" % COOLDOWNS[attempt - 1]))
        pairs += [("enter", "re-run from scratch"), ("esc", "back to list"), ("c", "copy reply"), ("ctrl-c", "quit")]
        hint_bar(sc, pairs)
        if self.status:
            sc.line(dim("  " + _scrub(self.status)))
        sc.flush()

    def member_hint(self, member):
        if "/" not in member:
            return ""
        prefix = member.split("/", 1)[0]
        conns = self.conn_health.get(prefix)
        if not conns:
            return ""
        bits = ["%s=%s" % (n, s) for n, s in conns]
        return dim("   [" + ", ".join(bits) + "]")

    # -- interaction --------------------------------------------------------
    def run_once(self, tty_fd, model, attempt, history, render_fn=None):
        """Run one streaming request in a thread while drawing live progress.

        Returns the result dict, or None when the user cancelled (esc).
        """
        cancel = threading.Event()
        cancel_ref = {"lock": threading.Lock(), "resp": None, "aborted": False}
        state = {}
        box = {}

        def worker():
            try:
                box["res"] = run_test(model, self.key, cancel=cancel, state=state, cancel_ref=cancel_ref)
            except Exception as exc:
                prof = current_profile()
                box["res"] = {
                    "model": model,
                    "mode": prof["name"],
                    "timeout": prof["timeout"],
                    "max_tokens": prof["max_tokens"],
                    "ok": False,
                    "http": None,
                    "ttft": None,
                    "total": 0.0,
                    "content": "",
                    "models": [],
                    "usage": {},
                    "error": _scrub("%s: %s" % (type(exc).__name__, exc)),
                    "cancelled": False,
                    "embedded_error": "",
                    "incomplete_reason": "",
                    "raw_bytes": 0,
                }

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        started = time.time()
        spinner = "-\\|/"
        tick = 0
        draw = render_fn or (
            lambda m, spin, elapsed, att, st, hist: self.render_pending(
                m, spin, elapsed, att, st, hist
            )
        )
        while thread.is_alive():
            if tty_fd is not None:
                ready, _, _ = select.select([tty_fd], [], [], 0.08)
                if ready:
                    key = read_key(tty_fd)
                    if key == "quit":
                        cancel.set()
                        _abort_response(cancel_ref)
                        thread.join(0.5)
                        raise KeyboardInterrupt
                    if key == "esc":
                        cancel.set()
                        _abort_response(cancel_ref)
                        thread.join(0.5)
                        return None
            else:
                time.sleep(0.08)
            tick += 1
            try:
                draw(model, spinner[tick % 4], time.time() - started, attempt, state, history)
            except Exception as exc:  # never let a drawing bug kill the test
                self.status = "render error: %s" % exc
        return box.get("res")

    def countdown(self, tty_fd, model, cooldown, attempt, history, last):
        """Live cooldown with a progress bar. True = go ahead with the retry."""
        started = time.time()
        while True:
            left = cooldown - (time.time() - started)
            self.render_countdown(model, cooldown, max(0.0, left), attempt, history, last)
            if left <= 0:
                return True
            ready, _, _ = select.select([tty_fd], [], [], 0.1)
            if ready:
                key = read_key(tty_fd)
                if key == "quit":
                    raise KeyboardInterrupt
                if key == "s":
                    return True
                if key == "esc":
                    return False

    def run_flow(self, tty_fd, model, note=None):
        self.note = note or ""
        self.status = ""
        attempt = 1
        history = []
        while True:
            result = self.run_once(tty_fd, model, attempt, history)
            if result is None:
                self.status = "cancelled"
                return
            history.append((attempt, result))
            self.last_result = result
            self.last_model = model
            log_event(
                {
                    "kind": "single",
                    "model": model,
                    "note": self.note,
                    "ok": result["ok"],
                    "http": result["http"],
                    "ttft": result["ttft"],
                    "total": result["total"],
                    "chars": len(result.get("content") or ""),
                    "models": result.get("models") or [],
                    "mode": result.get("mode", ""),
                    "diagnosis": "" if result["ok"] else diagnose(result)[0],
                }
            )
            self.screen.refresh_size()
            self.render_result(result, attempt, history)
            while True:
                if tty_fd is None:
                    return
                key = read_key(tty_fd)
                self.screen.refresh_size()
                if key == "quit":
                    raise KeyboardInterrupt
                if key == "c":
                    copied = copy_to_clipboard(_scrub(result["content"] or result["error"]))
                    self.status = "reply copied to clipboard" if copied else "clipboard copy failed (no clipboard tool available)"
                    self.render_result(result, attempt, history)
                    continue
                if key in ("esc", "q"):
                    self.status = ""
                    return
                if key == "enter":
                    self.status = ""
                    attempt, history = 1, []
                    break
                if key == "t" and (not result["ok"]) and attempt <= len(COOLDOWNS):
                    proceed = self.countdown(
                        tty_fd, model, COOLDOWNS[attempt - 1], attempt, history, result
                    )
                    if proceed:
                        self.status = ""
                        attempt += 1
                        break
                    self.screen.refresh_size()
                    self.render_result(result, attempt, history)
                    continue
                self.render_result(result, attempt, history)

    # -- member picker -------------------------------------------------------
    def render_member_picker(self, combo, idx):
        sc = self.screen
        self.header()
        mem = self.members.get(combo) or []
        sc.box_top("members of %s" % combo)
        sc.box_line("  pick one member and test it directly (no combo fallback)")
        sc.box_line(dim("  mode %s   %s" % (current_profile()["name"], current_profile()["summary"])))
        sc.box_bottom()
        sc.line()
        if not mem:
            sc.line(c("  no members known for this combo", "yellow"))
        else:
            height = max(6, min(self.visible_rows(), 18))
            start = max(0, min(idx - height // 2, len(mem) - height)) if len(mem) > height else 0
            for pos in range(start, min(len(mem), start + height)):
                row = "  %2d  %-30s%s" % (pos + 1, mem[pos], self.member_hint(mem[pos]))
                if pos == idx:
                    sc.line(HL + BOLD + fit(row, sc.width) + RESET)
                else:
                    sc.line(fit(row, sc.width))
        sc.line()
        hint_bar(sc, [("up/down", "move"), ("enter", "test this member"), ("a", "test all members"), ("esc", "back")])
        if self.status:
            sc.line(dim("  " + _scrub(self.status)))
        sc.flush()

    def pick_member(self, tty_fd, combo):
        mem = self.members.get(combo) or []
        idx = 0
        while True:
            self.screen.refresh_size()
            self.render_member_picker(combo, idx)
            key = read_key(tty_fd)
            if key == "quit":
                raise KeyboardInterrupt
            if key in ("esc", "q"):
                self.status = ""
                return None
            if key in ("up", "left"):
                idx = max(0, idx - 1)
            elif key in ("down", "right"):
                idx = min(max(0, len(mem) - 1), idx + 1)
            elif key == "home":
                idx = 0
            elif key == "end":
                idx = max(0, len(mem) - 1)
            elif key == "a":
                if mem:
                    return ("all", None)
                self.status = "no members known"
            elif key == "enter":
                if mem:
                    return ("test", mem[idx])

    # -- batch: every member, or one target repeated -------------------------
    def batch_summary(self, jobs, results):
        prof = current_profile()
        ok = sum(1 for r in results if r and r["ok"])
        bad = sum(1 for r in results if r and not r["ok"])
        not_run = len(jobs) - ok - bad
        header_stats = "%d job(s) | %d pass | %d fail" % (len(jobs), ok, bad)
        if not_run:
            header_stats += " | %d not run" % not_run
        lines = [
            "9router combo tester - batch",
            "mode %s (%s) | %s" % (prof["name"], prof["summary"], header_stats),
        ]
        for i, ((model, rep, tot), res) in enumerate(zip(jobs, results), start=1):
            tag = "run %d/%d " % (rep, tot) if tot > 1 else ""
            if res is None:
                lines.append("%d. %s%s: not run" % (i, tag, model))
                continue
            state = "PASS" if res["ok"] else "FAIL"
            note = "" if res["ok"] else "  " + diagnose(res)[0]
            lines.append(
                "%d. %s%s: %s http=%s ttft=%s total=%s%s"
                % (i, tag, model, state, res["http"] if res["http"] is not None else "-", human_ms(res["ttft"]), human_ms(res["total"]), note)
            )
        return "\n".join(lines)

    def render_batch(self, title, jobs, results, current, spin, elapsed, state, done=False, scroll=0):
        sc = self.screen
        self.header()
        prof = current_profile()
        ok = sum(1 for r in results if r and r["ok"])
        bad = sum(1 for r in results if r and not r["ok"])
        sc.box_top("batch - %s" % title)
        running = "running %d of %d" % (current + 1, len(jobs)) if (not done and current < len(jobs)) else "finished"
        sc.box_line(
            "  %s   %d job(s)   pass %d   fail %d   %s"
            % (c("mode " + prof["name"], "cyan"), len(jobs), ok, bad, dim(running))
        )
        sc.box_bottom()
        sc.line()
        model_w = 20 if sc.width < 78 else 32
        note_w = max(8, sc.width - (46 + model_w))
        sc.line(
            dim(
                "  %s  %s %s %s %s %s %s %s"
                % (
                    fit("#", 2),
                    fit("MODEL", model_w),
                    fit("RUN", 5),
                    fit("STATUS", 7),
                    fit("HTTP", 4),
                    fit("TTFT", 7),
                    fit("TOTAL", 7),
                    "NOTE",
                )
            )
        )
        sc.rule("-")
        height = max(6, self.visible_rows() - 2)
        if done:
            start = max(0, min(scroll, max(0, len(jobs) - height)))
        elif len(jobs) > height:
            start = max(0, min(current - height // 2, len(jobs) - height))
        else:
            start = 0
        end = min(len(jobs), start + height)
        if start > 0:
            sc.line(dim("  ... %d earlier row(s) above" % start))
        for i in range(start, end):
            model, rep, tot = jobs[i]
            res = results[i]
            run_col = ("%d/%d" % (rep, tot)) if tot > 1 else "-"
            if res is not None:
                st = c("PASS", "green") if res["ok"] else c("FAIL", "red")
                if res["ok"]:
                    note = _scrub((res["content"] or "").strip()).replace("\r", " ").replace("\n", " ")[:note_w]
                else:
                    note = _scrub(diagnose(res)[0]).replace("\r", " ").replace("\n", " ")[:note_w]
                row = "  %2d  %s %s %s %s %s %s %s" % (
                    i + 1,
                    fit(model, model_w),
                    fit(run_col, 5),
                    fit(st, 7),
                    fit(str(res["http"] or "-"), 4),
                    fit(human_ms(res["ttft"]), 7),
                    fit(human_ms(res["total"]), 7),
                    dim(note),
                )
            elif i == current and not done:
                row = "  %2d  %s %s %s %s %s %s " % (
                    i + 1,
                    fit(model, model_w),
                    fit(run_col, 5),
                    fit(c(spin + " RUN", "cyan"), 7),
                    fit("-", 4),
                    fit("-", 7),
                    fit(human_ms(elapsed), 7),
                )
            else:
                row = dim("  %2d  %s %s %s" % (i + 1, fit(model, model_w), fit(run_col, 5), fit("waiting", 7)))
            if i == current and not done and res is None:
                sc.line(HL + BOLD + fit(row, sc.width) + RESET)
            else:
                sc.line(fit(row, sc.width))
        if end < len(jobs):
            sc.line(dim("  ... %d more row(s) below" % (len(jobs) - end)))
        sc.rule()
        if not done and current < len(jobs):
            model = jobs[current][0]
            sc.line(
                "  running   %s   elapsed %s   ttft %s   received %s bytes"
                % (
                    bold(model),
                    human_ms(elapsed),
                    human_ms(state.get("ttft")),
                    state.get("bytes", 0),
                )
            )
            answered = state.get("models") or []
            if answered:
                sc.line("  answered  " + c(", ".join(answered), "magenta"))
            content = _scrub((state.get("content") or "").strip())
            if content:
                for line in wrap(content[-300:], sc.width - 8)[-3:]:
                    sc.line("    " + line)
        else:
            sc.line("  " + dim("pass %d / fail %d of %d job(s)" % (ok, bad, len(jobs))))
        sc.line()
        if done:
            pairs = [("enter", "rerun all"), ("t", "retest failed only"), ("c", "copy summary")]
            if len(jobs) > height:
                pairs.append(("up/down", "scroll"))
            pairs.append(("esc", "back to list"))
            hint_bar(sc, pairs)
        else:
            hint_bar(sc, [("esc", "cancel the batch (also cancels the running request)")])
        if self.status:
            sc.line(dim("  " + _scrub(self.status)))
        sc.flush()

    def run_batch(self, tty_fd, members, title, repeats=1):
        members = [m for m in members if m]
        self.last_batch_cancelled = False
        if not members:
            self.status = "nothing to test - member list is empty"
            return None, None
        self.note = ""
        jobs = [(m, r + 1, repeats) for m in members for r in range(repeats)]
        results = [None] * len(jobs)
        self.status = ""
        scroll = 0
        while True:
            aborted = False
            for idx, (model, rep, tot) in enumerate(jobs):
                if results[idx] is not None:
                    continue

                def render_fn(m, spin, elapsed, attempt, state, history, i=idx):
                    self.screen.refresh_size()
                    self.render_batch(title, jobs, results, i, spin, elapsed, state, done=False)

                res = self.run_once(tty_fd, model, 1, None, render_fn=render_fn)
                if res is None:
                    aborted = True
                    break
                results[idx] = res
                self.last_result = res
                self.last_model = model
                log_event(
                    {
                        "kind": "batch",
                        "title": title,
                        "model": model,
                        "run": "%d/%d" % (rep, tot) if tot > 1 else "",
                        "ok": res["ok"],
                        "http": res["http"],
                        "ttft": res["ttft"],
                        "total": res["total"],
                        "chars": len(res.get("content") or ""),
                        "models": res.get("models") or [],
                        "mode": res.get("mode", ""),
                        "diagnosis": "" if res["ok"] else diagnose(res)[0],
                    }
                )
            if aborted:
                done_n = sum(1 for r in results if r is not None)
                self.last_batch_cancelled = True
                self.status = "batch cancelled (%d/%d completed)" % (done_n, len(jobs))
                return (jobs, results) if done_n else (None, None)
            scroll = 0
            while True:
                self.screen.refresh_size()
                height = max(6, self.visible_rows() - 2)
                max_scroll = max(0, len(jobs) - height)
                scroll = max(0, min(scroll, max_scroll))
                self.render_batch(title, jobs, results, len(jobs), "-", 0.0, {}, done=True, scroll=scroll)
                key = read_key(tty_fd)
                if key == "quit":
                    raise KeyboardInterrupt
                if key in ("up", "left"):
                    scroll = max(0, scroll - 1)
                    continue
                if key in ("down", "right"):
                    scroll = min(max_scroll, scroll + 1)
                    continue
                if key == "pgup":
                    scroll = max(0, scroll - height)
                    continue
                if key == "pgdown":
                    scroll = min(max_scroll, scroll + height)
                    continue
                if key == "home":
                    scroll = 0
                    continue
                if key == "end":
                    scroll = max_scroll
                    continue
                if key in ("esc", "q"):
                    self.status = "batch finished"
                    return jobs, results
                if key == "enter":
                    self.status = ""
                    results = [None] * len(jobs)
                    scroll = 0
                    break
                if key == "t":
                    failed_idx = [i for i, r in enumerate(results) if r and not r["ok"]]
                    if not failed_idx:
                        self.status = "nothing failed - enter reruns all, esc leaves"
                        continue
                    self.status = ""
                    for i in failed_idx:
                        results[i] = None
                    scroll = 0
                    break
                if key == "c":
                    copied = copy_to_clipboard(_scrub(self.batch_summary(jobs, results)))
                    self.status = "batch summary copied to clipboard" if copied else "clipboard copy failed (no clipboard tool available)"
                    continue

    # -- providers section ---------------------------------------------------
    def provider_list(self):
        return [self.providers[k] for k in sorted(self.providers, key=lambda s: s.lower())]

    def _active_new_candidates(self, prefix, info=None):
        """Return catalog 'new' candidates not yet present in current /v1/models."""
        cat = self.provider_catalogs.get(prefix) or {}
        if info is None:
            info = self.providers.get(prefix) or {}
        aliases = effective_alias_map()
        srv_bare = {_bare_model_id(prefix, m, aliases) for m in (info.get("models") or [])}
        return [x for x in (cat.get("new") or []) if x.get("id") and x["id"] not in srv_bare]

    def _prune_catalog_new(self, prefix, model_ids=None):
        cat = self.provider_catalogs.get(prefix)
        if not isinstance(cat, dict):
            return
        info = self.providers.get(prefix) or {}
        aliases = effective_alias_map()
        drop = {_bare_model_id(prefix, m, aliases) for m in (info.get("models") or [])}
        if model_ids:
            drop.update(_bare_model_id(prefix, m, aliases) for m in model_ids if m)
        cat["new"] = [x for x in (cat.get("new") or []) if x.get("id") not in drop]

    def provider_models(self, info):
        """[(full model id, origin)]: 'srv' = 9Router /v1/models, 'known' = lock/default only,
        'new' = listed by the provider's server but not in 9Router yet."""
        prefix = info.get("prefix") or ""
        if not prefix:
            return []
        aliases = effective_alias_map()
        rows = [(mid, "srv") for mid in (info.get("models") or [])]
        seen = {_bare_model_id(prefix, mid, aliases) for mid, _ in rows}
        known = set()
        for conn in info.get("connections") or []:
            for lock in conn.get("all_locks") or conn.get("locks") or []:
                known.add(_full_model_id(prefix, lock, aliases))
            if conn.get("defaultModel"):
                known.add(_full_model_id(prefix, conn["defaultModel"], aliases))
        for mid in sorted(known):
            bare = _bare_model_id(prefix, mid, aliases)
            if bare not in seen:
                rows.append((mid, "known"))
                seen.add(bare)
        for cand in self._active_new_candidates(prefix, info):
            bare = cand.get("id") or ""
            if bare and bare not in seen:
                rows.append((_full_model_id(prefix, bare, aliases), "new"))
                seen.add(bare)
        return rows

    def render_providers(self, idx):
        sc = self.screen
        self.header()
        rows = self.provider_list()
        sc.box_top("providers - %d (9Router /v1/models + SQLite)" % len(rows))
        sc.box_line("  one row per provider prefix; CONN = connections, MODELS = ids in /v1/models")
        sc.box_bottom()
        sc.line()
        sc.line(dim("   %-12s %-4s %-22s %-6s %s" % ("PREFIX", "CONN", "STATUS", "MODELS", "BASE / NODE")))
        sc.rule("-")
        height = max(6, min(self.visible_rows(), 20))
        start = 0
        if len(rows) > height:
            start = max(0, min(idx - height // 2, len(rows) - height))
        for i in range(start, min(len(rows), start + height)):
            info = rows[i]
            base = info.get("baseUrl") or info.get("nodeName") or ("(builtin)" if info["connections"] else "-")
            row = "  %2d %-12s %-4d %-22s %-6d %s" % (
                i + 1,
                info["prefix"][:12],
                len(info["connections"]),
                str(info.get("status", "unknown"))[:22],
                len(info.get("models") or []),
                base[: max(10, sc.width - 64)],
            )
            if i == idx:
                sc.line(HL + BOLD + fit(row, sc.width) + RESET)
            else:
                sc.line(fit(row, sc.width))
        if not rows:
            sc.line(c("  no providers found (is 9Router reachable?)", "yellow"))
        sc.line()
        hint_bar(sc, [("up/down", "move"), ("enter", "open provider"), ("r", "reload"), ("esc", "back to combos")])
        if self.status:
            sc.line(dim("  " + _scrub(self.status)))
        sc.flush()

    def loop_providers(self, tty_fd):
        rows = self.provider_list()
        if not rows:
            self.status = "no providers loaded"
            return
        idx = max(0, min(self.prov_index, len(rows) - 1))
        while True:
            self.screen.refresh_size()
            self.render_providers(idx)
            key = read_key(tty_fd)
            if key == "quit":
                raise KeyboardInterrupt
            if key in ("esc", "q"):
                return
            if key in ("up", "left"):
                idx = max(0, idx - 1)
            elif key in ("down", "right"):
                if rows:
                    idx = min(len(rows) - 1, idx + 1)
            elif key == "home":
                idx = 0
            elif key == "end":
                idx = max(0, len(rows) - 1)
            elif key in ("r", "refresh"):
                invalidate_catalog_cache()
                _invalidate_secret_cache()
                try:
                    self.providers = fetch_providers(self.key)
                    self.status = "%d providers loaded" % len(self.providers)
                except Exception:
                    self.status = "reload failed"
                rows = self.provider_list()
                idx = max(0, min(idx, max(0, len(rows) - 1)))
            elif key == "enter":
                if not rows:
                    self.status = "no providers loaded"
                    continue
                self.prov_index = idx
                self.loop_provider_detail(tty_fd, rows[idx]["prefix"])
                rows = self.provider_list()
                idx = max(0, min(self.prov_index, max(0, len(rows) - 1)))

    def render_provider_detail(self, prefix, idx, models):
        sc = self.screen
        self.header()
        info = self.providers.get(prefix) or {}
        sc.box_top("provider %s" % prefix)
        sc.box_line(
            "  node %s   apiType %s   base %s"
            % (
                info.get("nodeName") or "-",
                info.get("apiType") or "-",
                info.get("baseUrl") or "-",
            )
        )
        sc.box_line(
            "  status %s   active %s   models %d   known-only %d   new %d"
            % (
                info.get("status", "unknown"),
                "yes" if info.get("active") else "no",
                len(info.get("models") or []),
                sum(1 for _, origin in models if origin == "known"),
                sum(1 for _, origin in models if origin == "new"),
            )
        )
        sc.box_bottom()
        sc.line()
        if not info.get("connections"):
            sc.line(dim("  no connection rows in SQLite for this prefix (models came from /v1/models only)"))
        for conn in info.get("connections") or []:
            sc.line(
                "  conn  %s  active=%s  status=%s  http=%s  backoff=%s"
                % (
                    conn["name"],
                    "y" if conn["active"] else "n",
                    conn["status"],
                    conn["errorCode"] or "-",
                    conn["backoffLevel"],
                )
            )
            if conn["lastError"]:
                sc.line(dim("        error: " + _scrub(conn["lastError"])[: sc.width - 22]))
            if conn["locks"]:
                sc.line(dim("        locks: " + ", ".join(conn["locks"])[: sc.width - 22]))
            if conn["rateLimitedUntil"] not in ("", "None"):
                rl_note = "" if conn.get("rateLimitedActive", True) else " (expired)"
                sc.line(dim("        rate limited until " + conn["rateLimitedUntil"] + rl_note))
        probe = self.provider_probes.get(prefix)
        if probe:
            sc.line(
                "  catalog probe  http %s  ids %s  %s"
                % (probe.get("http"), probe.get("count"), human_ms(probe.get("sec")))
            )
            per = probe.get("per_conn") or []
            if len(per) > 1:
                summary = ", ".join(
                    "%s %s/%s" % (p.get("name") or "?", p.get("http"), p.get("count")) for p in per
                )
                sc.line("        per conn: " + summary[: sc.width - 20])
            if probe.get("error"):
                sc.line(c("        " + _scrub(probe["error"])[: sc.width - 14], "yellow"))
            else:
                srv = sorted(_bare_model_id(prefix, m) for m in (info.get("models") or []))
                up = sorted(_bare_model_id(prefix, i) for i in (probe.get("ids") or []))
                extra = [i for i in up if i not in srv]
                missing = [i for i in srv if i not in up]
                if extra:
                    sc.line("        upstream-only (new): " + ", ".join(extra[:8])[: sc.width - 32])
                if missing:
                    sc.line("        in 9Router but not upstream: " + ", ".join(missing[:8])[: sc.width - 34])
        cat = self.provider_catalogs.get(prefix)
        if cat:
            active_new = self._active_new_candidates(prefix, info)
            bits = ", ".join(
                "%s %d%s" % (s.get("name"), s.get("count", 0), " ERR" if s.get("error") else "")
                for s in cat.get("sources") or []
            )
            sc.line("  server catalog  %s   new: %d" % (bits, len(active_new)))
            for cand in active_new[:6]:
                line = "        + %s  [%s%s]" % (
                    cand.get("id"),
                    ",".join(cand.get("sources") or []),
                    ", disabled" if cand.get("disabled") else "",
                )
                sc.line(dim(line[: max(0, sc.width - 4)]))
            for src in cat.get("sources") or []:
                if src.get("error"):
                    err_line = "        %s error: %s" % (src.get("name"), _scrub(src.get("error") or ""))
                    sc.line(c(err_line[: max(0, sc.width - 8)], "yellow"))
        direct = self.provider_direct.get(prefix)
        if direct:
            sc.line(
                "  direct probe   %s  http %s  %s  %s"
                % (
                    direct.get("model"),
                    direct.get("http"),
                    "PASS" if direct.get("ok") else "FAIL",
                    diagnose(direct)[0],
                )
            )
        sc.rule()
        if not models:
            sc.line(c("  this provider lists no models and has no known ids", "yellow"))
        height = max(4, min(self.visible_rows() - 6, 18))
        start = 0
        if len(models) > height:
            start = max(0, min(idx - height // 2, len(models) - height))
        sc.line(dim("   #   %-36s %-6s" % ("MODEL", "ORIGIN")))
        for i in range(start, min(len(models), start + height)):
            mid, origin = models[i]
            row = "  %2d  %-36s %-6s" % (i + 1, mid[:36], origin)
            if i == idx:
                sc.line(HL + BOLD + fit(row, sc.width) + RESET)
            elif origin == "new":
                sc.line(fit(c(row, "yellow"), sc.width))
            else:
                sc.line(fit(row, sc.width))
        sc.line()
        hint_bar(
            sc,
            [
                ("enter", "test"),
                ("a", "all"),
                ("c", "server catalog"),
                ("+", "add selected"),
                ("b", "add live new"),
                ("d", "direct"),
                ("e", "report"),
                ("h", "refresh"),
                ("esc", "back"),
            ],
        )
        if self.status:
            sc.line(dim("  " + self.status))
        sc.flush()

    def export_provider_report(self, prefix):
        info = self.providers.get(prefix) or {}
        if not info:
            return ""
        jobs, results = self.provider_results.get(prefix, (None, None))
        text = build_provider_report(
            info,
            self.provider_catalogs.get(prefix) or self.provider_probes.get(prefix),
            self.provider_direct.get(prefix),
            jobs,
            results,
        )
        self.report_path = save_provider_report(text, prefix)
        return self.report_path

    def ask_confirm(self, tty_fd, question):
        """Draw a y/N question under the current screen and wait for an answer.

        Returns True only for an explicit 'y'. 'n', Esc and ctrl-c cancel.
        """
        sc = self.screen
        sc.line(c("  " + question + "  [y = approve, n = cancel]", "yellow"))
        sc.flush()
        while True:
            key = read_key(tty_fd)
            low = key.lower() if isinstance(key, str) else ""
            if low == "y":
                return True
            if low in ("n", "esc", "quit", "q", "enter"):
                return False

    def loop_provider_detail(self, tty_fd, prefix):
        idx = 0
        while True:
            info = self.providers.get(prefix)
            if not info:
                self.status = "provider %s is no longer available" % prefix
                return
            models = self.provider_models(info)
            idx = max(0, min(idx, max(0, len(models) - 1)))
            self.screen.refresh_size()
            self.render_provider_detail(prefix, idx, models)
            key = read_key(tty_fd)
            if key == "quit":
                raise KeyboardInterrupt
            if key in ("esc", "q"):
                return
            if key in ("up", "left"):
                idx = max(0, idx - 1)
            elif key in ("down", "right"):
                idx = min(max(0, len(models) - 1), idx + 1)
            elif key == "home":
                idx = 0
            elif key == "end":
                idx = max(0, len(models) - 1)
            elif key in ("h", "refresh", "r"):
                invalidate_catalog_cache()
                _invalidate_secret_cache()
                try:
                    self.providers = fetch_providers(self.key)
                    self.status = "refreshed %s" % prefix
                except Exception:
                    self.status = "refresh failed"
            elif key == "c":
                self.status = "fetching server model list for %s ..." % prefix
                self.render_provider_detail(prefix, idx, models)
                try:
                    cat = fetch_provider_catalog(info)
                except Exception as exc:
                    self.status = _scrub("catalog fetch failed: %s" % exc)[: self.screen.width - 6]
                    continue
                self.provider_catalogs[prefix] = cat
                self.status = "server catalog: %s   new candidates: %d" % (
                    ", ".join("%s %d" % (s["name"], s["count"]) for s in cat.get("sources") or []),
                    len(cat.get("new") or []),
                )
            elif key in ("+", "="):
                if not models:
                    self.status = "no model selected"
                    continue
                mid, origin = models[idx]
                if origin == "srv":
                    self.status = "%s is already in the 9Router list" % mid
                    continue
                if origin != "new":
                    self.status = (
                        "%s is lock/default-only, not offered by the server catalog - nothing added"
                        % mid
                    )
                    continue
                cat = self.provider_catalogs.get(prefix) or {}
                bare = _bare_model_id(prefix, mid)
                meta = next((x for x in (cat.get("new") or []) if x.get("id") == bare), None)
                how = "enable disabled model" if (meta or {}).get("disabled") else "register custom model"
                self.render_provider_detail(prefix, idx, models)
                if not self.ask_confirm(tty_fd, "Add %s to 9Router provider %s list (%s)?" % (mid, prefix, how)):
                    self.status = "cancelled - nothing changed"
                    continue
                self.status = "adding %s ..." % mid
                self.render_provider_detail(prefix, idx, models)
                try:
                    res = add_model_to_provider(prefix, mid, (meta or {}).get("name"))
                except Exception as exc:
                    res = {"ok": False, "action": "error", "detail": _scrub(str(exc))}
                try:
                    self.providers = fetch_providers(self.key)
                except Exception:
                    pass
                if res.get("ok"):
                    self._prune_catalog_new(prefix, [mid])
                self.status = ("add %s: %s (%s) %s" % (
                    "OK" if res["ok"] else "FAILED", mid, res["action"], res["detail"] or "added + verified in /v1/models"
                ))[: self.screen.width - 6]
            elif key == "b":
                all_new = self._active_new_candidates(prefix, info)
                todo = [x for x in all_new if "live" in (x.get("sources") or [])]
                if not todo:
                    if all_new:
                        self.status = "0 live-server candidates (%d catalog/direct-only) - use + per model" % len(all_new)
                    else:
                        self.status = "no live-server candidates - press c to refresh, then + for one model"
                    continue
                self.render_provider_detail(prefix, idx, models)
                names = ", ".join(x["id"] for x in todo[:5]) + (" ..." if len(todo) > 5 else "")
                if not self.ask_confirm(tty_fd, "Add %d new models to 9Router provider %s? (%s)" % (len(todo), prefix, names)):
                    self.status = "cancelled - nothing changed"
                    continue
                added = 0
                already = 0
                failed = []
                succeeded_ids = []
                for pos, cand in enumerate(todo, start=1):
                    self.status = "adding %s (%d/%d) ..." % (cand["id"], pos, len(todo))
                    self.render_provider_detail(prefix, idx, models)
                    try:
                        res = add_model_to_provider(prefix, cand["id"], cand.get("name"))
                        if res["ok"]:
                            succeeded_ids.append(cand["id"])
                            if res.get("action") == "already":
                                already += 1
                            else:
                                added += 1
                        else:
                            failed.append("%s: %s" % (cand["id"], res.get("detail") or res.get("action") or "failed"))
                    except Exception as exc:
                        failed.append("%s: %s" % (cand["id"], _scrub(str(exc))))
                try:
                    self.providers = fetch_providers(self.key)
                except Exception:
                    pass
                if succeeded_ids:
                    self._prune_catalog_new(prefix, succeeded_ids)
                msg = "added %d/%d new models to %s" % (added, len(todo), prefix)
                if already:
                    msg += " (%d already listed)" % already
                if failed:
                    msg += " | %d failed: %s" % (len(failed), failed[0])
                self.status = _scrub(msg)[: self.screen.width - 6]
            elif key == "d":
                if not models:
                    self.status = "no model to probe directly"
                    continue
                mid = models[idx][0]
                self.status = "direct upstream probe %s ..." % mid
                self.render_provider_detail(prefix, idx, models)
                try:
                    res = upstream_direct_probe(info, mid)
                except Exception as exc:
                    self.status = _scrub("direct probe failed: %s" % exc)[: self.screen.width - 6]
                    continue
                self.provider_direct[prefix] = res
                self.last_result = res
                self.last_model = mid
                log_event(
                    {
                        "kind": "provider-direct",
                        "prefix": prefix,
                        "model": mid,
                        "ok": res["ok"],
                        "http": res["http"],
                        "total": res["total"],
                        "chars": len(res.get("content") or ""),
                        "diagnosis": "" if res["ok"] else diagnose(res)[0],
                    }
                )
                self.status = "direct probe %s: %s  %s" % (
                    mid,
                    "PASS" if res["ok"] else "FAIL",
                    diagnose(res)[0],
                )
            elif key == "e":
                path = self.export_provider_report(prefix)
                self.status = "report saved: %s" % (pretty_path(path) if path else "(failed)")
            elif key == "enter":
                if models:
                    self.start_target(tty_fd, models[idx][0], "provider %s model (direct call, no combo)" % prefix)
            elif key == "a":
                mids = [m for m, origin in models if origin != "new"]
                if not mids:
                    self.status = "provider has no registered models to test"
                    continue
                jobs, results = self.run_batch(tty_fd, mids, "all models of provider %s" % prefix)
                if jobs is not None:
                    self.provider_results[prefix] = (jobs, results)
                    if not self.last_batch_cancelled:
                        path = self.export_provider_report(prefix)
                        self.status = "report saved: %s" % (pretty_path(path) if path else "(failed)")
                    else:
                        done_n = sum(1 for r in results if r is not None)
                        self.status = "batch cancelled (%d/%d completed) - press e to export" % (done_n, len(jobs))

    def start_target(self, tty_fd, model, note=None):
        """Run one target: single interactive flow, or a repeated batch in heavy mode."""
        prof = current_profile()
        if prof["repeats"] > 1:
            self.run_batch(
                tty_fd,
                [model],
                "%s%s" % (model, (" (" + note + ")") if note else ""),
                repeats=prof["repeats"],
            )
        else:
            self.run_flow(tty_fd, model, note=note)

    def render_attempt_history(self, history):
        if not history:
            return
        sc = self.screen
        sc.line(dim("  earlier attempts"))
        for idx, (att, res) in enumerate(history, start=1):
            state = c("PASS", "green") if res["ok"] else c("FAIL", "red")
            brief = _scrub(res["error"] or res["content"].strip()[:60] or "-")
            sc.line(
                "    %d  attempt %d  %s  %s  %s"
                % (idx, att, state, human_ms(res["total"]), dim(brief[:64]))
            )

    def render_pending(self, model, spin, elapsed, attempt=1, state=None, history=None):
        sc = self.screen
        state = state or {}
        self.header()
        sc.box_top("running test")
        sc.box_line(
            "  %s   %s   %s"
            % (spin, bold(model), dim("attempt %d of %d" % (attempt, MAX_ATTEMPTS)))
        )
        sc.box_bottom()
        sc.line()
        phase = state.get("phase", "connecting")
        prof = current_profile()
        prompt = prof["prompt"]
        if len(prompt) > max(30, sc.width - 18):
            prompt = prompt[: max(27, sc.width - 21)] + "..."
        sc.line("  mode       %s   %s" % (c(prof["name"], "cyan"), dim(prof["summary"])))
        sc.line("  prompt     %s" % prompt)
        sc.line("  elapsed    %s        timeout  %.0f s" % (human_ms(elapsed), prof["timeout"]))
        sc.line(
            "  phase      %s   %s"
            % (c(phase, "cyan"), dim("received %s bytes" % state.get("bytes", 0)))
        )
        ttft = state.get("ttft")
        if ttft is not None:
            sc.line("  ttft       %s" % human_ms(ttft))
        models = state.get("models") or []
        if models:
            sc.line("  answered   " + c(", ".join(models), "magenta"))
        content = _scrub((state.get("content") or "").strip())
        if content:
            tail = wrap(content[-400:], sc.width - 8)[-3:]
            sc.line(dim("  live reply"))
            for line in tail:
                sc.line("    " + line)
        mem = self.members.get(model) or []
        if mem:
            sc.line()
            sc.line(dim("  members    " + ", ".join(mem)))
        if history:
            sc.line()
            self.render_attempt_history(history)
        sc.line()
        hint_bar(sc, [("esc", "cancel the wait and keep the list")])
        sc.flush()

    def render_countdown(self, model, cooldown, left, attempt, history, last):
        sc = self.screen
        self.header()
        sc.box_top("cooldown before retry")
        sc.box_line(
            "  %s   %s"
            % (bold(model), dim("next: attempt %d of %d" % (attempt + 1, MAX_ATTEMPTS)))
        )
        sc.box_bottom()
        sc.line()
        frac = 1.0 - (left / cooldown if cooldown else 0.0)
        bar_width = max(20, min(48, sc.width - 34))
        filled = int(max(0.0, min(1.0, frac)) * bar_width)
        bar = c("#" * filled, "yellow") + dim("." * (bar_width - filled))
        sc.line("  [%s]  %s" % (bar, bold("%4.1fs / %3ds" % (left, int(cooldown)))))
        sc.line()
        sc.line("  reason     %s" % c(_scrub(last["error"] or "no reply")[:120], "yellow"))
        if last.get("http"):
            sc.line(dim("  http       %s" % last["http"]))
        if history:
            sc.line()
            self.render_attempt_history(history)
        sc.line()
        sc.line(
            "  " + bold(c("waiting %ds" % int(cooldown), "yellow"))
            + c(" before attempt %d ..." % (attempt + 1), "grey")
        )
        hint_bar(sc, [("s", "start immediately"), ("esc", "cancel")])
        sc.flush()

    def loop(self):
        global ACTIVE_MODE
        self.reload()
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        prev_sigterm = signal.getsignal(signal.SIGTERM)
        prev_sighup = signal.getsignal(signal.SIGHUP) if hasattr(signal, "SIGHUP") else None

        def _handle_term(signum, frame):
            raise KeyboardInterrupt

        signal.signal(signal.SIGTERM, _handle_term)
        if hasattr(signal, "SIGHUP"):
            signal.signal(signal.SIGHUP, _handle_term)
        try:
            tty.setcbreak(fd)
            sys.stdout.write(ESC + "?25l")
            while True:
                self.screen.refresh_size()
                self.render_list()
                key = read_key(fd)
                if key in ("quit",):
                    break
                if key in ("up", "left"):
                    self.index = max(0, self.index - 1)
                elif key in ("down", "right"):
                    if self.combos:
                        self.index = min(len(self.combos) - 1, self.index + 1)
                elif key == "home":
                    self.index = 0
                elif key == "end":
                    self.index = max(0, len(self.combos) - 1)
                elif key == "pgup":
                    self.index = max(0, self.index - self.visible_rows())
                elif key == "pgdown":
                    self.index = min(max(0, len(self.combos) - 1), self.index + self.visible_rows())
                elif key in ("r", "refresh"):
                    self.reload()
                elif key == "p":
                    self.status = ""
                    self.loop_providers(fd)
                elif key == "l":
                    ACTIVE_MODE = MODE_ORDER[(MODE_ORDER.index(ACTIVE_MODE) + 1) % len(MODE_ORDER)]
                    self.status = "mode: %s" % ACTIVE_MODE
                elif key == "enter":
                    model = self.selected()
                    if model:
                        self.start_target(fd, model, None)
                elif key == "m":
                    model = self.selected()
                    if model:
                        choice = self.pick_member(fd, model)
                        if choice:
                            action, member = choice
                            if action == "test" and member:
                                self.start_target(
                                    fd, member, "direct member of %s (no combo fallback)" % model
                                )
                            elif action == "all":
                                self.run_batch(
                                    fd,
                                    self.members.get(model) or [],
                                    "all members of %s" % model,
                                )
                elif key == "a":
                    model = self.selected()
                    if model:
                        mem = self.members.get(model) or []
                        if mem:
                            self.run_batch(fd, mem, "all members of %s" % model)
                        else:
                            self.status = "member list for %s is empty" % model
        except KeyboardInterrupt:
            pass
        finally:
            signal.signal(signal.SIGTERM, prev_sigterm)
            if hasattr(signal, "SIGHUP") and prev_sighup is not None:
                signal.signal(signal.SIGHUP, prev_sighup)
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
            sys.stdout.write(ESC + "?25h" + RESET)
            sys.stdout.write(ESC + "H" + ESC + "2J")
            sys.stdout.write("bye.\n")
            sys.stdout.flush()


def copy_to_clipboard(text):
    data = (text or "").encode("utf-8")
    candidates = (
        ["pbcopy"],
        ["wl-copy"],
        ["xclip", "-selection", "clipboard"],
        ["xsel", "--clipboard", "--input"],
        ["clip"],
    )
    for cmd in candidates:
        if not shutil.which(cmd[0]):
            continue
        try:
            proc = subprocess.run(
                cmd,
                input=data,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
            if proc.returncode == 0:
                return True
        except Exception:
            continue
    return False


# ----------------------------------------------------------------------------
# entry point
# ----------------------------------------------------------------------------
def main(argv=None):
    parser = argparse.ArgumentParser(description="Test 9Router combos interactively.")
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument("--list", action="store_true", help="print combos and exit")
    mode_group.add_argument("--self-test", metavar="MODEL", help="run one test and print the result")
    mode_group.add_argument("--no-tui", action="store_true", help="force plain output")
    mode_group.add_argument(
        "--test-members",
        metavar="COMBO",
        help="test every member of COMBO directly (no combo fallback) and print a table",
    )
    mode_group.add_argument(
        "--providers", action="store_true", help="list provider prefixes from 9Router and exit"
    )
    mode_group.add_argument(
        "--provider",
        metavar="PREFIX",
        help="inspect one provider: connection health, model list, upstream catalog probe",
    )
    parser.add_argument(
        "--retry",
        action="store_true",
        help="with --self-test: keep retrying on failure (cooldowns %s)" % ",".join(str(x) for x in COOLDOWNS),
    )
    parser.add_argument(
        "--mode",
        choices=MODE_ORDER,
        default="quick",
        help="test profile: quick, long or heavy (default quick)",
    )
    parser.add_argument(
        "--model", metavar="MODEL", help="with --provider: test this model via 9Router (and directly)"
    )
    parser.add_argument(
        "--add-model",
        metavar="MODEL",
        help="with --provider: add a server-listed model to 9Router's provider list (asks for approval)",
    )
    parser.add_argument(
        "--yes", action="store_true", help="with --add-model: approve the write without prompting"
    )
    parser.add_argument(
        "--all", action="store_true", help="with --provider: test every model of that provider"
    )
    args = parser.parse_args(argv)
    global ACTIVE_MODE
    ACTIVE_MODE = args.mode
    if args.add_model and not args.provider:
        print("--add-model needs --provider PREFIX (the provider whose list gets the model)")
        return 2
    if args.model and not args.provider:
        print("--model needs --provider PREFIX")
        return 2
    if args.all and not args.provider:
        print("--all needs --provider PREFIX")
        return 2
    if args.yes and not args.add_model:
        print("--yes needs --add-model MODEL")
        return 2
    if args.retry and not args.self_test:
        print("--retry needs --self-test MODEL")
        return 2
    if args.provider and sum(bool(x) for x in (args.add_model, args.model, args.all)) > 1:
        print("--add-model, --model, and --all cannot be combined")
        return 2

    key, source = load_key()
    if not key:
        looked = "\n".join("  %s" % pretty_path(p) for p in KEY_CANDIDATES)
        print(
            "No API key found. Put the key in one of these files and re-run:\n%s\n  %s"
            % (looked, HERMES_ENV)
        )
        return 2

    if args.list:
        try:
            models = fetch_models(key)
        except Exception as exc:
            print(_scrub("cannot reach %s: %s" % (HOST, exc)))
            return 1
        members, _ = fetch_combo_members()
        combos = sorted(
            [str(m["id"]) for m in models if str(m.get("owned_by", "")).lower() == "combo"]
        )
        print("%d combos on %s" % (len(combos), HOST))
        for name in combos:
            mem = members.get(name) or []
            print("  %-22s %s" % (name, ", ".join(mem) if mem else "-"))
        return 0

    if args.providers:
        try:
            infos = fetch_providers(key)
        except Exception as exc:
            print(_scrub("cannot reach %s: %s" % (HOST, exc)))
            return 1
        print("%d providers on %s" % (len(infos), HOST))
        for prefix in sorted(infos, key=lambda s: s.lower()):
            info = infos[prefix]
            base = info.get("baseUrl") or info.get("nodeName") or (
                "builtin" if info.get("connections") else "-"
            )
            print(
                "  %-12s models=%-3d conn=%-2d status=%-12s %s"
                % (
                    prefix,
                    len(info.get("models") or []),
                    len(info.get("connections") or []),
                    info.get("status", "unknown"),
                    base,
                )
            )
        return 0

    if args.provider:
        try:
            infos = fetch_providers(key)
        except Exception as exc:
            print("cannot reach %s: %s" % (HOST, _scrub(str(exc))))
            return 1
        info = infos.get(args.provider)
        if not info:
            print(
                "no provider with prefix %s; known: %s"
                % (args.provider, ", ".join(sorted(infos, key=lambda s: s.lower())))
            )
            return 1
        print("provider: %s" % info["prefix"])
        print("node    : %s   apiType: %s" % (info.get("nodeName") or "-", info.get("apiType") or "-"))
        print("base    : %s" % (info.get("baseUrl") or "-"))
        print("status  : %s   active: %s" % (info.get("status", "unknown"), "yes" if info.get("active") else "no"))
        for conn in info.get("connections") or []:
            print(
                "  conn  %-22s active=%s status=%s http=%s locks=%d"
                % (
                    conn["name"],
                    "y" if conn["active"] else "n",
                    conn["status"],
                    conn["errorCode"] or "-",
                    len(conn["locks"]),
                )
            )
            if conn["lastError"]:
                print("        error: %s" % _scrub(conn["lastError"])[:180])
            if conn["locks"]:
                print("        locks: %s" % ", ".join(conn["locks"])[:200])
        srv_models = list(info.get("models") or [])
        models = list(srv_models)
        for mid in info.get("stale") or []:
            if mid not in models:
                models.append(mid)
        print("models  : %d  (%d from /v1/models, %d known-only)" % (
            len(models), len(srv_models), len(models) - len(srv_models)))
        for mid in models:
            print("  - %s" % mid)
        catalog = fetch_provider_catalog(info)
        print("server catalog:")
        for src in catalog.get("sources") or []:
            print(
                "  %-8s ids=%-4d %s%s"
                % (
                    src["name"],
                    src["count"],
                    human_ms(src.get("sec")) if src.get("sec") is not None else "-",
                    ("  error: " + _scrub(src.get("error") or "")[:140]) if src.get("error") else "",
                )
            )
            for one in src.get("conns") or []:
                print(
                    "           conn %-22s http=%s models=%s%s"
                    % (
                        one.get("name") or "-",
                        one.get("http"),
                        one.get("count"),
                        ("  error: " + _scrub(one.get("error") or "")[:100]) if one.get("error") else "",
                    )
                )
        new = catalog.get("new") or []
        print("  new not in 9Router: %d" % len(new))
        for cand in new:
            print(
                "    + %-34s %-28s [%s%s]"
                % (
                    cand["id"],
                    (cand.get("name") or "")[:28],
                    ",".join(cand.get("sources") or []),
                    ", disabled" if cand.get("disabled") else "",
                )
            )
        if args.add_model:
            target = _bare_model_id(info["prefix"], args.add_model)
            srv_bare = {_bare_model_id(info["prefix"], m) for m in srv_models}
            known_bare = {_bare_model_id(info["prefix"], m) for m in (info.get("stale") or [])}
            new_ids = {x["id"] for x in new}
            if target in srv_bare:
                print("model %s/%s is already in 9Router /v1/models" % (info["prefix"], target))
                return 0
            if target not in new_ids:
                if target in known_bare:
                    print("model %s is lock/default-only, not offered by the server catalog for %s; aborting" % (target, info["prefix"]))
                else:
                    print("model %s is not listed by the server catalog for %s; aborting" % (target, info["prefix"]))
                return 1
            approved = bool(args.yes)
            if not approved and sys.stdin.isatty():
                try:
                    ans = input("Add %s/%s to 9Router provider list? [y/N] " % (info["prefix"], target))
                except (EOFError, KeyboardInterrupt):
                    print("\ncancelled - nothing changed")
                    return 130
                approved = ans.strip().lower() in ("y", "yes")
            if not approved:
                print("not approved - nothing changed (interactive answer or --yes required)")
                return 1
            meta = next((x for x in new if x["id"] == target), None)
            res = add_model_to_provider(info["prefix"], target, (meta or {}).get("name"))
            print(
                "add    : %s  %s (%s) %s"
                % ("OK" if res["ok"] else "FAILED", target, res["action"], res["detail"] or "verified in /v1/models")
            )
            return 0 if res["ok"] else 1
        direct = None
        jobs = results = None
        if args.model:
            mid = _full_model_id(info["prefix"], args.model)
            prof = current_profile()
            repeats = max(1, int(prof["repeats"]))
            jobs = [(mid, r + 1, repeats) for r in range(repeats)]
            results = []
            fails = 0
            for pos, (_, rep, tot) in enumerate(jobs, start=1):
                res = run_test(mid, key)
                results.append(res)
                label, hint = diagnose(res)
                run_txt = ("run %d/%d " % (rep, tot)) if tot > 1 else ""
                print("test   : %s  %s%s http=%s ttft=%s total=%s chars=%d  %s" % (
                    mid, run_txt, "PASS" if res["ok"] else "FAIL", res["http"] or "-", human_ms(res["ttft"]),
                    human_ms(res["total"]), len(res.get("content") or ""),
                    label if not res["ok"] else _scrub((res.get("content") or "").strip()).replace("\r", " ").replace("\n", " ")[:60]))
                if not res["ok"]:
                    fails += 1
                    if res["error"]:
                        print("         error: %s" % _scrub(res["error"])[:220])
                    if hint:
                        print("         hint : %s" % hint)
                log_event({"kind": "provider-test", "prefix": info["prefix"], "model": mid,
                           "run": "%d/%d" % (rep, tot) if tot > 1 else "",
                           "ok": res["ok"], "http": res["http"], "ttft": res["ttft"], "total": res["total"],
                           "chars": len(res.get("content") or ""), "models": res.get("models") or [],
                           "mode": res.get("mode", ""), "diagnosis": "" if res["ok"] else label})
            direct = upstream_direct_probe(info, mid)
            dlabel, _ = diagnose(direct)
            print("direct : %s  %s http=%s total=%s  %s" % (
                mid, "PASS" if direct["ok"] else "FAIL", direct["http"] or "-",
                human_ms(direct["total"]),
                dlabel if not direct["ok"] else _scrub((direct.get("content") or "").strip()).replace("\r", " ").replace("\n", " ")[:60]))
            if direct["error"]:
                print("         error: %s" % _scrub(direct["error"])[:220])
            log_event({"kind": "provider-direct", "prefix": info["prefix"], "model": mid,
                       "ok": direct["ok"], "http": direct["http"], "total": direct["total"],
                       "chars": len(direct.get("content") or ""), "diagnosis": "" if direct["ok"] else dlabel})
            text = build_provider_report(info, catalog, direct, jobs, results)
            path = save_provider_report(text, info["prefix"])
            print("report : %s" % pretty_path(path) if path else "report : (failed)")
            return 0 if fails == 0 else 1
        if args.all:
            if not models:
                print("provider has no models to test")
                return 1
            prof = current_profile()
            repeats = max(1, int(prof["repeats"]))
            jobs = [(m, r + 1, repeats) for m in models for r in range(repeats)]
            results = [None] * len(jobs)
            fails = 0
            print("mode   : %s (%s)" % (prof["name"], prof["summary"]))
            for pos, (mid, rep, tot) in enumerate(jobs, start=1):
                res = run_test(mid, key)
                results[pos - 1] = res
                label, hint = diagnose(res)
                note = _scrub((res.get("content") or "").strip()).replace("\r", " ").replace("\n", " ")[:60] if res["ok"] else label
                run_txt = ("run %d/%d " % (rep, tot)) if tot > 1 else ""
                print("%d/%d %-30s %s%s http=%s ttft=%s total=%s chars=%d  %s" % (
                    pos, len(jobs), mid, run_txt, "PASS" if res["ok"] else "FAIL", res["http"] or "-",
                    human_ms(res["ttft"]), human_ms(res["total"]), len(res.get("content") or ""), note))
                if not res["ok"]:
                    fails += 1
                    if res["error"]:
                        print("      error: %s" % _scrub(res["error"])[:220])
                    if hint:
                        print("      hint : %s" % hint)
                log_event({"kind": "provider-batch", "prefix": info["prefix"], "model": mid,
                           "ok": res["ok"], "http": res["http"], "ttft": res["ttft"],
                           "total": res["total"], "chars": len(res.get("content") or ""),
                           "mode": res.get("mode", ""), "diagnosis": "" if res["ok"] else label})
            print("status : %d/%d pass" % (len(jobs) - fails, len(jobs)))
            text = build_provider_report(info, catalog, None, jobs, results)
            path = save_provider_report(text, info["prefix"])
            print("report : %s" % (pretty_path(path) if path else "(failed)"))
            return 0 if fails == 0 else 1
        text = build_provider_report(info, catalog)
        path = save_provider_report(text, info["prefix"])
        print("report : %s" % (pretty_path(path) if path else "(failed)"))
        return 0

    if args.test_members:
        members_all, _ = fetch_combo_members()
        members = [m for m in (members_all.get(args.test_members) or []) if m]
        if not members:
            print("no members known for combo %s" % args.test_members)
            return 1
        prof = current_profile()
        repeats = max(1, int(prof["repeats"]))
        jobs = [(m, r + 1, repeats) for m in members for r in range(repeats)]
        print("combo  : %s" % args.test_members)
        print("mode   : %s (%s)" % (prof["name"], prof["summary"]))
        fails = 0
        for pos, (member, rep, tot) in enumerate(jobs, start=1):
            res = run_test(member, key)
            label, hint = diagnose(res)
            note = _scrub((res["content"] or "").strip().replace("\n", " ")[:60]) if res["ok"] else label
            run_txt = ("run %d/%d " % (rep, tot)) if tot > 1 else ""
            print(
                "%d/%d %-26s %s%s http=%s ttft=%s total=%s chars=%d  %s"
                % (
                    pos,
                    len(jobs),
                    member,
                    run_txt,
                    "PASS" if res["ok"] else "FAIL",
                    res["http"] or "-",
                    human_ms(res["ttft"]),
                    human_ms(res["total"]),
                    len(res.get("content") or ""),
                    note,
                )
            )
            if not res["ok"]:
                fails += 1
                if res["error"]:
                    print("      error: %s" % _scrub(res["error"])[:220])
                if hint:
                    print("      hint : %s" % hint)
            log_event(
                {
                    "kind": "cli-test-members",
                    "combo": args.test_members,
                    "model": member,
                    "run": "%d/%d" % (rep, tot) if tot > 1 else "",
                    "ok": res["ok"],
                    "http": res["http"],
                    "ttft": res["ttft"],
                    "total": res["total"],
                    "chars": len(res.get("content") or ""),
                    "models": res.get("models") or [],
                    "mode": res.get("mode", ""),
                    "diagnosis": "" if res["ok"] else label,
                }
            )
        print("status : %d/%d pass" % (len(jobs) - fails, len(jobs)))
        return 0 if fails == 0 else 1

    if args.self_test:
        members, _ = fetch_combo_members()
        prof = current_profile()
        print("target : %s" % args.self_test)
        print("members: %s" % ", ".join(members.get(args.self_test, []) or ["-"]))
        print("mode   : %s (%s)" % (prof["name"], prof["summary"]))
        attempts = MAX_ATTEMPTS if args.retry else 1
        attempt = 1
        while True:
            res = run_test(args.self_test, key)
            print(
                "attempt %d/%d: %s%s ttft=%s total=%s models=%s"
                % (
                    attempt,
                    attempts,
                    "PASS" if res["ok"] else "FAIL",
                    " http=%s" % res["http"] if res["http"] else "",
                    human_ms(res["ttft"]),
                    human_ms(res["total"]),
                    ", ".join(res["models"]) or "-",
                )
            )
            label, hint = diagnose(res)
            if res["error"]:
                print("            error: %s" % _scrub(res["error"]))
            if label != "ok":
                print("            diagnosis: %s" % label)
                if hint:
                    print("            hint     : %s" % hint)
            if res["content"]:
                print("            reply: %s" % _scrub(res["content"].strip()[:200]))
            log_event(
                {
                    "kind": "cli-self-test",
                    "model": args.self_test,
                    "attempt": attempt,
                    "ok": res["ok"],
                    "http": res["http"],
                    "ttft": res["ttft"],
                    "total": res["total"],
                    "chars": len(res.get("content") or ""),
                    "models": res.get("models") or [],
                    "mode": res.get("mode", ""),
                    "diagnosis": "" if res["ok"] else label,
                }
            )
            if res["ok"] or attempt >= attempts:
                print("status : %s" % ("PASS" if res["ok"] else "FAIL"))
                print("models : %s" % (", ".join(res["models"]) or "-"))
                if res["usage"]:
                    print("tokens : %s" % json.dumps(res["usage"], ensure_ascii=False)[:200])
                return 0 if res["ok"] else 1
            cool = COOLDOWNS[min(attempt - 1, len(COOLDOWNS) - 1)]
            deadline = time.time() + cool
            while time.time() < deadline:
                left = deadline - time.time()
                sys.stdout.write("\r            cooldown %5.1fs left, then attempt %d " % (left, attempt + 1))
                sys.stdout.flush()
                time.sleep(0.2)
            sys.stdout.write("\r" + " " * 60 + "\r")
            sys.stdout.flush()
            attempt += 1

    if args.no_tui or not sys.stdin.isatty() or not sys.stdout.isatty():
        app = App(key, source)
        app.reload(render=False)
        print(_scrub(app.status))
        for item in app.combos:
            print("  %-22s %s" % (item["id"], ", ".join(app.members.get(item["id"], []))))
        return 0 if app.reload_ok else 1

    App(key, source).loop()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except BrokenPipeError:
        sys.exit(0)
