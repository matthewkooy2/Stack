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
# A turn waits at most this long for another process before continuing with only
# the in-process lock. A request may sit inside a database transaction while it
# waits, so an unbounded wait could outlast the server's transaction timeouts.
_MAX_WAIT = 30.0


def lock_key(name):
    """A stable signed 64-bit advisory lock key for a turn name."""
    digest = hashlib.sha256(("stack-turn:" + name).encode()).digest()
    return int.from_bytes(digest[:8], "big", signed=True)


def _truthy(value):
    return value in (True, 1, "t", "true", "1")


class _Connection:
    """A plain wire connection, outside the runtime's store and pool."""

    def __init__(self, conn):
        self._conn = conn

    def rows(self, sql, params):
        return self._conn.run(sql, **params) or []

    def close(self):
        self._conn.close()


def _open_store():
    """A new connection to the database the runtime uses, or None.

    This deliberately avoids PgStore: its pool checkout, schema readiness and
    reconnect callback can provision, restart or reap the runtime's own database
    sessions. The lock connection only ever runs advisory lock statements.
    """
    from jaclang.server.shared_store import shared_store

    info = getattr(shared_store(), "conninfo", None)
    if info is None:
        return None
    from jaclang.data.pgload import connect

    return _Connection(connect(
        info.user,
        host=info.host or None,
        port=info.port,
        unix_socket_dir=info.unix_socket_dir,
        database=info.database,
        password=info.password or None,
        timeout=10,
        startup_params={"application_name": "stack-write-turns"},
    ))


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
        # Closing the connection also releases any advisory locks it still holds,
        # so a later connection cannot end up waiting on this one.
        store, self._store = self._store, None
        if store is not None:
            try:
                store.close()
            except Exception:  # noqa: BLE001
                pass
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

    def acquire(self, key, name=""):
        """Wait for the advisory lock. False means only the local lock is held."""
        delay = _POLL_FIRST
        deadline = self._clock() + _MAX_WAIT
        while True:
            held = self._query("SELECT pg_try_advisory_lock(CAST(:k AS bigint))", key)
            if held is None:
                return False
            if held:
                return True
            if self._clock() >= deadline:
                log.warning("Write turn %s is still held by another process; continuing with the in-process lock", name)
                return False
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

    def acquire(self, key, name=""):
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
                self._shared = self._backend.acquire(self.key, self.name)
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
