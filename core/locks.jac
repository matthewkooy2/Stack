"""Write turns, split by what they protect (issue #108).

Data correctness never depends on these locks: every write runs in a SERIALIZABLE
transaction and the runtime re-runs a request on a serialization conflict. The
locks only order work so that read-modify-write sequences (revision checks,
client_id de-duplication, leases) rarely conflict, and so unrelated work never
waits in one line.

    sweep()        background loops over every account (agent, resume and notification
                   claims, the daily feed refresh, schedules). User requests never take it.
    account(id)    one per account: that account's own writes, including worker calls
                   acting for it. Accounts never wait on each other.
    collector()    job collection only (discovery claim, complete, manage, analyze).
                   It is never shared with account, agent or sweep work.
    cache()        the in-memory catalog view. Innermost: hold it only for short reads
                   and swaps, and take no other lock while holding it.

Acquisition order is sweep -> account -> cache, and collector -> cache. No account
or sweep path takes collector(), and nothing takes sweep() or account() while
holding cache(). Keep this order so the locks cannot deadlock.

sweep(), account() and collector() are shared turns (core/shared_locks.py): they
order work across every API process on the same database, using Postgres advisory
locks. That lets the old and new API copies overlap during a blue-green deploy.
cache() stays a threading lock because each process has its own catalog view."""
import from threading { RLock }
import from core.shared_locks { turn, SharedTurn }

glob _cache: RLock = RLock();

def sweep -> SharedTurn { return turn("sweep"); }
def collector -> SharedTurn { return turn("collector"); }
def cache -> RLock { return _cache; }

"""The write turn for one account; the caller's own account when owner is empty."""
def account(owner: str = "") -> SharedTurn {
    return turn("account:" + (owner or jid(root)));
}
