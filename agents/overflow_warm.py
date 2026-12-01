"""Start the overflow GPU before local AI capacity runs out (#191).

A serverless overflow worker needs about two minutes to start from cold, close to the
overflow timeout and longer than the gateway allows for in-request coaching. When local
requests in flight or queued AI tasks reach a threshold, this sends a one-token request to
the overflow endpoint from a background thread, so a worker is starting before requests
spill. At most one ping per interval per process, and none while one is still waiting.
A ping carries no user content and never raises: if it fails, a spilled request may meet
a cold worker, as it would without warming.

Settings (0 turns a trigger off):
  STACK_OVERFLOW_WARM_AT        local requests in flight in this process (default 2,
                                at most STACK_LOCAL_MAX_IN_FLIGHT)
  STACK_OVERFLOW_WARM_QUEUE     AI tasks waiting for a worker (default 3)
  STACK_OVERFLOW_WARM_INTERVAL  seconds between pings in this process (default 60)
"""
from datetime import datetime, timezone
from http.client import HTTPSConnection
import json
import os
import threading
import time
from urllib.parse import urlsplit

_gate = threading.Lock()
_in_flight = 0
_last_ping: float | None = None
_pinging = False


def _number(name: str, fallback: int, low: int, high: int) -> int:
    try:
        value = int(os.environ.get(name, '') or fallback)
    except ValueError:
        value = fallback
    return min(high, max(low, value))


def settings() -> dict:
    return {
        'warm_at': _number('STACK_OVERFLOW_WARM_AT', 2, 0, 64),
        'warm_queue': _number('STACK_OVERFLOW_WARM_QUEUE', 3, 0, 10000),
        'interval': _number('STACK_OVERFLOW_WARM_INTERVAL', 60, 10, 3600),
    }


def local_started(spill: dict | None) -> threading.Thread | None:
    """Count one local request in flight and warm the overflow at the threshold. A threshold
    above STACK_LOCAL_MAX_IN_FLIGHT is lowered to it, since later requests skip the local GPU."""
    global _in_flight
    with _gate:
        _in_flight += 1
        level = _in_flight
    try:
        threshold = settings()['warm_at']
        limit = spill.get('local_in_flight', 0) if spill is not None else 0
        if threshold and limit:
            threshold = min(threshold, limit)
        if spill is not None and threshold and level >= threshold:
            return warm(spill, 'local_in_flight', level)
    except Exception:
        pass
    return None


def local_finished() -> None:
    global _in_flight
    with _gate:
        _in_flight = max(0, _in_flight - 1)


def queued(spill: dict | None, depth: int) -> threading.Thread | None:
    """Warm the overflow when this many AI tasks are waiting for a worker."""
    try:
        threshold = settings()['warm_queue']
        if spill is not None and threshold and depth >= threshold:
            return warm(spill, 'queue', depth)
    except Exception:
        pass
    return None


def warm(spill: dict, reason: str, level: int) -> threading.Thread | None:
    """Start one background ping, unless one started within the interval or is still waiting.
    Returns the started thread, or None."""
    global _last_ping, _pinging
    interval = settings()['interval']
    now = time.monotonic()
    with _gate:
        if _pinging or (_last_ping is not None and now - _last_ping < interval):
            return None
        _last_ping, _pinging = now, True
    thread = threading.Thread(target=_ping, args=(dict(spill), reason, level),
                              name='stack-overflow-warm', daemon=True)
    try:
        thread.start()
    except RuntimeError:
        with _gate:
            _pinging = False
        return None
    return thread


def _ping(spill: dict, reason: str, level: int) -> None:
    global _pinging
    started = time.monotonic()
    status, error = None, None
    try:
        parts = urlsplit(spill['base'])
        # Direct connection, like local inference: no proxies or redirects.
        connection = HTTPSConnection(parts.hostname, parts.port, timeout=spill['timeout'])
        try:
            body = json.dumps({
                'model': spill['model'],
                'messages': [{'role': 'user', 'content': 'ok'}],
                'max_tokens': 1,
                'temperature': 0,
                'stream': False,
            }).encode()
            connection.request('POST', spill['prefix'] + '/chat/completions', body=body, headers={
                'Content-Type': 'application/json',
                'Accept': 'application/json',
                'Authorization': 'Bearer ' + spill['key'],
            })
            response = connection.getresponse()
            response.read(4096)
            status = response.status
        finally:
            connection.close()
    except Exception as exc:
        error = type(exc).__name__
    finally:
        with _gate:
            _pinging = False
    try:
        # The key and the endpoint stay out of the log.
        print(json.dumps({
            'time': datetime.now(timezone.utc).isoformat(), 'layer': 'overflow', 'event': 'warm_ping',
            'reason': reason, 'level': level, 'status': status, 'error': error,
            'elapsed_ms': round((time.monotonic() - started) * 1000),
        }), flush=True)
    except Exception:
        pass
