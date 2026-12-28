#!/usr/bin/env python3
r"""
Local Live Testing Lab Server v3.0 for IGReelsJordanSub.

Features:
  - GET  /api/status            -> egress, ffmpeg, key pool summary, cache count
  - GET  /api/models            -> live fast model discovery
  - POST /api/probe-models      -> parallel latency race across top fast models
  - POST /api/test-key          -> test ALL configured keys in parallel (pool health)
  - POST /api/clear-cache       -> clear persistent LRU disk cache
  - POST /api/translate-stream  -> SSE streaming NDJSON cues (meta -> cue -> done)
                                   with 24 kbps mono 16kHz AAC, persistent keep-alive
                                   pool, 3.5s first-byte stall failover, QuotaPool,
                                   and SHA-256 persistent disk cache
  - POST /api/translate         -> backward-compatible JSON wrapper over streaming engine
"""

from __future__ import annotations

import argparse
import http.server
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.parse
from typing import Any

ROOT = pathlib.Path(__file__).resolve().parent.parent
PREVIEW_HTML = ROOT / "preview" / "ui_preview.html"
TESTS_DIR = ROOT / "tests"

if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

import benchmark_gemini as bench  # noqa: E402

ALLOWED_MODELS = bench.FALLBACK_FAST_MODELS
MODEL_ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$")
ALLOWED_EXTENSIONS = {".mp4", ".mov", ".webm", ".m4a", ".aac", ".mp3", ".wav", ".ogg"}
MAX_UPLOAD_BYTES = 120 * 1024 * 1024
FFMPEG_MAX_SECONDS = 90
FFMPEG_TIMEOUT_SECONDS = 45
ALLOWED_HOST_PREFIXES = ("127.0.0.1", "localhost")
DEFAULT_AUDIO_BITRATE = "24k"

_DISK_CACHE = bench.TranslationDiskCache(bench.DEFAULT_CACHE_PATH, max_entries=500)
_QUOTA_POOL = bench._GLOBAL_QUOTA_POOL
_EGRESS_CACHE: dict[str, Any] = {"ts": 0.0, "data": None}
_EGRESS_CACHE_TTL = 60.0


def find_ffmpeg() -> str | None:
    return shutil.which("ffmpeg")


def sanitize_extension(filename: str) -> str:
    decoded = urllib.parse.unquote(filename or "upload.mp4")
    ext = pathlib.Path(decoded).suffix.lower()
    return ext if ext in ALLOWED_EXTENSIONS else ".mp4"


def get_egress_status(force: bool = False) -> dict[str, Any]:
    now = time.monotonic()
    cached = _EGRESS_CACHE.get("data")
    if not force and cached is not None and (now - _EGRESS_CACHE["ts"]) < _EGRESS_CACHE_TTL:
        return cached

    info: dict[str, Any] = {"mode": "unknown", "ip": None, "loc": None, "warp": None}
    try:
        status, raw = bench._ipv4_https_request(
            "https://1.1.1.1/cdn-cgi/trace",
            "GET",
            headers={},
            body=None,
            connect_timeout=4.0,
            read_timeout=4.0,
        )
        if status == 200:
            kv = {}
            for line in raw.decode("utf-8", errors="replace").splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    kv[k.strip()] = v.strip()
            warp_val = kv.get("warp", "off").lower()
            info = {
                "mode": "vpn" if warp_val == "on" else "direct",
                "ip": kv.get("ip"),
                "loc": kv.get("loc"),
                "warp": warp_val,
            }
    except Exception as exc:
        info = {"mode": "offline", "ip": None, "loc": None, "warp": None, "error": str(exc)[:120]}

    _EGRESS_CACHE["ts"] = now
    _EGRESS_CACHE["data"] = info
    return info


def extract_audio_m4a(
    ffmpeg_bin: str,
    input_path: pathlib.Path,
    output_path: pathlib.Path,
    bitrate: str = DEFAULT_AUDIO_BITRATE,
) -> tuple[float, str]:
    cmd = [
        ffmpeg_bin,
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-i",
        str(input_path),
        "-vn",
        "-ac",
        "1",
        "-ar",
        "16000",
        "-c:a",
        "aac",
        "-b:a",
        bitrate,
        "-t",
        str(FFMPEG_MAX_SECONDS),
        "-movflags",
        "+faststart",
        str(output_path),
    ]
    t0 = time.perf_counter()
    proc = subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        timeout=FFMPEG_TIMEOUT_SECONDS,
        check=False,
    )
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    if proc.returncode != 0:
        err = (proc.stderr or "").strip() or f"ffmpeg exited with code {proc.returncode}"
        raise RuntimeError(err)
    if not output_path.is_file() or output_path.stat().st_size == 0:
        raise RuntimeError("Extracted audio track is empty (file may contain no audio stream).")
    return elapsed_ms, bitrate


def log_req(line: str) -> None:
    sys.stderr.write(f"[REQ] {line}\n")
    sys.stderr.flush()


class LiveLabHandler(http.server.BaseHTTPRequestHandler):
    server_version = "IGReelsJordanSubLab/3.0"

    def log_message(self, format: str, *args: Any) -> None:
        _ = (format, args)

    def _is_local_origin(self) -> bool:
        host = (self.headers.get("Host") or "").split(":")[0].lower()
        if host and host not in ALLOWED_HOST_PREFIXES:
            return False
        origin = self.headers.get("Origin")
        if not origin:
            return True
        parsed = urllib.parse.urlparse(origin)
        return (parsed.hostname or "").lower() in ALLOWED_HOST_PREFIXES

    def _resolve_api_keys(self) -> tuple[list[str], str]:
        raw_multi = self.headers.get("X-Gemini-Api-Keys")
        raw_single = self.headers.get("X-Gemini-Api-Key")
        override = urllib.parse.unquote(raw_multi) if raw_multi else raw_single
        return bench.resolve_api_keys(override)

    def _resolve_model(self, raw_model: str | None) -> str:
        candidate = (raw_model or "").strip()
        if candidate.startswith("models/"):
            candidate = candidate[len("models/"):]
        if candidate in ALLOWED_MODELS or MODEL_ID_PATTERN.match(candidate):
            return candidate
        return ALLOWED_MODELS[0]

    def _send_json(self, status: int, data: dict[str, Any]) -> None:
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _begin_sse(self) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Connection", "close")
        self.end_headers()

    def _send_sse_event(self, event_name: str, data: dict[str, Any]) -> bool:
        frame = f"event: {event_name}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n".encode("utf-8")
        try:
            self.wfile.write(frame)
            self.wfile.flush()
            return True
        except (BrokenPipeError, ConnectionResetError, OSError):
            return False

    def _read_body_bytes(self, max_bytes: int) -> bytes:
        length_raw = self.headers.get("Content-Length")
        if length_raw is None:
            raise ValueError("Missing Content-Length header.")
        length = int(length_raw)
        if length < 0:
            raise ValueError("Invalid Content-Length header.")
        if length > max_bytes:
            raise ValueError(f"Upload exceeds {max_bytes // (1024 * 1024)} MB safety limit.")
        remaining = length
        chunks: list[bytes] = []
        while remaining > 0:
            chunk = self.rfile.read(min(remaining, 1024 * 1024))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks)

    def _extract_upload_audio(self) -> tuple[bytes | None, float, str, dict[str, Any] | None]:
        ffmpeg_bin = find_ffmpeg()
        if not ffmpeg_bin:
            return None, 0.0, DEFAULT_AUDIO_BITRATE, {
                "status": 500, "error": "ffmpeg is not installed or not on PATH.", "error_kind": "ffmpeg_missing"
            }

        ext = sanitize_extension(self.headers.get("X-File-Name", "upload.mp4"))
        try:
            upload_bytes = self._read_body_bytes(MAX_UPLOAD_BYTES)
        except ValueError as exc:
            return None, 0.0, DEFAULT_AUDIO_BITRATE, {"status": 413, "error": str(exc), "error_kind": "upload_too_large"}

        if not upload_bytes:
            return None, 0.0, DEFAULT_AUDIO_BITRATE, {
                "status": 400, "error": "Empty upload payload.", "error_kind": "empty_upload"
            }

        with tempfile.TemporaryDirectory(prefix="igsub_lab_") as tmp_dir:
            tmp_root = pathlib.Path(tmp_dir)
            in_path = tmp_root / f"input{ext}"
            out_path = tmp_root / "audio.m4a"
            in_path.write_bytes(upload_bytes)
            try:
                ffmpeg_ms, used_bitrate = extract_audio_m4a(ffmpeg_bin, in_path, out_path, bitrate=DEFAULT_AUDIO_BITRATE)
                if out_path.stat().st_size > bench.MAX_AUDIO_BYTES:
                    ffmpeg_ms2, used_bitrate = extract_audio_m4a(ffmpeg_bin, in_path, out_path, bitrate="16k")
                    ffmpeg_ms += ffmpeg_ms2
            except subprocess.TimeoutExpired:
                return None, 0.0, DEFAULT_AUDIO_BITRATE, {
                    "status": 504, "error": "ffmpeg timed out while extracting audio.", "error_kind": "ffmpeg_timeout"
                }
            except RuntimeError as exc:
                return None, 0.0, DEFAULT_AUDIO_BITRATE, {
                    "status": 422, "error": f"Audio extraction failed: {exc}", "error_kind": "ffmpeg_error"
                }
            audio_bytes = out_path.read_bytes()

        if len(audio_bytes) > bench.MAX_AUDIO_BYTES:
            return None, ffmpeg_ms, used_bitrate, {
                "status": 413,
                "error": f"Extracted audio ({len(audio_bytes)/1024:.1f} KB) exceeds {bench.MAX_AUDIO_BYTES // 1024} KB cap.",
                "error_kind": "audio_too_large",
            }
        return audio_bytes, ffmpeg_ms, used_bitrate, None

    def do_GET(self) -> None:
        if not self._is_local_origin():
            self._send_json(403, {"error": "Forbidden host/origin."})
            return

        path = urllib.parse.urlparse(self.path).path
        if path in ("/", "/index.html", "/ui_preview.html"):
            if not PREVIEW_HTML.is_file():
                self._send_json(404, {"error": "preview/ui_preview.html not found."})
                return
            body = PREVIEW_HTML.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            return

        if path == "/api/status":
            ffmpeg_bin = find_ffmpeg()
            keys, key_source = self._resolve_api_keys()
            egress = get_egress_status(force=False)
            self._send_json(
                200,
                {
                    "ok": True,
                    "has_env_key": bool(keys),
                    "active_keys_count": len(keys),
                    "key_source": key_source,
                    "key_prefix": bench.key_prefix(keys[0]) if keys else "",
                    "detected_endpoint": "ai_studio",
                    "egress": egress,
                    "ffmpeg_available": bool(ffmpeg_bin),
                    "default_audio_bitrate": DEFAULT_AUDIO_BITRATE,
                    "scroll_debounce_ms": 650,
                    "cache_count": _DISK_CACHE.count(),
                    "pool_health": _QUOTA_POOL.health_snapshot(keys),
                    "models": list(ALLOWED_MODELS),
                    "default_model": ALLOWED_MODELS[0],
                    "max_audio_bytes": bench.MAX_AUDIO_BYTES,
                    "max_duration_seconds": FFMPEG_MAX_SECONDS,
                },
            )
            return

        if path == "/api/models":
            keys, key_source = self._resolve_api_keys()
            discovery = bench.discover_fast_models(keys[0] if keys else "")
            discovery["key_source"] = key_source
            discovery["keys_count"] = len(keys)
            discovery["ok"] = True
            self._send_json(200, discovery)
            return

        self._send_json(404, {"error": "Not found."})

    def do_POST(self) -> None:
        if not self._is_local_origin():
            self._send_json(403, {"error": "Forbidden host/origin."})
            return

        path = urllib.parse.urlparse(self.path).path
        if path == "/api/test-key":
            self._handle_test_key()
            return
        if path == "/api/probe-models":
            self._handle_probe_models()
            return
        if path == "/api/clear-cache":
            _DISK_CACHE.clear()
            log_req("cache cleared (0 entries)")
            self._send_json(200, {"ok": True, "cache_count": 0})
            return
        if path == "/api/translate-stream":
            self._handle_translate_stream()
            return
        if path == "/api/translate":
            self._handle_translate_compat()
            return
        self._send_json(404, {"error": "Not found."})

    def _handle_test_key(self) -> None:
        raw_model = self.headers.get("X-Model")
        try:
            body = self._read_body_bytes(32 * 1024)
            if body:
                parsed = json.loads(body.decode("utf-8"))
                if isinstance(parsed, dict) and parsed.get("model"):
                    raw_model = str(parsed["model"])
        except Exception:
            pass

        keys, source = self._resolve_api_keys()
        model = self._resolve_model(raw_model)
        if not keys:
            self._send_json(
                400,
                {
                    "ok": False,
                    "healthy_count": 0,
                    "total_count": 0,
                    "latency_ms": 0,
                    "model": model,
                    "key_source": "missing",
                    "error_kind": "missing_key",
                    "error": "No API keys provided. Paste 1+ keys in Settings or add GEMINI_API_KEYS to .env.local.",
                },
            )
            return

        report = bench.test_all_keys(keys, model, timeout=12.0)
        report["key_source"] = source
        report["pool_health"] = _QUOTA_POOL.health_snapshot(keys)
        first_err = next((r["error"] for r in report["results"] if not r["ok"]), None)
        report["error"] = None if report["ok"] else first_err
        report["endpoint_used"] = report["results"][0]["endpoint_used"] if report["results"] else "ai_studio"
        report["thinking_mode"] = report["results"][0]["thinking_mode"] if report["results"] else "level_minimal"

        log_req(
            f"test-keys healthy={report['healthy_count']}/{report['total_count']} | "
            f"model={model} | fastest={report['latency_ms']}ms | src={source}"
        )
        self._send_json(200 if report["ok"] else 502, report)

    def _handle_probe_models(self) -> None:
        keys, source = self._resolve_api_keys()
        if not keys:
            self._send_json(
                400,
                {"ok": False, "error": "No API key available to probe models.", "error_kind": "missing_key"},
            )
            return

        probe = bench.probe_fast_models(keys[0], timeout=10.0, max_candidates=8)
        probe["key_source"] = source
        fastest = probe.get("fastest_model") or "none"
        log_req(f"probe-models fastest={fastest} tested={len(probe['results'])} src={source}")
        self._send_json(200 if probe["ok"] else 502, probe)

    def _handle_translate_stream(self) -> None:
        keys, key_source = self._resolve_api_keys()
        if not keys:
            self._send_json(
                400,
                {
                    "error": "Missing API key. Paste 1+ keys in Settings or set GEMINI_API_KEYS in .env.local.",
                    "error_kind": "missing_key",
                },
            )
            return

        model = self._resolve_model(self.headers.get("X-Model"))
        bypass_cache = (self.headers.get("X-Bypass-Cache") or "").strip() in ("1", "true", "yes")
        audio_bytes, ffmpeg_ms, used_bitrate, extract_err = self._extract_upload_audio()
        if extract_err or audio_bytes is None:
            status = extract_err.pop("status", 500) if extract_err else 500
            self._send_json(status, extract_err or {"error": "Extraction failed."})
            return

        audio_kb = round(len(audio_bytes) / 1024.0, 1)
        cache_key = _DISK_CACHE.hash_audio(audio_bytes)

        self._begin_sse()

        # Instant 0ms Disk Cache fast path
        if not bypass_cache:
            cached = _DISK_CACHE.get(cache_key)
            if cached is not None:
                t0 = time.perf_counter()
                cues = cached.get("cues", [])
                self._send_sse_event(
                    "meta",
                    {
                        "detected_language": cached.get("detected_language", "unknown"),
                        "skip_reason": cached.get("skip_reason", "none"),
                        "ffmpeg_ms": round(ffmpeg_ms),
                        "audio_kb": audio_kb,
                        "audio_bitrate": used_bitrate,
                        "cache_hit": True,
                        "key_slot": 0,
                        "model": cached.get("model", model),
                        "endpoint_used": "disk_cache",
                        "thinking_mode": "cached",
                    },
                )
                for idx, cue in enumerate(cues):
                    self._send_sse_event(
                        "cue",
                        {
                            "index": idx,
                            "s": cue["s"],
                            "e": cue["e"],
                            "t": cue["t"],
                            "arrival_ms": 0,
                            "ttfc_ms": 0,
                        },
                    )
                elapsed_ms = round((time.perf_counter() - t0) * 1000.0)
                self._send_sse_event(
                    "done",
                    {
                        "ok": True,
                        "cache_hit": True,
                        "ttfc_ms": elapsed_ms,
                        "total_ms": elapsed_ms,
                        "ffmpeg_ms": round(ffmpeg_ms),
                        "audio_kb": audio_kb,
                        "audio_bitrate": used_bitrate,
                        "cues_count": len(cues),
                        "thought_tokens": 0,
                        "detected_language": cached.get("detected_language", "unknown"),
                        "skip_reason": cached.get("skip_reason", "none"),
                        "model": cached.get("model", model),
                        "endpoint_used": "disk_cache",
                        "thinking_mode": "cached",
                        "key_slot": 0,
                        "key_source": key_source,
                        "cache_count": _DISK_CACHE.count(),
                        "pool_health": _QUOTA_POOL.health_snapshot(keys),
                    },
                )
                log_req(f"STREAM CACHE_HIT | audio={audio_kb}KB | cues={len(cues)} | ttfc={elapsed_ms}ms | api_calls=0")
                return

        ttfc_holder: dict[str, int | None] = {"ttfc": None}

        def _on_meta(meta: dict[str, Any], ctx: dict[str, Any]) -> None:
            self._send_sse_event(
                "meta",
                {
                    "detected_language": meta["detected_language"],
                    "skip_reason": meta["skip_reason"],
                    "ffmpeg_ms": round(ffmpeg_ms),
                    "audio_kb": audio_kb,
                    "audio_bitrate": used_bitrate,
                    "cache_hit": False,
                    "key_slot": ctx["key_slot"],
                    "model": ctx["model"],
                    "endpoint_used": ctx["endpoint_used"],
                    "thinking_mode": ctx["thinking_mode"],
                },
            )

        def _on_cue(cue: dict[str, Any], idx: int, arrival_ms: int) -> None:
            if ttfc_holder["ttfc"] is None:
                ttfc_holder["ttfc"] = arrival_ms
            self._send_sse_event(
                "cue",
                {
                    "index": idx,
                    "s": cue["s"],
                    "e": cue["e"],
                    "t": cue["t"],
                    "arrival_ms": arrival_ms,
                    "ttfc_ms": ttfc_holder["ttfc"],
                },
            )

        result = bench.stream_gemini_translation(
            audio_bytes=audio_bytes,
            mime_type="audio/mp4",
            keys=keys,
            preferred_model=model,
            quota_pool=_QUOTA_POOL,
            on_meta=_on_meta,
            on_cue=_on_cue,
        )

        pool_health = _QUOTA_POOL.health_snapshot(keys)
        if not result["ok"]:
            log_req(
                f"STREAM FAIL | ep={result.get('endpoint_used')} | model={result.get('model')} | "
                f"key#{result.get('key_slot')} | http={result.get('http_status')} | {result.get('error')}"
            )
            self._send_sse_event(
                "error",
                {
                    "error": result.get("error", "Streaming translation failed"),
                    "error_kind": result.get("error_kind", "network"),
                    "http_status": result.get("http_status", 0),
                    "model": result.get("model", model),
                    "endpoint_used": result.get("endpoint_used", "ai_studio"),
                    "key_slot": result.get("key_slot", 0),
                    "pool_health": pool_health,
                },
            )
            return

        _DISK_CACHE.put(
            cache_key,
            {
                "detected_language": result["detected_language"],
                "skip_reason": result["skip_reason"],
                "cues": result["cues"],
                "model": result["model"],
                "saved_at": int(time.time()),
            },
        )

        log_req(
            f"STREAM OK | ep={result['endpoint_used']} | model={result['model']} | "
            f"key#{result['key_slot']} | mode={result['thinking_mode']} | audio={audio_kb}KB ({used_bitrate}) | "
            f"ffmpeg={ffmpeg_ms:.0f}ms | TTFC={result['ttfc_ms']}ms | total={result['total_ms']}ms | "
            f"th={result['thought_tokens']} | lang={result['detected_language']} | "
            f"skip={result['skip_reason']} | cues={len(result['cues'])}"
        )
        self._send_sse_event(
            "done",
            {
                "ok": True,
                "cache_hit": False,
                "ttfc_ms": result["ttfc_ms"],
                "total_ms": result["total_ms"],
                "ffmpeg_ms": round(ffmpeg_ms),
                "audio_kb": audio_kb,
                "audio_bitrate": used_bitrate,
                "cues_count": len(result["cues"]),
                "thought_tokens": result["thought_tokens"],
                "prompt_tokens": result["prompt_tokens"],
                "output_tokens": result["output_tokens"],
                "detected_language": result["detected_language"],
                "skip_reason": result["skip_reason"],
                "model": result["model"],
                "endpoint_used": result["endpoint_used"],
                "thinking_mode": result["thinking_mode"],
                "key_slot": result["key_slot"],
                "key_source": key_source,
                "cache_count": _DISK_CACHE.count(),
                "pool_health": pool_health,
            },
        )

    def _handle_translate_compat(self) -> None:
        keys, key_source = self._resolve_api_keys()
        if not keys:
            self._send_json(400, {"error": "Missing API key.", "error_kind": "missing_key"})
            return

        model = self._resolve_model(self.headers.get("X-Model"))
        bypass_cache = (self.headers.get("X-Bypass-Cache") or "").strip() in ("1", "true", "yes")
        audio_bytes, ffmpeg_ms, used_bitrate, extract_err = self._extract_upload_audio()
        if extract_err or audio_bytes is None:
            status = extract_err.pop("status", 500) if extract_err else 500
            self._send_json(status, extract_err or {"error": "Extraction failed."})
            return

        audio_kb = round(len(audio_bytes) / 1024.0, 1)
        cache_key = _DISK_CACHE.hash_audio(audio_bytes)
        if not bypass_cache:
            cached = _DISK_CACHE.get(cache_key)
            if cached is not None:
                self._send_json(
                    200,
                    {
                        "skip_reason": cached.get("skip_reason", "none"),
                        "detected_language": cached.get("detected_language", "unknown"),
                        "cues": cached.get("cues", []),
                        "audio_kb": audio_kb,
                        "audio_bitrate": used_bitrate,
                        "ffmpeg_ms": round(ffmpeg_ms),
                        "gemini_ms": 0,
                        "ttfc_ms": 0,
                        "total_ms": 0,
                        "cache_hit": True,
                        "thought_tokens": 0,
                        "thinking_mode": "cached",
                        "endpoint_used": "disk_cache",
                        "model": cached.get("model", model),
                        "key_slot": 0,
                        "key_source": key_source,
                        "pool_health": _QUOTA_POOL.health_snapshot(keys),
                    },
                )
                return

        result = bench.stream_gemini_translation(
            audio_bytes=audio_bytes,
            mime_type="audio/mp4",
            keys=keys,
            preferred_model=model,
            quota_pool=_QUOTA_POOL,
        )
        if not result["ok"]:
            self._send_json(
                504 if result.get("error_kind") == "timeout" else 502,
                {
                    "error": result.get("error"),
                    "error_kind": result.get("error_kind"),
                    "gemini_ms": result.get("total_ms", 0),
                    "ffmpeg_ms": round(ffmpeg_ms),
                    "audio_kb": audio_kb,
                    "model": result.get("model", model),
                    "endpoint_used": result.get("endpoint_used", "ai_studio"),
                    "key_slot": result.get("key_slot", 0),
                    "pool_health": _QUOTA_POOL.health_snapshot(keys),
                },
            )
            return

        _DISK_CACHE.put(
            cache_key,
            {
                "detected_language": result["detected_language"],
                "skip_reason": result["skip_reason"],
                "cues": result["cues"],
                "model": result["model"],
                "saved_at": int(time.time()),
            },
        )
        self._send_json(
            200,
            {
                "skip_reason": result["skip_reason"],
                "detected_language": result["detected_language"],
                "cues": result["cues"],
                "audio_kb": audio_kb,
                "audio_bitrate": used_bitrate,
                "ffmpeg_ms": round(ffmpeg_ms),
                "gemini_ms": result["total_ms"],
                "ttfc_ms": result["ttfc_ms"],
                "total_ms": result["total_ms"],
                "cache_hit": False,
                "thought_tokens": result["thought_tokens"],
                "thinking_mode": result["thinking_mode"],
                "endpoint_used": result["endpoint_used"],
                "model": result["model"],
                "key_slot": result["key_slot"],
                "key_source": key_source,
                "pool_health": _QUOTA_POOL.health_snapshot(keys),
            },
        )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Run IGReelsJordanSub v3.0 Streaming Lab server.")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8766)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.host not in ALLOWED_HOST_PREFIXES:
        print(f"Refusing to bind to non-local host {args.host!r}.", file=sys.stderr)
        return 2

    ffmpeg_bin = find_ffmpeg()
    keys, key_source = bench.resolve_api_keys()
    egress = get_egress_status(force=True)

    print("IGReelsJordanSub Live Streaming Lab v3.0")
    print(f"  URL:       http://{args.host}:{args.port}")
    print(f"  Egress:    {egress.get('mode')} (ip={egress.get('ip')}, loc={egress.get('loc')}, warp={egress.get('warp')})")
    print(f"  Transport: IPv4 Keep-Alive Pool + SSE NDJSON Streaming (stall guard={bench.DEFAULT_FIRST_BYTE_TIMEOUT:.1f}s)")
    print(f"  Audio:     mono 16kHz {DEFAULT_AUDIO_BITRATE} AAC (<=90s, <=6MB)")
    print(f"  ffmpeg:    {'OK (' + ffmpeg_bin + ')' if ffmpeg_bin else 'MISSING'}")
    print(f"  Keys:      {len(keys)} key(s) from {key_source}")
    print(f"  DiskCache: {_DISK_CACHE.count()} cached video(s)")
    print(f"  Default:   {ALLOWED_MODELS[0]} (level_minimal -> budget_zero -> omitted)")
    print("  Ctrl+C to stop.\n", flush=True)

    server = http.server.ThreadingHTTPServer((args.host, args.port), LiveLabHandler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
