"""Overflow GPU warming (#191) against a real loopback HTTP server; no Jac runtime needed."""
from contextlib import contextmanager, redirect_stdout
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
import socket
import threading
import unittest
from unittest.mock import patch

from agents import overflow_warm as warm


@contextmanager
def endpoint(status=200, hold=None):
    """An OpenAI-compatible stand-in that records requests; `hold` keeps responses waiting."""
    requests = []
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args): pass
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            requests.append((self.path, body, dict(self.headers)))
            if hold is not None: hold.wait(10)
            reply = json.dumps({'id': 'x', 'model': 'm', 'choices': [{'finish_reason': 'length',
                                'message': {'role': 'assistant', 'content': 'o'}}]}).encode()
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
    try: yield server.server_port, requests
    finally:
        if hold is not None: hold.set()
        server.shutdown(); server.server_close(); thread.join(2)


def spill(port, **changes):
    # The shape local_model.overflow() returns for an https base URL.
    return {'base': f'https://127.0.0.1:{port}', 'prefix': '/v2/endpoint/openai/v1', 'model': 'qwen3-4b-instruct',
            'key': 'overflow-key', 'timeout': 5, 'local_timeout': 40, 'local_in_flight': 2, **changes}


def closed_port():
    probe = socket.socket(); probe.bind(('127.0.0.1', 0)); port = probe.getsockname()[1]; probe.close()
    return port


class OverflowWarm(unittest.TestCase):
    def setUp(self):
        warm._in_flight, warm._last_ping, warm._pinging = 0, None, False
        env = patch.dict(os.environ, {'STACK_OVERFLOW_WARM_AT': '', 'STACK_OVERFLOW_WARM_QUEUE': '',
                                      'STACK_OVERFLOW_WARM_INTERVAL': ''})
        env.start(); self.addCleanup(env.stop)
        # The overflow is https in production; the fixture serves plain HTTP on loopback.
        plain = patch.object(warm, 'HTTPSConnection', HTTPConnection); plain.start(); self.addCleanup(plain.stop)
        self.log = io.StringIO()
        quiet = redirect_stdout(self.log); quiet.__enter__(); self.addCleanup(quiet.__exit__, None, None, None)

    def finish(self, thread):
        self.assertIsNotNone(thread); thread.join(5); self.assertFalse(thread.is_alive())

    def test_defaults_and_bounds(self):
        self.assertEqual(warm.settings(), {'warm_at': 2, 'warm_queue': 3, 'interval': 60})
        with patch.dict(os.environ, {'STACK_OVERFLOW_WARM_AT': '0', 'STACK_OVERFLOW_WARM_QUEUE': 'many',
                                     'STACK_OVERFLOW_WARM_INTERVAL': '1'}):
            self.assertEqual(warm.settings(), {'warm_at': 0, 'warm_queue': 3, 'interval': 10})

    def test_ping_is_one_token_with_the_overflow_key_model_and_no_user_content(self):
        with endpoint() as (port, requests):
            self.finish(warm.queued(spill(port), 3))
        self.assertEqual(len(requests), 1)
        path, body, headers = requests[0]
        self.assertEqual(path, '/v2/endpoint/openai/v1/chat/completions')
        self.assertEqual(headers['Authorization'], 'Bearer overflow-key')
        self.assertEqual(body, {'model': 'qwen3-4b-instruct', 'messages': [{'role': 'user', 'content': 'ok'}],
                                'max_tokens': 1, 'temperature': 0, 'stream': False})
        record = json.loads(self.log.getvalue().strip().splitlines()[-1])
        self.assertEqual((record['event'], record['reason'], record['level'], record['status'], record['error']),
                         ('warm_ping', 'queue', 3, 200, None))
        self.assertNotIn('overflow-key', self.log.getvalue())
        self.assertNotIn(str(port), self.log.getvalue())

    def test_local_requests_warm_once_per_interval_at_the_threshold(self):
        with endpoint() as (port, requests):
            config = spill(port)
            self.assertIsNone(warm.local_started(config))   # one in flight: below the threshold
            thread = warm.local_started(config)             # two in flight: warm
            self.finish(thread)
            warm.local_finished(); warm.local_finished()
            self.assertEqual(warm._in_flight, 0)
            # Busy again within the interval: no second ping.
            warm.local_started(config)
            self.assertIsNone(warm.local_started(config))
            warm.local_finished(); warm.local_finished()
            # Once the interval has passed, the next busy moment pings again.
            warm._last_ping -= 61
            warm.local_started(config)
            self.finish(warm.local_started(config))
            warm.local_finished(); warm.local_finished()
        self.assertEqual(len(requests), 2)
        self.assertTrue(all(json.loads(line)['reason'] == 'local_in_flight' for line in self.log.getvalue().splitlines()))

    def test_queue_threshold(self):
        with endpoint() as (port, requests):
            self.assertIsNone(warm.queued(spill(port), 0))
            self.assertIsNone(warm.queued(spill(port), 2))
            self.finish(warm.queued(spill(port), 3))
            self.assertIsNone(warm.queued(spill(port), 9))  # within the interval
        self.assertEqual(len(requests), 1)

    def test_nothing_without_an_overflow_key_or_with_triggers_off(self):
        # local_model.overflow() returns None without STACK_OVERFLOW_API_KEY.
        self.assertIsNone(warm.queued(None, 50))
        warm.local_started(None); self.assertIsNone(warm.local_started(None))
        warm.local_finished(); warm.local_finished()
        with endpoint() as (port, requests), patch.dict(os.environ, {'STACK_OVERFLOW_WARM_AT': '0',
                                                                     'STACK_OVERFLOW_WARM_QUEUE': '0'}):
            for _ in range(3): self.assertIsNone(warm.local_started(spill(port)))
            for _ in range(3): warm.local_finished()
            self.assertIsNone(warm.queued(spill(port), 50))
        self.assertEqual(requests, [])
        self.assertIsNone(warm._last_ping)

    def test_threshold_never_exceeds_the_local_slot_limit(self):
        # With one local slot, the second request skips the local GPU, so warm at the first.
        with endpoint() as (port, requests):
            self.finish(warm.local_started(spill(port, local_in_flight=1)))
            warm.local_finished()
        self.assertEqual(len(requests), 1)

    def test_failing_pings_never_raise_and_free_the_next_interval(self):
        for status in (500, 401):
            warm._last_ping = None
            with endpoint(status=status) as (port, requests):
                self.finish(warm.queued(spill(port), 3))
            self.assertEqual(len(requests), 1)
            self.assertEqual(json.loads(self.log.getvalue().splitlines()[-1])['status'], status)
        warm._last_ping = None
        self.finish(warm.queued(spill(closed_port()), 3))
        record = json.loads(self.log.getvalue().splitlines()[-1])
        self.assertEqual((record['status'], record['error']), (None, 'ConnectionRefusedError'))
        self.assertFalse(warm._pinging)
        # A malformed configuration fails inside the background thread, not in the caller.
        warm._last_ping = None
        self.finish(warm.queued({'base': 'https://127.0.0.1:1'}, 3))
        self.assertEqual(json.loads(self.log.getvalue().splitlines()[-1])['error'], 'KeyError')

    def test_no_second_ping_while_one_waits_for_a_cold_worker(self):
        hold = threading.Event()
        with endpoint(hold=hold) as (port, requests):
            thread = warm.queued(spill(port), 3)
            warm._last_ping -= 61   # interval over, but the first ping is still waiting
            self.assertIsNone(warm.queued(spill(port), 3))
            hold.set(); self.finish(thread)
            warm._last_ping -= 61
            self.finish(warm.queued(spill(port), 3))
        self.assertEqual(len(requests), 2)

    def test_local_finished_never_goes_negative(self):
        warm.local_finished(); warm.local_finished()
        self.assertEqual(warm._in_flight, 0)


if __name__ == '__main__':
    unittest.main()
