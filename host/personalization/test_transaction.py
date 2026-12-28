"""Connection boundary tests: no production store, identity, or route."""
import sqlite3
import unittest

from transaction import TransactionBoundaryError, worker_write


class TransactionTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("PRAGMA foreign_keys=ON")
        self.db.execute("CREATE TABLE parent (id INTEGER PRIMARY KEY)")
        self.db.execute("""CREATE TABLE child (id INTEGER PRIMARY KEY REFERENCES
            parent(id) DEFERRABLE INITIALLY DEFERRED)""")
        self.db.execute("CREATE TABLE marker (id INTEGER PRIMARY KEY)")

    def count(self, table):
        return self.db.execute("SELECT COUNT(*) FROM " + table).fetchone()[0]

    def test_owner_commits_all_adapter_rows_on_same_connection(self):
        with worker_write(self.db) as db:
            self.assertIs(db, self.db)
            self.assertTrue(db.in_transaction)
            db.execute("INSERT INTO child VALUES(1)")
            db.execute("INSERT INTO parent VALUES(1)")
            db.execute("INSERT INTO marker VALUES(1)")
        self.assertFalse(self.db.in_transaction)
        self.assertEqual([self.count(t) for t in ("parent", "child", "marker")], [1, 1, 1])

    def test_outer_rollback_and_deferred_fk_failure_leave_no_rows(self):
        with self.assertRaises(RuntimeError):
            with worker_write(self.db) as db:
                db.execute("INSERT INTO parent VALUES(1)")
                db.execute("INSERT INTO marker VALUES(1)")
                raise RuntimeError("fixture_abort")
        with self.assertRaises(sqlite3.IntegrityError):
            with worker_write(self.db) as db:
                db.execute("INSERT INTO child VALUES(9)")
                db.execute("INSERT INTO marker VALUES(9)")
        self.assertFalse(self.db.in_transaction)
        self.assertEqual([self.count(t) for t in ("parent", "child", "marker")], [0, 0, 0])

    def test_adapter_cannot_commit_even_if_it_swallows_denial(self):
        def nested_context(db):
            with db:
                db.execute("INSERT INTO marker VALUES(2)")
        controls = [
            lambda db: db.commit(),
            lambda db: db.rollback(),
            lambda db: db.execute("COMMIT"),
            lambda db: db.execute("SAVEPOINT inner"),
            lambda db: db.executescript("INSERT INTO marker VALUES(2);"),
            lambda db: db.execute("ATTACH DATABASE ':memory:' AS other"),
            nested_context,
        ]
        for control in controls:
            with self.subTest(control=control):
                with self.assertRaisesRegex(TransactionBoundaryError, "adapter_transaction_control"):
                    with worker_write(self.db) as db:
                        db.execute("INSERT INTO marker VALUES(1)")
                        try:
                            control(db)
                        except sqlite3.DatabaseError:
                            pass
                self.assertFalse(self.db.in_transaction)
                self.assertEqual(self.count("marker"), 0)
        # Guard removal leaves the connection usable for the next owner call.
        with worker_write(self.db) as db:
            db.execute("INSERT INTO marker VALUES(3)")
        self.assertEqual(self.count("marker"), 1)

    def test_existing_transaction_is_not_taken_over(self):
        self.db.execute("BEGIN IMMEDIATE")
        self.db.execute("INSERT INTO marker VALUES(1)")
        with self.assertRaisesRegex(TransactionBoundaryError, "nested_worker_transaction"):
            with worker_write(self.db):
                self.fail("unexpected nested transaction")
        self.assertTrue(self.db.in_transaction)
        self.db.rollback()
        self.assertEqual(self.count("marker"), 0)

    def test_requires_foreign_keys(self):
        self.db.execute("PRAGMA foreign_keys=OFF")
        with self.assertRaisesRegex(TransactionBoundaryError, "foreign_keys_required"):
            with worker_write(self.db):
                self.fail("foreign keys were disabled")


if __name__ == "__main__":
    unittest.main()
