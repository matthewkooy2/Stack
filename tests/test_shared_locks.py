"""Shared write turns: order work across threads and across API processes.

Run: python -m unittest tests.test_shared_locks -v
Prevents duplicate records and lost revision checks when the old and new API
copies overlap during a blue-green deploy.
"""
import os
import sys
import threading
import time
import types
import unittest
from unittest.mock import patch

from core import shared_locks
from core.shared_locks import LocalBackend, PostgresBackend, SharedTurn, lock_key


class FakeDatabase:
    """Session advisory locks as Postgres keeps them: one owner session per key."""

    def __init__(self):
        self.guard = threading.Lock()
        self.owners = {}
        self.calls = []

    def session(self):
        return FakeSession(self)


class FakeSession:
    def __init__(self, database):
        self.database = database
        self.held = {}

    def rows(self, sql, params):
        key = int(params["k"])
        db = self.database
        with db.guard:
            db.calls.append((id(self), sql.split("(")[0].split()[-1], key))
            if "pg_try_advisory_lock" in sql:
                owner = db.owners.get(key)
                if owner not in (None, self):
                    return [(False,)]
                db.owners[key] = self
                self.held[key] = self.held.get(key, 0) + 1
                return [(True,)]
            if "pg_advisory_unlock" in sql:
                if not self.held.get(key):
                    return [(False,)]
                self.held[key] -= 1
                if not self.held[key]:
                    del self.held[key]
                    del db.owners[key]
                return [(True,)]
        raise AssertionError(sql)


class Turns(unittest.TestCase):
    def test_keys_are_stable_signed_64_bit_and_distinct(self):
        self.assertEqual(lock_key("sweep"), lock_key("sweep"))
        self.assertNotEqual(lock_key("account:a"), lock_key("account:b"))
        for name in ("sweep", "collector", "identity", "account:a"):
            self.assertTrue(-(2**63) <= lock_key(name) < 2**63)

    def test_same_name_returns_the_same_turn(self):
        self.assertIs(shared_locks.turn("account:a"), shared_locks.turn("account:a"))
        self.assertIsNot(shared_locks.turn("account:a"), shared_locks.turn("account:b"))

    def test_nested_entry_locks_and_unlocks_postgres_once(self):
        db = FakeDatabase()
        turn = SharedTurn("account:a", PostgresBackend(open_store=db.session))
        with turn:
            with turn:
                self.assertEqual(len(db.owners), 1)
            self.assertEqual(len(db.owners), 1)
        self.assertEqual(db.owners, {})
        self.assertEqual([call[1] for call in db.calls], ["pg_try_advisory_lock", "pg_advisory_unlock"])

    def test_second_process_waits_until_the_first_releases(self):
        db = FakeDatabase()
        blue = SharedTurn("account:a", PostgresBackend(open_store=db.session))
        green = SharedTurn("account:a", PostgresBackend(open_store=db.session))
        order = []
        held = threading.Event()
        release = threading.Event()

        def hold_blue():
            with blue:
                order.append("blue in")
                held.set()
                release.wait(5)
                order.append("blue out")

        def enter_green():
            with green:
                order.append("green in")

        first = threading.Thread(target=hold_blue)
        first.start()
        self.assertTrue(held.wait(5))
        second = threading.Thread(target=enter_green)
        second.start()
        time.sleep(0.1)
        self.assertEqual(order, ["blue in"])
        release.set()
        first.join(5)
        second.join(5)
        self.assertEqual(order, ["blue in", "blue out", "green in"])
        self.assertEqual(db.owners, {})

    def test_different_accounts_do_not_wait_on_each_other_across_processes(self):
        db = FakeDatabase()
        blue = SharedTurn("account:a", PostgresBackend(open_store=db.session))
        green = SharedTurn("account:b", PostgresBackend(open_store=db.session))
        with blue:
            entered = threading.Event()

            def enter_other():
                with green:
                    entered.set()

            worker = threading.Thread(target=enter_other)
            worker.start()
            self.assertTrue(entered.wait(2))
            worker.join(2)

    def test_threads_in_one_process_still_take_turns(self):
        db = FakeDatabase()
        turn = SharedTurn("account:a", PostgresBackend(open_store=db.session))
        inside = []
        overlaps = []

        def work():
            for _ in range(20):
                with turn:
                    inside.append(1)
                    if len(inside) > 1:
                        overlaps.append(1)
                    time.sleep(0.001)
                    inside.pop()

        threads = [threading.Thread(target=work) for _ in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(10)
        self.assertEqual(overlaps, [])
        self.assertEqual(db.owners, {})

    def test_missing_database_falls_back_to_the_local_lock(self):
        opened = []

        def no_database():
            opened.append(1)
            return None

        backend = PostgresBackend(open_store=no_database)
        turn = SharedTurn("account:a", backend)
        with self.assertNoLogs("core.shared_locks", "WARNING"):
            with turn:
                pass
            with turn:
                pass
        self.assertEqual(len(opened), 1, "an unconfigured database is not retried")

    def test_database_address_comes_only_from_jac_db_url(self):
        calls = []

        class FakePgload:
            @staticmethod
            def connect(user, **kwargs):
                calls.append((user, kwargs))
                return object()

        fake_modules = {"jaclang": types.ModuleType("jaclang"), "jaclang.data": types.ModuleType("jaclang.data"),
                        "jaclang.data.pgload": FakePgload}
        with patch.dict(sys.modules, fake_modules):
            with patch.dict(os.environ, {"JAC_DB_URL": ""}):
                self.assertIsNone(shared_locks._open_store())
            with patch.dict(os.environ, {"JAC_DB_URL": "postgresql://stack:p%40ss@db:5432/stack"}):
                self.assertIsNotNone(shared_locks._open_store())
            with patch.dict(os.environ, {"JAC_DB_URL": "sqlite:///tmp/x"}):
                with self.assertRaises(ValueError):
                    shared_locks._open_store()
        self.assertEqual(len(calls), 1)
        user, kwargs = calls[0]
        self.assertEqual(user, "stack")
        self.assertEqual((kwargs["host"], kwargs["port"], kwargs["database"], kwargs["password"]),
                         ("db", 5432, "stack", "p@ss"))

    def test_lock_query_failure_falls_back_without_failing_the_request(self):
        class Broken:
            def rows(self, sql, params):
                raise ConnectionError("connection reset")

        turn = SharedTurn("account:a", PostgresBackend(open_store=Broken))
        with self.assertLogs("core.shared_locks", "WARNING"):
            with turn:
                entered = True
        self.assertTrue(entered)

    def test_failed_connection_is_closed_so_its_locks_are_released(self):
        closed = []

        class Dropping:
            def rows(self, sql, params):
                raise ConnectionError("connection reset")

            def close(self):
                closed.append(1)

        with self.assertLogs("core.shared_locks", "WARNING"):
            with SharedTurn("account:a", PostgresBackend(open_store=Dropping)):
                pass
        self.assertEqual(closed, [1])

    def test_waiting_on_another_process_is_bounded(self):
        db = FakeDatabase()
        holder = PostgresBackend(open_store=db.session)
        self.assertTrue(holder.acquire(lock_key("account:a")))
        with patch.object(shared_locks, "_MAX_WAIT", 0.05):
            turn = SharedTurn("account:a", PostgresBackend(open_store=db.session))
            with self.assertLogs("core.shared_locks", "WARNING") as logs:
                with turn:
                    self.assertFalse(turn._shared)
        self.assertIn("account:a", "".join(logs.output))

    def test_acquire_with_timeout_behaves_like_rlock(self):
        db = FakeDatabase()
        turn = SharedTurn("account:a", PostgresBackend(open_store=db.session))
        held = threading.Event()
        release = threading.Event()

        def hold():
            with turn:
                held.set()
                release.wait(5)

        worker = threading.Thread(target=hold)
        worker.start()
        self.assertTrue(held.wait(5))
        self.assertFalse(turn.acquire(timeout=0.05))
        release.set()
        worker.join(5)
        self.assertTrue(turn.acquire(timeout=1))
        turn.release()
        self.assertEqual(db.owners, {})

    def test_local_backend_never_touches_postgres(self):
        turn = SharedTurn("sweep", LocalBackend())
        with turn:
            with turn:
                pass

    def test_errors_inside_a_turn_still_release_both_locks(self):
        db = FakeDatabase()
        turn = SharedTurn("collector", PostgresBackend(open_store=db.session))
        with self.assertRaises(ValueError):
            with turn:
                raise ValueError("boom")
        self.assertEqual(db.owners, {})
        acquired = turn._local.acquire(blocking=False)
        self.assertTrue(acquired)
        turn._local.release()


if __name__ == "__main__":
    unittest.main()
