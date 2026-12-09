import unittest
from queueapp import validate_job, checksum, work_once, submit


class Cursor:
    def __init__(self, row):
        self.row = row

    def fetchone(self):
        return self.row


class Connection:
    def __init__(self, *rows):
        self.rows = iter(rows)
        self.calls = []

    def execute(self, query, values=None):
        self.calls.append((query, values))
        return Cursor(next(self.rows, None))


class QueueTest(unittest.TestCase):
    def test_validate(self):
        self.assertEqual(validate_job({"id": "test_1", "payload": "ż"}), ("test_1", "ż"))
        for bad in ([], {"id": "../x", "payload": "a"}, {"id": "a", "payload": False},
                    {"id": "a", "payload": "x"*1025}, {"id": "a", "payload": "\x00"},
                    {"id": "a", "payload": "\udc00"}, {"id": "a", "payload": "", "other": 1}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                validate_job(bad)

    def test_idempotency(self):
        for rows, expected in [([("x",)], 202), ([None, ("a",)], 200), ([None, ("b",)], 409)]:
            with self.subTest(expected=expected):
                self.assertEqual(submit(Connection(*rows), "x", "a"), expected)

    def test_no_result(self):
        conn = Connection(None)
        self.assertIsNone(work_once(conn))
        self.assertEqual(len(conn.calls), 1)

    def test_worker_calculates_checksum(self):
        conn = Connection(("x", "abc"))
        claimed = []
        self.assertEqual(work_once(conn, claimed=claimed.append), "x")
        self.assertEqual(claimed, ["x"])
        self.assertIn("SKIP LOCKED", conn.calls[0][0])
        self.assertEqual(conn.calls[1][1], (
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "x"))
        self.assertNotEqual(checksum("abc"), checksum("abd"))


if __name__ == "__main__":
    unittest.main()
