"""Write turns shared by every API process that uses the same database (#108, #110).

A turn is two locks taken in order:

1. A threading.RLock, so threads inside one process take turns cheaply.
2. A Postgres session advisory lock, so separate processes take turns too. This is
   what lets the old and new API copies overlap safely during a blue-green deploy.

Only the outermost entry on a thread touches Postgres; nested entries just count.
Each process uses one dedicated lock connection. Lock calls never block on it: they
use pg_try_advisory_lock and poll, so one thread waiting for a turn cannot stop
another thread in the same process from releasing a different turn.

Data correctness does not depend on these locks. Every write still runs in a
SERIALIZABLE transaction that the runtime retries on conflict. The locks keep
read-modify-write sequences from conflicting often. So if Postgres is not
configured or the lock connection fails, a turn falls back to the in-process lock
alone (today's behavior) and logs a warning, rather than failing the request.

Set STACK_SHARED_LOCKS=0 to use in-process locks only.
"""
import hashlib
import logging
import os
import threading
import time

log = logging.getLogger(__name__)

_POLL_FIRST = 0.005
_POLL_MAX = 0.1
_RETRY_AFTER_FAILURE = 30.0


def lock_key(name):
    """A stable signed 64-bit advisory lock key for a turn name."""
    digest = hashlib.sha256(("stack-turn:" + name).encode()).digest()
    return int.from_bytes(digest[:8], "big", signed=True)


def _truthy(value):
    return value in (True, 1, "t", "true", "1")


def _open_store():
    """A dedicated connection to the database the runtime uses, or None."""
    from jaclang.server.shared_store import shared_store

    shared = shared_store()
    conninfo = getattr(shared, "conninfo", None)
    if conninfo is None:
        return None
    from jaclang.data.store import PgStore

    return PgStore(conninfo=conninfo, ensure_cb=getattr(shared, "ensure_cb", None))


class PostgresBackend:
    """Takes and releases advisory locks on one connection per process."""

    def __init__(self, open_store=_open_store, clock=time.monotonic):
        self._open_store = open_store
        self._clock = clock
        self._guard = threading.Lock()
        self._store = None
        self._unavailable_until = 0.0
        self._warned = False

    def reset(self):
        """Forget the connection, for example in a forked child process."""
        self._guard = threading.Lock()
        self._store = None
        self._unavailable_until = 0.0

    def _degrade(self, reason):
        self._store = None
        self._unavailable_until = self._clock() + _RETRY_AFTER_FAILURE
        if not self._warned:
            self._warned = True
            log.warning("Shared write turns unavailable, using in-process locks only: %s", reason)

    def _query(self, sql, key):
        """Run one lock statement; None means the shared lock is unavailable."""
        with self._guard:
            if self._store is None:
                if self._clock() < self._unavailable_until:
                    return None
                try:
                    self._store = self._open_store()
                except Exception as error:  # noqa: BLE001 - degrade, never fail a request
                    self._degrade(repr(error))
                    return None
                if self._store is None:
                    self._degrade("no Postgres database is configured")
                    return None
            try:
                rows = self._store.rows(sql, {"k": str(key)})
            except Exception as error:  # noqa: BLE001
                self._degrade(repr(error))
                return None
            if self._warned:
                self._warned = False
                log.warning("Shared write turns restored")
            return _truthy(rows[0][0]) if rows else False

    def acquire(self, key):
        """Wait for the advisory lock. False means only the local lock is held."""
        delay = _POLL_FIRST
        while True:
            held = self._query("SELECT pg_try_advisory_lock(CAST(:k AS bigint))", key)
            if held is None:
                return False
            if held:
                return True
            time.sleep(delay)
            delay = min(delay * 2, _POLL_MAX)

    def release(self, key, name):
        released = self._query("SELECT pg_advisory_unlock(CAST(:k AS bigint))", key)
        if released is False:
            # The lock connection was replaced while the turn was held, so Postgres
            # already dropped the lock. SERIALIZABLE transactions still protect data.
            log.warning("Write turn %s was no longer held in Postgres", name)


class LocalBackend:
    """In-process locks only."""

    def acquire(self, key):
        return False

    def release(self, key, name):
        pass

    def reset(self):
        pass


class SharedTurn:
    """A re-entrant write turn held across threads and API processes."""

    def __init__(self, name, backend):
        self.name = name
        self.key = lock_key(name)
        self._backend = backend
        self._local = threading.RLock()
        self._depth = 0
        self._shared = False

    def __enter__(self):
        self._local.acquire()
        try:
            if self._depth == 0:
                self._shared = self._backend.acquire(self.key)
            self._depth += 1
        except BaseException:
            self._local.release()
            raise
        return self

    def __exit__(self, kind, value, traceback):
        try:
            self._depth -= 1
            if self._depth == 0 and self._shared:
                self._shared = False
                self._backend.release(self.key, self.name)
        finally:
            self._local.release()
        return False


def _default_backend():
    if os.environ.get("STACK_SHARED_LOCKS", "1") == "0":
        return LocalBackend()
    return PostgresBackend()


_backend = _default_backend()
_registry = threading.Lock()
_turns = {}


def turn(name: str) -> SharedTurn:
    """The write turn for a name. The same name always returns the same turn."""
    with _registry:
        found = _turns.get(name)
        if found is None:
            found = SharedTurn(name, _backend)
            _turns[name] = found
        return found


def _after_fork():
    # A child must not reuse the parent's connection or its held turns.
    global _registry
    _registry = threading.Lock()
    _turns.clear()
    _backend.reset()


if hasattr(os, "register_at_fork"):
    os.register_at_fork(after_in_child=_after_fork)
