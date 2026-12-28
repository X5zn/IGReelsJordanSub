#!/usr/bin/env python3
r"""
Gemini Flash v3.0 Low-Latency SSE Streaming & Zero-Wall Quota Benchmark.

Architecture:
  - True Server-Sent Events streaming (`streamGenerateContent?alt=sse`) with
    Newline-Delimited JSON (NDJSON) progressive cue emission.
  - Persistent IPv4 (AF_INET) HTTP Keep-Alive TLS connection pool.
  - Fast-first-byte stall guard (3.5s) with immediate failover.
  - Multi-Key + Multi-Model QuotaPool with exponential 429 cooldowns (60s -> 300s),
    503/stall cooldowns (20s), and invalid-key quarantine (401/403).
  - Persistent LRU disk cache (SHA-256 of extracted audio bytes, max 500 entries).
  - Thinking-mode auto-negotiation (`level_minimal` -> `budget_zero` -> `omitted`)
    cached per (endpoint, model).

Key Resolution Priority (never printed or committed):
  1. Explicit override / UI Settings headers (`X-Gemini-Api-Keys` / `X-Gemini-Api-Key`)
  2. Local gitignored `.env.local` (`GEMINI_API_KEYS=...` or `GEMINI_API_KEY=...`)
  3. Process environment (`GEMINI_API_KEYS` or `GEMINI_API_KEY`)
"""

from __future__ import annotations

import argparse
import base64
import collections
import concurrent.futures
import hashlib
import http.client
import json
import mimetypes
import os
import pathlib
import queue
import re
import socket
import ssl
import sys
import threading
import time
import urllib.parse
from typing import Any, Callable

ROOT = pathlib.Path(__file__).resolve().parent.parent
ENV_LOCAL_PATH = ROOT / ".env.local"
DEFAULT_CACHE_PATH = ROOT / "preview" / ".cache" / "translations.json"

API_BASE_URL = "https://generativelanguage.googleapis.com/v1beta/models"
VERTEX_EXPRESS_BASE_URL = "https://aiplatform.googleapis.com/v1/publishers/google/models"

DEFAULT_MODELS = ("gemini-3.5-flash-lite", "gemini-3.1-flash-lite-preview")
FALLBACK_FAST_MODELS = (
    "gemini-3.5-flash-lite",
    "gemini-3.1-flash-lite-preview",
    "gemini-3-flash-preview",
    "gemini-flash-lite-latest",
    "gemini-3.1-flash-lite",
)
THINKING_MODE_ORDER = ("level_minimal", "budget_zero", "omitted")
MODEL_PRIORITY_TOKENS = (
    "3.5-flash-lite",
    "3.1-flash-lite-preview",
    "3-flash-preview",
    "flash-lite-latest",
    "gemini-3-flash",
    "3.1-flash-lite",
    "3.5-flash",
    "3.6-flash",
    "3.7-flash",
    "3.8-flash",
    "4-helium",
    "gemini-helium",
    "4-hydrogen",
    "flash-lite",
    "flash",
)
EXCLUDED_MODEL_TOKENS = (
    "embedding",
    "imagen",
    "veo",
    "aqa",
    "bison",
    "tts",
    "image",
    "robotics",
    "computer-use",
    "transcribe",
    "nano-banana",
    "lyria",
    "deep-research",
    "antigravity",
    "gemma",
    "2.5-flash-lite",
    "2.5-flash",
)

MAX_AUDIO_BYTES = 6 * 1024 * 1024
DEFAULT_CONNECT_TIMEOUT = 10.0
DEFAULT_FIRST_BYTE_TIMEOUT = 3.5
DEFAULT_STREAM_READ_TIMEOUT = 22.0
DEFAULT_PING_READ_TIMEOUT = 25.0
DEFAULT_TRANSLATE_READ_TIMEOUT = 60.0

_THINKING_MODE_CACHE: dict[str, str] = {}
_THINKING_LOCK = threading.Lock()
_SSL_CONTEXT = ssl.create_default_context()

NDJSON_SYSTEM_INSTRUCTION = (
    "You are an ultra-fast subtitle translator converting spoken foreign-language "
    "short-video audio into natural, everyday Jordanian Arabic (لهجة أردنية طبيعية "
    "وسلسة — لهجة شبابية/بيضاء قريبة من الكلام اليومي في عمّان).\n"
    "Output format: STRICT Newline-Delimited JSON (NDJSON). Plain text only. "
    "NO markdown code fences, NO extra text, NO outer JSON array.\n"
    "Line 1 MUST be the metadata header:\n"
    '{"meta":true,"detected_language":"Turkish","skip_reason":"none"}\n'
    "Skip rules:\n"
    "- Set skip_reason='already_arabic' ONLY if the ORIGINAL spoken audio is Arabic "
    "(any dialect or MSA). If the audio is Turkish, English, Spanish, Japanese, Korean, etc., "
    "skip_reason MUST be 'none' even though your subtitles are written in Arabic.\n"
    "- Set skip_reason='no_speech' if the audio is pure music, silence, or sound effects with no speech.\n"
    "- If skip_reason is 'already_arabic' or 'no_speech', STOP immediately after Line 1.\n"
    "Lines 2..N (one JSON object per line, strictly ascending timestamps in seconds):\n"
    '{"s":0.0,"e":2.5,"t":"يابا، اجاني رد من رمضان، انقبلت بالمنحة"}\n'
    '{"s":3.4,"e":4.8,"t":"كم سنة هاي المنحة؟"}\n'
    "Subtitle rules:\n"
    "- Authentic Jordanian Arabic matching the speaker's tone, humor, and sarcasm. "
    "NEVER robotic MSA and NEVER forced caricature slang.\n"
    "- Gender & family address accuracy: match the speaker's and listener's gender and family address to the audio context (e.g., father praising his daughter -> 'كفو يا بنتي' / 'مبروك يا بنتي', never misgender to 'يا بوي').\n"
    "- Skip pure sound-effect labels like (music) or (crying).\n"
    "- TikTok pacing: 5 to 9 words per cue, max 2 short lines, s >= 0, e > s, next.s >= prev.e.\n"
    "- Start emitting Line 1 and Line 2 IMMEDIATELY without preamble."
)

NDJSON_USER_PROMPT = (
    "Stream the NDJSON metadata header on line 1, then each natural Jordanian Arabic "
    "subtitle cue on its own line immediately."
)

# Retained for backward-compatible dry-run / prompt inspection.
SYSTEM_INSTRUCTION = NDJSON_SYSTEM_INSTRUCTION
USER_PROMPT = NDJSON_USER_PROMPT
RESPONSE_SCHEMA: dict[str, Any] = {
    "type": "OBJECT",
    "properties": {
        "detected_language": {"type": "STRING"},
        "skip_reason": {"type": "STRING", "enum": ["none", "already_arabic", "no_speech"]},
        "cues": {
            "type": "ARRAY",
            "items": {
                "type": "OBJECT",
                "properties": {
                    "s": {"type": "NUMBER"},
                    "e": {"type": "NUMBER"},
                    "t": {"type": "STRING"},
                },
                "required": ["s", "e", "t"],
            },
        },
    },
    "required": ["detected_language", "skip_reason", "cues"],
}


# ==============================================================================
# Key Parsing & Resolution
# ==============================================================================

def parse_api_keys(raw: str | None) -> list[str]:
    if not raw:
        return []
    parts = re.split(r"[\r\n,;]+", raw)
    seen: set[str] = set()
    keys: list[str] = []
    for p in parts:
        cleaned = p.strip().strip('"').strip("'")
        if cleaned and cleaned not in seen:
            seen.add(cleaned)
            keys.append(cleaned)
    return keys


def _load_env_local_vars(env_path: pathlib.Path = ENV_LOCAL_PATH) -> dict[str, str]:
    out: dict[str, str] = {}
    if not env_path.is_file():
        return out
    try:
        for line in env_path.read_text(encoding="utf-8-sig").splitlines():
            s = line.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            out[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        return out
    return out


def classify_key_source(origin: str, keys: list[str]) -> str:
    if not keys:
        return "missing"
    if origin == "settings":
        if len(keys) > 1:
            return f"settings_pool_{len(keys)}"
        k = keys[0]
        if k.startswith("AIza"):
            return "settings_aiza"
        if k.startswith("AQ."):
            return "settings_aq"
        return "settings"
    return origin


def resolve_api_keys(override_raw: str | None = None) -> tuple[list[str], str]:
    """Return (api_keys_list, source_label). Priority: header/override > .env.local > env vars."""
    override_keys = parse_api_keys(override_raw)
    if override_keys:
        return override_keys, classify_key_source("settings", override_keys)

    env_local = _load_env_local_vars()
    local_keys = parse_api_keys(env_local.get("GEMINI_API_KEYS")) + parse_api_keys(env_local.get("GEMINI_API_KEY"))
    dedup_local = list(dict.fromkeys(local_keys))
    if dedup_local:
        return dedup_local, "env_local"

    proc_keys = parse_api_keys(os.environ.get("GEMINI_API_KEYS")) + parse_api_keys(os.environ.get("GEMINI_API_KEY"))
    dedup_proc = list(dict.fromkeys(proc_keys))
    if dedup_proc:
        return dedup_proc, "env_var"

    return [], "missing"


def resolve_api_key(override_key: str | None = None) -> tuple[str, str]:
    keys, src = resolve_api_keys(override_key)
    return (keys[0] if keys else ""), src


def key_prefix(api_key: str) -> str:
    return (api_key[:4] + "...") if api_key else ""


def detect_endpoints_for_key(api_key: str) -> list[tuple[str, str]]:
    _ = api_key
    return [
        ("ai_studio", API_BASE_URL),
        ("vertex_express", VERTEX_EXPRESS_BASE_URL),
    ]


def endpoint_url_for_model(base_url: str, model: str, stream: bool = False) -> str:
    clean_model = model.strip()
    if clean_model.startswith("models/"):
        clean_model = clean_model[len("models/"):]
    if stream:
        return f"{base_url}/{clean_model}:streamGenerateContent?alt=sse"
    return f"{base_url}/{clean_model}:generateContent"


def classify_error_kind(status_code: int, message: str) -> str:
    lower = (message or "").lower()
    if status_code == 0:
        if "timed out" in lower or "timeout" in lower or "stall" in lower:
            return "timeout"
        return "network"
    if status_code in (400, 401, 403, 404, 429, 503):
        return f"http_{status_code}"
    if 500 <= status_code < 600:
        return "http_5xx"
    return f"http_{status_code}"


# ==============================================================================
# Persistent IPv4 HTTP Keep-Alive TLS Connection Pool
# ==============================================================================

class HTTPSKeepAlivePool:
    """Thread-safe persistent IPv4 (AF_INET) HTTPS connection pool for TLS reuse."""

    def __init__(self, max_per_host: int = 10, max_idle_seconds: float = 25.0) -> None:
        self._max_per_host = max_per_host
        self._max_idle_seconds = max_idle_seconds
        self._lock = threading.Lock()
        self._pools: dict[tuple[str, int], queue.LifoQueue[tuple[http.client.HTTPConnection, float]]] = {}

    def _bucket(self, key: tuple[str, int]) -> queue.LifoQueue[tuple[http.client.HTTPConnection, float]]:
        with self._lock:
            q = self._pools.get(key)
            if q is None:
                q = queue.LifoQueue(maxsize=self._max_per_host)
                self._pools[key] = q
            return q

    def _new_connection(self, host: str, port: int, connect_timeout: float, read_timeout: float) -> http.client.HTTPConnection:
        infos = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)
        raw_sock: socket.socket | None = None
        last_exc: Exception | None = None
        for af, socktype, proto, _, sa in infos:
            candidate = socket.socket(af, socktype, proto)
            candidate.settimeout(connect_timeout)
            try:
                candidate.connect(sa)
                raw_sock = candidate
                break
            except OSError as exc:
                last_exc = exc
                candidate.close()
        if raw_sock is None:
            raise last_exc or OSError(f"Failed IPv4 connect to {host}:{port}")

        tls_sock = _SSL_CONTEXT.wrap_socket(raw_sock, server_hostname=host)
        tls_sock.settimeout(read_timeout)
        conn = http.client.HTTPConnection(host, port, timeout=read_timeout)
        conn.sock = tls_sock
        return conn

    def acquire(self, host: str, port: int, connect_timeout: float, read_timeout: float) -> tuple[http.client.HTTPConnection, bool]:
        q = self._bucket((host, port))
        now = time.monotonic()
        while True:
            try:
                conn, idle_since = q.get_nowait()
            except queue.Empty:
                return self._new_connection(host, port, connect_timeout, read_timeout), False
            if conn.sock is None or (now - idle_since) > self._max_idle_seconds:
                try:
                    conn.close()
                except Exception:
                    pass
                continue
            try:
                conn.sock.settimeout(read_timeout)
                return conn, True
            except OSError:
                try:
                    conn.close()
                except Exception:
                    pass

    def release(self, host: str, port: int, conn: http.client.HTTPConnection, reusable: bool = True) -> None:
        if not reusable or conn.sock is None:
            try:
                conn.close()
            except Exception:
                pass
            return
        q = self._bucket((host, port))
        try:
            q.put_nowait((conn, time.monotonic()))
        except queue.Full:
            try:
                conn.close()
            except Exception:
                pass


_HTTP_POOL = HTTPSKeepAlivePool(max_per_host=12)


def _ipv4_https_request(
    url: str,
    method: str,
    headers: dict[str, str],
    body: bytes | None,
    connect_timeout: float,
    read_timeout: float,
) -> tuple[int, bytes]:
    parsed = urllib.parse.urlparse(url)
    host = parsed.hostname
    if not host:
        raise ValueError(f"Invalid URL host: {url}")
    port = parsed.port or 443
    path = parsed.path + (f"?{parsed.query}" if parsed.query else "")

    req_headers = dict(headers)
    req_headers.setdefault("Connection", "keep-alive")

    for attempt in range(2):
        conn, reused = _HTTP_POOL.acquire(host, port, connect_timeout, read_timeout)
        try:
            conn.request(method, path, body=body, headers=req_headers)
            resp = conn.getresponse()
            data = resp.read()
            close_hdr = (resp.getheader("Connection") or "").lower() == "close"
            _HTTP_POOL.release(host, port, conn, reusable=(not close_hdr and not resp.isclosed()))
            return resp.status, data
        except (http.client.BadStatusLine, http.client.RemoteDisconnected, BrokenPipeError, ConnectionResetError):
            _HTTP_POOL.release(host, port, conn, reusable=False)
            if reused and attempt == 0:
                continue
            raise
        except Exception:
            _HTTP_POOL.release(host, port, conn, reusable=False)
            raise
    raise RuntimeError("Unreachable keep-alive retry state")


# ==============================================================================
# Persistent Disk Cache (SHA-256 Audio Key, LRU 500 Entries)
# ==============================================================================

class TranslationDiskCache:
    """Thread-safe atomic JSON LRU cache for translated videos (0ms, 0 API quota)."""

    def __init__(self, path: pathlib.Path = DEFAULT_CACHE_PATH, max_entries: int = 500) -> None:
        self._path = path
        self._max_entries = max_entries
        self._lock = threading.Lock()
        self._data: collections.OrderedDict[str, dict[str, Any]] = collections.OrderedDict()
        self._load()

    def _load(self) -> None:
        if not self._path.is_file():
            return
        try:
            raw = json.loads(self._path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                entries = raw.get("entries")
                if isinstance(entries, dict):
                    for k, v in entries.items():
                        if isinstance(k, str) and isinstance(v, dict):
                            self._data[k] = v
                while len(self._data) > self._max_entries:
                    self._data.popitem(last=False)
        except Exception:
            self._data.clear()

    def _save_locked(self) -> None:
        try:
            self._path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._path.with_suffix(".tmp")
            payload = {"version": 3, "entries": dict(self._data)}
            tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            os.replace(tmp, self._path)
        except OSError:
            pass

    @staticmethod
    def hash_audio(audio_bytes: bytes) -> str:
        return "v3:" + hashlib.sha256(audio_bytes).hexdigest()

    def get(self, key: str) -> dict[str, Any] | None:
        with self._lock:
            entry = self._data.get(key)
            if entry is None:
                return None
            self._data.move_to_end(key)
            return json.loads(json.dumps(entry))

    def put(self, key: str, value: dict[str, Any]) -> None:
        with self._lock:
            self._data[key] = json.loads(json.dumps(value))
            self._data.move_to_end(key)
            while len(self._data) > self._max_entries:
                self._data.popitem(last=False)
            self._save_locked()

    def count(self) -> int:
        with self._lock:
            return len(self._data)

    def clear(self) -> None:
        with self._lock:
            self._data.clear()
            try:
                if self._path.is_file():
                    self._path.unlink()
            except OSError:
                pass


# ==============================================================================
# Zero-Wall Multi-Key & Multi-Model QuotaPool
# ==============================================================================

class QuotaPool:
    """Thread-safe round-robin pool rotating across API keys and fast Gemini models."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cursor = 0
        self._cooldowns: dict[tuple[str, str], float] = {}
        self._429_counts: dict[tuple[str, str], int] = {}
        self._invalid_keys: set[str] = set()
        self._stats: dict[str, dict[str, int]] = {}

    @staticmethod
    def _key_id(api_key: str) -> str:
        return hashlib.sha256(api_key.encode("utf-8")).hexdigest()[:12]

    def _ordered_models(self, preferred_model: str, models: list[str] | tuple[str, ...]) -> list[str]:
        ordered: list[str] = []
        if preferred_model:
            ordered.append(preferred_model)
        for m in models:
            if m and m not in ordered:
                ordered.append(m)
        return ordered

    def get_candidates(
        self,
        keys: list[str],
        preferred_model: str,
        fallback_models: tuple[str, ...] = FALLBACK_FAST_MODELS,
    ) -> list[tuple[int, str, str]]:
        """Return ordered healthy (key_slot_1based, api_key, model) candidates."""
        if not keys:
            return []
        models = self._ordered_models(preferred_model, fallback_models)
        now = time.monotonic()

        with self._lock:
            start = self._cursor % len(keys)
            self._cursor += 1

            healthy: list[tuple[int, str, str]] = []
            cooling: list[tuple[float, int, str, str]] = []

            # Prefer preferred_model across healthy keys first, then rotate backup models across keys.
            for model in models:
                for offset in range(len(keys)):
                    idx = (start + offset) % len(keys)
                    key = keys[idx]
                    kid = self._key_id(key)
                    if kid in self._invalid_keys:
                        continue
                    cd_until = self._cooldowns.get((kid, model), 0.0)
                    if cd_until <= now:
                        healthy.append((idx + 1, key, model))
                    else:
                        cooling.append((cd_until, idx + 1, key, model))

            if healthy:
                return healthy
            # If every pair is temporarily cooling, try soonest-expiring first rather than hard-failing.
            cooling.sort(key=lambda t: t[0])
            return [(slot, k, m) for _, slot, k, m in cooling]

    def record_success(self, api_key: str, model: str) -> None:
        kid = self._key_id(api_key)
        with self._lock:
            self._cooldowns.pop((kid, model), None)
            self._429_counts.pop((kid, model), None)
            st = self._stats.setdefault(kid, {"ok": 0, "err_429": 0, "err_503": 0, "err_other": 0})
            st["ok"] += 1

    def record_rate_limit(self, api_key: str, model: str) -> float:
        kid = self._key_id(api_key)
        now = time.monotonic()
        with self._lock:
            count = self._429_counts.get((kid, model), 0) + 1
            self._429_counts[(kid, model)] = count
            cooldown = min(300.0, 60.0 * (2 ** (count - 1)))
            self._cooldowns[(kid, model)] = now + cooldown
            st = self._stats.setdefault(kid, {"ok": 0, "err_429": 0, "err_503": 0, "err_other": 0})
            st["err_429"] += 1
            return cooldown

    def record_transient_error(self, api_key: str, model: str, cooldown: float = 20.0) -> None:
        kid = self._key_id(api_key)
        now = time.monotonic()
        with self._lock:
            self._cooldowns[(kid, model)] = max(self._cooldowns.get((kid, model), 0.0), now + cooldown)
            st = self._stats.setdefault(kid, {"ok": 0, "err_429": 0, "err_503": 0, "err_other": 0})
            st["err_503"] += 1

    def record_invalid_key(self, api_key: str) -> None:
        kid = self._key_id(api_key)
        with self._lock:
            self._invalid_keys.add(kid)
            st = self._stats.setdefault(kid, {"ok": 0, "err_429": 0, "err_503": 0, "err_other": 0})
            st["err_other"] += 1

    def reset_for_testing(self) -> None:
        with self._lock:
            self._cursor = 0
            self._cooldowns.clear()
            self._429_counts.clear()
            self._invalid_keys.clear()
            self._stats.clear()

    def health_snapshot(self, keys: list[str]) -> dict[str, Any]:
        now = time.monotonic()
        with self._lock:
            invalid_count = 0
            cooling_pairs = 0
            key_summaries: list[dict[str, Any]] = []
            for idx, key in enumerate(keys):
                kid = self._key_id(key)
                is_invalid = kid in self._invalid_keys
                if is_invalid:
                    invalid_count += 1
                pair_cds = [round(v - now) for (k, _), v in self._cooldowns.items() if k == kid and v > now]
                cooling_pairs += len(pair_cds)
                st = self._stats.get(kid, {"ok": 0, "err_429": 0, "err_503": 0, "err_other": 0})
                key_summaries.append(
                    {
                        "slot": idx + 1,
                        "prefix": key_prefix(key),
                        "status": "invalid" if is_invalid else ("cooling" if pair_cds else "healthy"),
                        "cooling_models": len(pair_cds),
                        "max_cooldown_s": max(pair_cds) if pair_cds else 0,
                        "ok_count": st["ok"],
                        "err_429": st["err_429"],
                    }
                )
            return {
                "total_keys": len(keys),
                "active_keys": max(0, len(keys) - invalid_count),
                "invalid_keys": invalid_count,
                "cooling_pairs": cooling_pairs,
                "keys": key_summaries,
            }


_GLOBAL_QUOTA_POOL = QuotaPool()


# ==============================================================================
# Model Discovery
# ==============================================================================

def _model_priority_key(model_id: str) -> tuple[int, str]:
    lower = model_id.lower()
    for idx, token in enumerate(MODEL_PRIORITY_TOKENS):
        if token in lower:
            return (idx, lower)
    return (len(MODEL_PRIORITY_TOKENS), lower)


def filter_and_sort_fast_models(raw_models: list[dict[str, Any]]) -> list[str]:
    seen: set[str] = set()
    candidates: list[str] = []
    for item in raw_models:
        if not isinstance(item, dict):
            continue
        raw_name = str(item.get("name", "")).strip()
        if not raw_name:
            continue
        model_id = raw_name.split("/")[-1]
        lower = model_id.lower()
        if any(tok in lower for tok in EXCLUDED_MODEL_TOKENS):
            continue
        methods = item.get("supportedGenerationMethods")
        if isinstance(methods, list) and "generateContent" not in methods:
            continue
        if not any(tok in lower for tok in MODEL_PRIORITY_TOKENS):
            continue
        if model_id not in seen:
            seen.add(model_id)
            candidates.append(model_id)
    candidates.sort(key=_model_priority_key)
    return candidates


def discover_fast_models(
    api_key: str,
    connect_timeout: float = DEFAULT_CONNECT_TIMEOUT,
    read_timeout: float = 12.0,
) -> dict[str, Any]:
    endpoints = detect_endpoints_for_key(api_key)
    primary_name = endpoints[0][0]
    errors: list[str] = []

    cleaned = (api_key or "").strip()
    if not cleaned:
        return {
            "models": list(FALLBACK_FAST_MODELS),
            "default_model": FALLBACK_FAST_MODELS[0],
            "endpoint": primary_name,
            "source": "fallback_presets",
            "catalog_error": "No API key configured.",
        }

    for ep_name, base_url in endpoints:
        list_url = f"{base_url}?pageSize=100"
        try:
            status, raw = _ipv4_https_request(
                list_url,
                "GET",
                headers={"x-goog-api-key": cleaned},
                body=None,
                connect_timeout=connect_timeout,
                read_timeout=read_timeout,
            )
            if status != 200:
                errors.append(f"{ep_name}: HTTP {status}")
                continue
            data = json.loads(raw.decode("utf-8"))
        except Exception as exc:
            errors.append(f"{ep_name}: {exc}")
            continue

        raw_list = data.get("models") or data.get("publisherModels") or []
        fast = filter_and_sort_fast_models(raw_list) if isinstance(raw_list, list) else []
        if fast:
            return {
                "models": fast,
                "default_model": fast[0],
                "endpoint": ep_name,
                "source": "live_catalog",
                "catalog_error": None,
            }
        errors.append(f"{ep_name}: no fast generateContent models listed")

    return {
        "models": list(FALLBACK_FAST_MODELS),
        "default_model": FALLBACK_FAST_MODELS[0],
        "endpoint": primary_name,
        "source": "fallback_presets",
        "catalog_error": "; ".join(errors) if errors else None,
    }


# ==============================================================================
# Incremental NDJSON Parser (Streaming + JSON Fallback)
# ==============================================================================

class NDJSONStreamParser:
    """Incrementally parses Gemini SSE text deltas into metadata + subtitle cues."""

    def __init__(self) -> None:
        self._buffer = ""
        self._full_text = ""
        self._prev_end = 0.0
        self.meta: dict[str, Any] | None = None
        self.cues: list[dict[str, Any]] = []

    def _sanitize_cue(self, obj: dict[str, Any]) -> dict[str, Any] | None:
        try:
            s = float(obj["s"])
            e = float(obj["e"])
        except (KeyError, TypeError, ValueError):
            return None
        t = str(obj.get("t", "")).strip()
        if not t:
            return None
        if s < 0.0:
            s = 0.0
        if s < self._prev_end:
            s = self._prev_end
        if e <= s + 0.05:
            return None
        self._prev_end = e
        cue = {"s": round(s, 3), "e": round(e, 3), "t": t}
        self.cues.append(cue)
        return cue

    def _parse_line(self, raw_line: str) -> list[tuple[str, dict[str, Any]]]:
        line = raw_line.strip()
        if not line or line.startswith("```"):
            return []
        if not line.startswith("{"):
            return []
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            return []
        if not isinstance(obj, dict):
            return []

        events: list[tuple[str, dict[str, Any]]] = []
        if obj.get("meta") is True or ("skip_reason" in obj and "s" not in obj and "cues" not in obj):
            skip = str(obj.get("skip_reason", "none")).lower()
            if skip not in ("none", "already_arabic", "no_speech"):
                skip = "none"
            lang = str(obj.get("detected_language", "unknown")).strip() or "unknown"
            self.meta = {"detected_language": lang, "skip_reason": skip}
            events.append(("meta", self.meta))
            return events

        if "s" in obj and "e" in obj and "t" in obj:
            cue = self._sanitize_cue(obj)
            if cue is not None:
                events.append(("cue", cue))
        return events

    def feed(self, delta_text: str) -> list[tuple[str, dict[str, Any]]]:
        if not delta_text:
            return []
        self._full_text += delta_text
        self._buffer += delta_text
        events: list[tuple[str, dict[str, Any]]] = []
        while "\n" in self._buffer:
            line, self._buffer = self._buffer.split("\n", 1)
            events.extend(self._parse_line(line))
        return events

    def finish(self) -> list[tuple[str, dict[str, Any]]]:
        events: list[tuple[str, dict[str, Any]]] = []
        if self._buffer.strip():
            events.extend(self._parse_line(self._buffer))
            self._buffer = ""

        # Fallback: if the model ignored NDJSON and emitted a single JSON object.
        if self.meta is None and not self.cues and self._full_text.strip():
            cleaned = re.sub(r"^```(?:json)?\s*|\s*```$", "", self._full_text.strip(), flags=re.IGNORECASE)
            try:
                obj = json.loads(cleaned)
            except json.JSONDecodeError:
                obj = None
            if isinstance(obj, dict):
                skip = str(obj.get("skip_reason", "none")).lower()
                if skip not in ("none", "already_arabic", "no_speech"):
                    skip = "none"
                lang = str(obj.get("detected_language", "unknown")).strip() or "unknown"
                self.meta = {"detected_language": lang, "skip_reason": skip}
                events.append(("meta", self.meta))
                if skip == "none" and isinstance(obj.get("cues"), list):
                    for item in obj["cues"]:
                        if isinstance(item, dict):
                            cue = self._sanitize_cue(item)
                            if cue is not None:
                                events.append(("cue", cue))

        if self.meta is None:
            self.meta = {"detected_language": "unknown", "skip_reason": "none"}
            events.insert(0, ("meta", self.meta))
        return events


# ==============================================================================
# Payload Builders & Thinking Mode Helpers
# ==============================================================================

def detect_audio_mime(path: pathlib.Path) -> str:
    ext = path.suffix.lower()
    explicit = {
        ".m4a": "audio/mp4",
        ".mp4": "audio/mp4",
        ".aac": "audio/aac",
        ".mp3": "audio/mpeg",
        ".wav": "audio/wav",
        ".ogg": "audio/ogg",
        ".opus": "audio/ogg",
    }
    if ext in explicit:
        return explicit[ext]
    guessed, _ = mimetypes.guess_type(str(path))
    return guessed or "audio/mp4"


def build_ndjson_payload(audio_bytes: bytes, mime_type: str) -> dict[str, Any]:
    return {
        "systemInstruction": {"parts": [{"text": NDJSON_SYSTEM_INSTRUCTION}]},
        "contents": [
            {
                "role": "user",
                "parts": [
                    {
                        "inlineData": {
                            "mimeType": mime_type,
                            "data": base64.b64encode(audio_bytes).decode("ascii"),
                        }
                    },
                    {"text": NDJSON_USER_PROMPT},
                ],
            }
        ],
        "generationConfig": {
            "temperature": 0.15,
            "responseMimeType": "text/plain",
            "thinkingConfig": {"thinkingLevel": "minimal"},
        },
    }


def build_payload(audio_bytes: bytes, mime_type: str) -> dict[str, Any]:
    return build_ndjson_payload(audio_bytes, mime_type)


def apply_thinking_mode(payload: dict[str, Any], mode: str) -> dict[str, Any]:
    cloned = dict(payload)
    gen_cfg = dict(payload.get("generationConfig", {}))
    if mode == "budget_zero":
        gen_cfg["thinkingConfig"] = {"thinkingBudget": 0}
    elif mode == "level_minimal":
        gen_cfg["thinkingConfig"] = {"thinkingLevel": "minimal"}
    else:
        gen_cfg.pop("thinkingConfig", None)
    cloned["generationConfig"] = gen_cfg
    return cloned


def is_thinking_config_error(status_code: int, response: dict[str, Any], current_mode: str = "") -> bool:
    if status_code != 400 or current_mode == "omitted" or not isinstance(response, dict):
        return False
    err_obj = response.get("error")
    msg = str(err_obj.get("message", "")) if isinstance(err_obj, dict) else str(response.get("raw_error", ""))
    lower = msg.lower()
    return ("thinking" in lower) or ("invalid argument" in lower)


def is_endpoint_fallback_error(status_code: int, response: dict[str, Any], current_mode: str = "") -> bool:
    if is_thinking_config_error(status_code, response, current_mode=current_mode):
        return False
    if status_code in (401, 403, 404):
        return True
    if status_code == 400 and isinstance(response, dict):
        msg = str(response.get("error", {}).get("message", "") if isinstance(response.get("error"), dict) else "").lower()
        return any(k in msg for k in ("api key", "publisher", "endpoint", "not valid", "not supported"))
    return False


def clear_thinking_mode_cache() -> None:
    with _THINKING_LOCK:
        _THINKING_MODE_CACHE.clear()


def _ordered_thinking_modes(ep_name: str, model: str) -> tuple[str, ...]:
    cache_key = f"{ep_name}:{model}"
    with _THINKING_LOCK:
        cached = _THINKING_MODE_CACHE.get(cache_key)
    if cached:
        return (cached,) + tuple(m for m in THINKING_MODE_ORDER if m != cached)
    return THINKING_MODE_ORDER


def _cache_thinking_mode(ep_name: str, model: str, mode: str) -> None:
    with _THINKING_LOCK:
        _THINKING_MODE_CACHE[f"{ep_name}:{model}"] = mode


# ==============================================================================
# True Real-Time SSE Streaming Translator with Stall Guard + QuotaPool
# ==============================================================================

def _stream_single_attempt(
    base_url: str,
    model: str,
    payload: dict[str, Any],
    api_key: str,
    connect_timeout: float,
    first_byte_timeout: float,
    stream_read_timeout: float,
    start_ts: float,
    on_meta: Callable[[dict[str, Any]], None] | None,
    on_cue: Callable[[dict[str, Any], int, int], None] | None,
) -> tuple[int, dict[str, Any]]:
    """Stream one SSE attempt. Emits meta/cues live as newlines arrive."""
    url = endpoint_url_for_model(base_url, model, stream=True)
    parsed_url = urllib.parse.urlparse(url)
    host = parsed_url.hostname or ""
    port = parsed_url.port or 443
    path = parsed_url.path + (f"?{parsed_url.query}" if parsed_url.query else "")

    body = json.dumps(payload).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "Content-Length": str(len(body)),
        "Accept": "text/event-stream",
        "Connection": "keep-alive",
        "x-goog-api-key": api_key,
    }

    for attempt in range(2):
        # Give request body upload a generous write timeout (connect_timeout=10s) so
        # larger base64 audio payloads never fail with "write operation timed out".
        conn, reused = _HTTP_POOL.acquire(host, port, connect_timeout, connect_timeout)
        got_any_event = False
        reusable = False
        try:
            conn.request("POST", path, body=body, headers=headers)
            # Apply the strict post-upload first-byte stall guard BEFORE reading headers/SSE!
            if conn.sock is not None:
                conn.sock.settimeout(first_byte_timeout)
            resp = conn.getresponse()
            status = resp.status

            if status != 200:
                raw_err = resp.read()
                close_hdr = (resp.getheader("Connection") or "").lower() == "close"
                reusable = not close_hdr and not resp.isclosed()
                text_err = raw_err.decode("utf-8", errors="replace")
                try:
                    err_json = json.loads(text_err)
                except json.JSONDecodeError:
                    err_json = {"raw_error": text_err[:500]}
                return status, err_json

            parser = NDJSONStreamParser()
            usage: dict[str, Any] = {}
            ttfc_ms: int | None = None
            meta_emitted = False
            skip_stop = False
            cue_index = 0

            while True:
                raw_line = resp.readline()
                if not raw_line:
                    break
                if not got_any_event:
                    got_any_event = True
                    # Widen timeout after the first byte arrives so full stream finishes cleanly.
                    if conn.sock is not None:
                        conn.sock.settimeout(stream_read_timeout)

                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line or not line.startswith("data:"):
                    continue
                data_str = line[5:].strip()
                if not data_str or data_str == "[DONE]":
                    continue
                try:
                    chunk = json.loads(data_str)
                except json.JSONDecodeError:
                    continue

                if isinstance(chunk.get("usageMetadata"), dict):
                    usage = chunk["usageMetadata"]

                cands = chunk.get("candidates")
                if not isinstance(cands, list) or not cands:
                    continue
                parts = (cands[0].get("content") or {}).get("parts") or []
                delta = "".join(p.get("text", "") for p in parts if isinstance(p, dict))
                if not delta:
                    continue

                for ev_type, ev_data in parser.feed(delta):
                    if ev_type == "meta" and not meta_emitted:
                        meta_emitted = True
                        if on_meta:
                            on_meta(ev_data)
                        if ev_data.get("skip_reason") in ("already_arabic", "no_speech"):
                            skip_stop = True
                            break
                    elif ev_type == "cue":
                        if not meta_emitted:
                            meta_emitted = True
                            fallback_meta = {"detected_language": "unknown", "skip_reason": "none"}
                            parser.meta = fallback_meta
                            if on_meta:
                                on_meta(fallback_meta)
                        arrival_ms = round((time.perf_counter() - start_ts) * 1000.0)
                        if ttfc_ms is None:
                            ttfc_ms = arrival_ms
                        if on_cue:
                            on_cue(ev_data, cue_index, arrival_ms)
                        cue_index += 1
                if skip_stop:
                    break

            if not skip_stop:
                for ev_type, ev_data in parser.finish():
                    if ev_type == "meta" and not meta_emitted:
                        meta_emitted = True
                        if on_meta:
                            on_meta(ev_data)
                    elif ev_type == "cue":
                        if not meta_emitted:
                            meta_emitted = True
                            if on_meta:
                                on_meta({"detected_language": "unknown", "skip_reason": "none"})
                        arrival_ms = round((time.perf_counter() - start_ts) * 1000.0)
                        if ttfc_ms is None:
                            ttfc_ms = arrival_ms
                        if on_cue:
                            on_cue(ev_data, cue_index, arrival_ms)
                        cue_index += 1

            close_hdr = (resp.getheader("Connection") or "").lower() == "close"
            reusable = (not skip_stop) and (not close_hdr) and (not resp.isclosed())
            final_meta = parser.meta or {"detected_language": "unknown", "skip_reason": "none"}
            return 200, {
                "meta": final_meta,
                "cues": [] if final_meta["skip_reason"] != "none" else parser.cues,
                "usageMetadata": usage,
                "ttfc_ms": ttfc_ms,
                "emitted_any": got_any_event or meta_emitted or cue_index > 0,
            }
        except (http.client.BadStatusLine, http.client.RemoteDisconnected, BrokenPipeError, ConnectionResetError):
            _HTTP_POOL.release(host, port, conn, reusable=False)
            if reused and attempt == 0 and not got_any_event:
                continue
            raise
        finally:
            if conn.sock is not None:
                _HTTP_POOL.release(host, port, conn, reusable=reusable)
    raise RuntimeError("Unreachable stream retry state")


def stream_gemini_translation(
    audio_bytes: bytes,
    mime_type: str,
    keys: list[str],
    preferred_model: str,
    quota_pool: QuotaPool = _GLOBAL_QUOTA_POOL,
    first_byte_timeout: float = DEFAULT_FIRST_BYTE_TIMEOUT,
    stream_read_timeout: float = DEFAULT_STREAM_READ_TIMEOUT,
    connect_timeout: float = DEFAULT_CONNECT_TIMEOUT,
    on_meta: Callable[[dict[str, Any], dict[str, Any]], None] | None = None,
    on_cue: Callable[[dict[str, Any], int, int], None] | None = None,
) -> dict[str, Any]:
    """Stream NDJSON Jordanian cues using QuotaPool rotation and 3.5s first-byte stall failover."""
    base_payload = build_ndjson_payload(audio_bytes, mime_type)
    candidates = quota_pool.get_candidates(keys, preferred_model, FALLBACK_FAST_MODELS)
    if not candidates:
        return {"ok": False, "http_status": 400, "error": "No API keys configured.", "error_kind": "missing_key"}

    overall_start = time.perf_counter()
    last_error = "No healthy key/model succeeded."
    last_status = 0
    last_model = preferred_model
    last_ep = "ai_studio"
    last_mode = THINKING_MODE_ORDER[0]
    last_slot = 0

    for slot, api_key, model in candidates:
        last_slot = slot
        last_model = model
        endpoints = detect_endpoints_for_key(api_key)
        emitted_to_caller = False

        for ep_idx, (ep_name, base_url) in enumerate(endpoints):
            last_ep = ep_name
            modes = _ordered_thinking_modes(ep_name, model)
            ep_status = 0
            ep_resp: dict[str, Any] = {}
            ep_mode = modes[0]

            for mode in modes:
                ep_mode = mode
                last_mode = mode
                attempt_payload = apply_thinking_mode(base_payload, mode)
                meta_ctx = {"key_slot": slot, "model": model, "endpoint_used": ep_name, "thinking_mode": mode}

                def _forward_meta(m: dict[str, Any]) -> None:
                    nonlocal emitted_to_caller
                    emitted_to_caller = True
                    if on_meta:
                        on_meta(m, meta_ctx)

                def _forward_cue(c: dict[str, Any], idx: int, arrival_ms: int) -> None:
                    nonlocal emitted_to_caller
                    emitted_to_caller = True
                    if on_cue:
                        on_cue(c, idx, arrival_ms)

                try:
                    status, result = _stream_single_attempt(
                        base_url=base_url,
                        model=model,
                        payload=attempt_payload,
                        api_key=api_key,
                        connect_timeout=connect_timeout,
                        first_byte_timeout=first_byte_timeout,
                        stream_read_timeout=stream_read_timeout,
                        start_ts=overall_start,
                        on_meta=_forward_meta,
                        on_cue=_forward_cue,
                    )
                except Exception as exc:
                    ep_status = 0
                    ep_resp = {"error": {"message": f"Stall/network: {exc}"}}
                    last_status = 0
                    last_error = f"First-byte stall or network error on {model} (key #{slot}): {exc}"
                    quota_pool.record_transient_error(api_key, model, cooldown=20.0)
                    if emitted_to_caller:
                        return {
                            "ok": False,
                            "http_status": 0,
                            "error": last_error,
                            "error_kind": "timeout",
                            "model": model,
                            "endpoint_used": ep_name,
                            "thinking_mode": mode,
                            "key_slot": slot,
                            "total_ms": round((time.perf_counter() - overall_start) * 1000.0),
                        }
                    break

                ep_status, ep_resp = status, result
                last_status = status

                if status == 200:
                    _cache_thinking_mode(ep_name, model, mode)
                    quota_pool.record_success(api_key, model)
                    usage = result.get("usageMetadata") or {}
                    meta = result["meta"]
                    total_ms = round((time.perf_counter() - overall_start) * 1000.0)
                    ttfc_ms = result["ttfc_ms"] if result["ttfc_ms"] is not None else total_ms
                    return {
                        "ok": True,
                        "http_status": 200,
                        "detected_language": meta["detected_language"],
                        "skip_reason": meta["skip_reason"],
                        "cues": result["cues"],
                        "ttfc_ms": ttfc_ms,
                        "total_ms": total_ms,
                        "thought_tokens": int(usage.get("thoughtsTokenCount") or 0),
                        "prompt_tokens": int(usage.get("promptTokenCount") or 0),
                        "output_tokens": int(usage.get("candidatesTokenCount") or 0),
                        "model": model,
                        "endpoint_used": ep_name,
                        "thinking_mode": mode,
                        "key_slot": slot,
                    }

                err_obj = ep_resp.get("error") if isinstance(ep_resp, dict) else None
                detail = err_obj.get("message", "") if isinstance(err_obj, dict) else str(ep_resp.get("raw_error", ""))
                last_error = f"HTTP {status}: {detail}"

                if is_thinking_config_error(status, ep_resp, current_mode=mode):
                    continue
                break

            if ep_status == 429:
                quota_pool.record_rate_limit(api_key, model)
                break
            if ep_status == 503 or ep_status == 0:
                quota_pool.record_transient_error(api_key, model, cooldown=20.0)
                break
            if ep_status in (401, 403) and ep_idx == len(endpoints) - 1:
                quota_pool.record_invalid_key(api_key)
                break
            if ep_idx < len(endpoints) - 1 and is_endpoint_fallback_error(ep_status, ep_resp, current_mode=ep_mode):
                continue
            break

    return {
        "ok": False,
        "http_status": last_status,
        "error": last_error[:300],
        "error_kind": classify_error_kind(last_status, last_error),
        "model": last_model,
        "endpoint_used": last_ep,
        "thinking_mode": last_mode,
        "key_slot": last_slot,
        "total_ms": round((time.perf_counter() - overall_start) * 1000.0),
    }


# ==============================================================================
# Non-Streaming Ping / Probe Helpers (Using Persistent Keep-Alive Pool)
# ==============================================================================

def call_gemini(
    model: str,
    payload: dict[str, Any],
    api_key: str,
    timeout: float = DEFAULT_PING_READ_TIMEOUT,
    base_url: str | None = None,
    connect_timeout: float = DEFAULT_CONNECT_TIMEOUT,
) -> tuple[int, dict[str, Any], float]:
    resolved_base = base_url or detect_endpoints_for_key(api_key)[0][1]
    url = endpoint_url_for_model(resolved_base, model, stream=False)
    body = json.dumps(payload).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "Content-Length": str(len(body)),
        "x-goog-api-key": api_key,
    }
    t0 = time.perf_counter()
    status, raw_bytes = _ipv4_https_request(url, "POST", headers, body, connect_timeout, timeout)
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    raw_text = raw_bytes.decode("utf-8", errors="replace")
    try:
        data = json.loads(raw_text)
    except json.JSONDecodeError:
        data = {"raw_error": raw_text[:500]}
    return status, data, elapsed_ms


def call_gemini_with_thinking_fallback(
    model: str,
    payload: dict[str, Any],
    api_key: str,
    timeout: float = DEFAULT_PING_READ_TIMEOUT,
    connect_timeout: float = DEFAULT_CONNECT_TIMEOUT,
) -> tuple[int, dict[str, Any], float, str, str]:
    total_ms = 0.0
    endpoints = detect_endpoints_for_key(api_key)
    last_status = 0
    last_response: dict[str, Any] = {}
    last_mode = THINKING_MODE_ORDER[0]
    last_endpoint = endpoints[0][0]

    for ep_index, (ep_name, base_url) in enumerate(endpoints):
        last_endpoint = ep_name
        modes = _ordered_thinking_modes(ep_name, model)
        for mode in modes:
            last_mode = mode
            attempt_payload = apply_thinking_mode(payload, mode)
            t0 = time.perf_counter()
            try:
                status, response, elapsed_ms = call_gemini(
                    model, attempt_payload, api_key, timeout=timeout, base_url=base_url, connect_timeout=connect_timeout
                )
            except Exception as exc:
                total_ms += (time.perf_counter() - t0) * 1000.0
                return 0, {"error": {"message": str(exc)}}, total_ms, mode, ep_name

            total_ms += elapsed_ms
            last_status, last_response = status, response
            if 200 <= status < 300:
                _cache_thinking_mode(ep_name, model, mode)
                return status, response, total_ms, mode, ep_name
            if is_thinking_config_error(status, response, current_mode=mode):
                continue
            break

        if ep_index < len(endpoints) - 1 and is_endpoint_fallback_error(last_status, last_response, current_mode=last_mode):
            continue
        break

    return last_status, last_response, total_ms, last_mode, last_endpoint


def probe_fast_models(
    api_key: str,
    models: list[str] | None = None,
    timeout: float = 10.0,
    max_candidates: int = 8,
) -> dict[str, Any]:
    discovery = discover_fast_models(api_key)
    pool = models if models else discovery["models"][:max_candidates]
    ping_payload = {
        "contents": [{"role": "user", "parts": [{"text": "Reply OK"}]}],
        "generationConfig": {"temperature": 0.0, "maxOutputTokens": 12},
    }

    def _probe_one(mdl: str) -> dict[str, Any]:
        status, resp, ms, mode, ep = call_gemini_with_thinking_fallback(
            mdl, ping_payload, api_key, timeout=timeout, connect_timeout=DEFAULT_CONNECT_TIMEOUT
        )
        if status == 200:
            th = int((resp.get("usageMetadata") or {}).get("thoughtsTokenCount") or 0)
            return {
                "model": mdl,
                "ok": True,
                "http_status": 200,
                "latency_ms": round(ms),
                "thought_tokens": th,
                "thinking_mode": mode,
                "endpoint_used": ep,
                "error": None,
            }
        err_obj = resp.get("error") if isinstance(resp, dict) else None
        msg = err_obj.get("message", "") if isinstance(err_obj, dict) else str(resp.get("raw_error", ""))
        return {
            "model": mdl,
            "ok": False,
            "http_status": status,
            "latency_ms": round(ms),
            "thought_tokens": -1,
            "thinking_mode": mode,
            "endpoint_used": ep,
            "error": msg[:180],
        }

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, max(1, len(pool)))) as ex:
        results = list(ex.map(_probe_one, pool))

    results.sort(
        key=lambda r: (
            0 if r["ok"] else 1,
            0 if r["thought_tokens"] == 0 else 1,
            r["latency_ms"] if r["latency_ms"] > 0 else 999999,
        )
    )
    fastest = next((r["model"] for r in results if r["ok"]), None)
    return {
        "ok": fastest is not None,
        "fastest_model": fastest,
        "endpoint": discovery["endpoint"],
        "source": discovery["source"],
        "results": results,
    }


def test_all_keys(keys: list[str], model: str, timeout: float = 12.0) -> dict[str, Any]:
    ping_payload = {
        "contents": [{"role": "user", "parts": [{"text": "Reply OK"}]}],
        "generationConfig": {"temperature": 0.0, "maxOutputTokens": 12},
    }

    def _test_one(slot_key: tuple[int, str]) -> dict[str, Any]:
        slot, key = slot_key
        status, resp, ms, mode, ep = call_gemini_with_thinking_fallback(
            model, ping_payload, key, timeout=timeout, connect_timeout=DEFAULT_CONNECT_TIMEOUT
        )
        ok = 200 <= status < 300
        th = int((resp.get("usageMetadata") or {}).get("thoughtsTokenCount") or 0) if ok else -1
        err_msg = None
        if not ok:
            err_obj = resp.get("error") if isinstance(resp, dict) else None
            err_msg = (err_obj.get("message") if isinstance(err_obj, dict) else str(resp.get("raw_error", "")))[:180]
        return {
            "slot": slot,
            "prefix": key_prefix(key),
            "ok": ok,
            "http_status": status,
            "latency_ms": round(ms),
            "thought_tokens": th,
            "thinking_mode": mode,
            "endpoint_used": ep,
            "error": err_msg,
            "error_kind": None if ok else classify_error_kind(status, err_msg or ""),
        }

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, max(1, len(keys)))) as ex:
        results = list(ex.map(_test_one, [(i + 1, k) for i, k in enumerate(keys)]))

    healthy = [r for r in results if r["ok"]]
    fastest = min((r["latency_ms"] for r in healthy), default=0)
    return {
        "ok": len(healthy) > 0,
        "healthy_count": len(healthy),
        "total_count": len(results),
        "latency_ms": fastest,
        "model": model,
        "results": results,
    }


# ==============================================================================
# CLI Entry Point
# ==============================================================================

def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Benchmark Gemini Flash v3.0 SSE NDJSON streaming & QuotaPool."
    )
    parser.add_argument("--foreign", type=pathlib.Path, help="Short foreign-language audio clip (.m4a/.aac/.mp3)")
    parser.add_argument("--arabic", type=pathlib.Path, help="Short Arabic audio clip (expects skip_reason='already_arabic')")
    parser.add_argument("--music", type=pathlib.Path, help="Short music-only audio clip (expects skip_reason='no_speech')")
    parser.add_argument("--models", nargs="+", default=list(DEFAULT_MODELS[:1]), help="Preferred model ID(s)")
    parser.add_argument("--dry-run", action="store_true", help="Print redacted NDJSON request payload")
    parser.add_argument("--export-prompt", action="store_true", help="Print NDJSON system prompt and exit")
    parser.add_argument("--list-models", action="store_true", help="List discovered fast models")
    parser.add_argument("--probe-models", action="store_true", help="Race top fast models in parallel")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)

    if args.export_prompt:
        print(
            json.dumps(
                {
                    "systemInstruction": NDJSON_SYSTEM_INSTRUCTION,
                    "userPrompt": NDJSON_USER_PROMPT,
                    "responseMimeType": "text/plain",
                    "thinkingModeOrder": list(THINKING_MODE_ORDER),
                },
                ensure_ascii=False,
                indent=2,
            )
        )
        return 0

    keys, key_source = resolve_api_keys()

    if args.list_models:
        info = discover_fast_models(keys[0] if keys else "")
        info["key_source"] = key_source
        info["keys_count"] = len(keys)
        print(json.dumps(info, ensure_ascii=False, indent=2))
        return 0

    if args.probe_models:
        if not keys:
            print("No API key found in .env.local or GEMINI_API_KEYS/GEMINI_API_KEY.", file=sys.stderr)
            return 2
        res = probe_fast_models(keys[0])
        res["key_source"] = key_source
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res["ok"] else 1

    cases: list[tuple[str, pathlib.Path, str]] = []
    if args.foreign:
        cases.append(("foreign", args.foreign, "none"))
    if args.arabic:
        cases.append(("arabic", args.arabic, "already_arabic"))
    if args.music:
        cases.append(("music", args.music, "no_speech"))

    if not cases:
        print("Provide --foreign, --arabic, --music, --list-models, or --probe-models.", file=sys.stderr)
        return 2

    if args.dry_run:
        path = cases[0][1]
        payload = build_ndjson_payload(path.read_bytes(), detect_audio_mime(path))
        payload["contents"][0]["parts"][0]["inlineData"]["data"] = "<redacted base64>"
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    if not keys:
        print("No API key found.", file=sys.stderr)
        return 2

    ok = True
    for label, path, expected_skip in cases:
        audio = path.read_bytes()
        print(f"\n=== STREAM {label.upper()} | {path.name} ({len(audio)/1024:.1f} KB) ===")

        def _on_meta(m: dict[str, Any], ctx: dict[str, Any]) -> None:
            print(f"  [META] lang={m['detected_language']} skip={m['skip_reason']} model={ctx['model']} key#{ctx['key_slot']}", flush=True)

        def _on_cue(c: dict[str, Any], idx: int, arrival_ms: int) -> None:
            print(f"  [CUE #{idx+1:02d} @ +{arrival_ms:4d}ms] [{c['s']:5.2f}s->{c['e']:5.2f}s] {c['t'].replace(chr(10),' / ')}", flush=True)

        res = stream_gemini_translation(
            audio_bytes=audio,
            mime_type=detect_audio_mime(path),
            keys=keys,
            preferred_model=args.models[0],
            on_meta=_on_meta,
            on_cue=_on_cue,
        )
        if not res["ok"]:
            ok = False
            print(f"  [FAIL] {res['error']}")
            continue
        print(
            f"  [DONE] TTFC={res['ttfc_ms']}ms | total={res['total_ms']}ms | "
            f"th={res['thought_tokens']} | cues={len(res['cues'])} | "
            f"skip={res['skip_reason']} (expect={expected_skip})"
        )
        if res["skip_reason"] != expected_skip:
            ok = False

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
