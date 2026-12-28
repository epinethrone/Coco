"""Shared worker transaction boundary (G2/G3 scaffolding, not activated).

This is a connection-level building block for the existing host worker. It
creates no connection, tables, scope, keys, API or standalone store. The
canonical repository owner will use it after G1 on an exclusively owned,
foreign-key-enabled SQLite connection; adapters borrow that connection.
The SQLite authorizer catches accidental transaction-control SQL, including
nested context managers and executescript. It is not a sandbox for malicious
Python/SQL and must never be treated as an authorization or epoch check.
"""
from contextlib import contextmanager
import sqlite3


class TransactionBoundaryError(RuntimeError):
    """Fixed diagnostic only; never include statements or private payloads."""


_CONTROL = frozenset((sqlite3.SQLITE_TRANSACTION, sqlite3.SQLITE_SAVEPOINT,
                      sqlite3.SQLITE_ATTACH, sqlite3.SQLITE_DETACH))


@contextmanager
def worker_write(db: sqlite3.Connection):
    """Own one BEGIN IMMEDIATE on the supplied worker connection.

    The caller owns the connection and its authorizer for the entire lifetime
    of this context. No pre-existing custom authorizer, concurrent sharing,
    adapter-controlled SQL, executescript, or external I/O inside this
    boundary. In particular, adapters must not change the connection
    configuration/authorizer or independently begin/commit/rollback.
    Migrations and clock/nonce reservations are separate *owner* transactions
    on the same connection, never nested inside a failed operation. This
    helper deliberately has no scope or wire policy: the approved repository
    must enforce it inside the transaction.
    """
    if db.in_transaction:
        raise TransactionBoundaryError("nested_worker_transaction")
    if db.execute("PRAGMA foreign_keys").fetchone()[0] != 1:
        raise TransactionBoundaryError("foreign_keys_required")

    denied = False

    def guard(action, _a, _b, _database, _trigger):
        nonlocal denied
        if action in _CONTROL:
            denied = True
            return sqlite3.SQLITE_DENY
        return sqlite3.SQLITE_OK

    db.execute("BEGIN IMMEDIATE")
    try:
        # Install only after owner BEGIN; remove only for owner COMMIT/ROLLBACK.
        db.set_authorizer(guard)
        try:
            yield db
            if denied or not db.in_transaction:
                raise TransactionBoundaryError("adapter_transaction_control")
        finally:
            db.set_authorizer(None)
        db.execute("COMMIT")
    except BaseException:
        # Also remove if setting the guard failed. An already-rolled-back
        # transaction cannot be committed. Never swallow the original error.
        db.set_authorizer(None)
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise
