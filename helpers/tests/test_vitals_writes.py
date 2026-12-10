"""The vitals writers' renames on Windows, with made-up readings only. Python's own library only:

    python -m unittest discover -s <helpers>/tests -t <helpers>/tests

On Windows a rename onto a file is refused while another program holds that file open, as the
vitals reader and the status line each do for a moment when they read readings.json. Each test
holds the file open with open(), as those readers do, in a temporary data folder of its own.
"""

from __future__ import annotations

import importlib.util
import io
import json
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
HELPERS = Path(__file__).resolve().parent.parent


def load(name: str):
    spec = importlib.util.spec_from_file_location(name + "_under_test", HELPERS / (name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


vitals = load("vitals_helper")
doctor = load("doctor")


def strays(folder: Path) -> list:
    return sorted(p.name for p in folder.iterdir() if p.name.endswith(".tmp"))


@unittest.skipUnless(sys.platform == "win32", "a rename refused while a reader holds the file: Windows only")
class HeldFile(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.data = Path(self.tmp.name) / "data"
        self.data.mkdir()
        (self.data / "set-up.json").write_text('{"format":1,"at":0}', encoding="ascii")
        self.readings = self.data / "readings.json"
        self.readings.write_text(json.dumps({"week": {"value": 22, "unit": "%", "read": 1}}), encoding="utf-8")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def hold(self, path: Path, seconds: float):
        reader = open(path, encoding="utf-8")
        timer = threading.Timer(seconds, reader.close)
        timer.start()
        return reader, timer

    def test_reader_lets_go_after_100_ms(self) -> None:
        reader, timer = self.hold(self.readings, 0.1)
        try:
            vitals.write_entries(self.data, {"context": {"value": 61000, "unit": "tokens", "read": 2}})
        finally:
            timer.cancel()
            reader.close()
        got = json.loads(self.readings.read_text(encoding="utf-8"))
        self.assertEqual(got["context"]["value"], 61000)
        self.assertEqual(got["week"]["value"], 22, "the other writer's entry stays")
        self.assertEqual(strays(self.data), [])

    def test_reader_holds_it_the_whole_retry_time(self) -> None:
        reader, timer = self.hold(self.readings, 2.0)
        try:
            began = time.monotonic()
            with self.assertRaises(PermissionError):
                vitals.write_entries(self.data, {"context": {"value": 1, "unit": "tokens", "read": 2}})
            self.assertLess(time.monotonic() - began, 1.5, "about 0.2 s of tries, then it gives up")
            self.assertEqual(strays(self.data), [])
            # the reader run as a whole reports it the way it reports any failure: one log line,
            # exit 0, nothing left behind
            disk = Path(self.tmp.name) / "disk"
            disk.mkdir()
            rows = json.dumps({"rows": [{"name": "Scratch", "kind": "disk", "path": str(disk)}]})
            old_in = sys.stdin
            sys.stdin = io.StringIO(rows)
            try:
                code = vitals.main([str(self.data)])
            finally:
                sys.stdin = old_in
        finally:
            timer.cancel()
            reader.close()
        self.assertEqual(code, 0)
        log = (self.data / "vitals-helper-log.txt").read_text(encoding="utf-8")
        self.assertIn("the vitals reader failed:", log)
        self.assertEqual(strays(self.data), [])
        self.assertNotIn("Scratch", json.loads(self.readings.read_text(encoding="utf-8")))

    def test_doctor_report_lets_go_and_holds(self) -> None:
        target = self.data / "doctor.json"
        target.write_text("{}", encoding="utf-8")
        reader, timer = self.hold(target, 0.1)
        try:
            doctor.write_report(self.data, {"python": "3.12"})
        finally:
            timer.cancel()
            reader.close()
        self.assertEqual(json.loads(target.read_text(encoding="utf-8")), {"python": "3.12"})
        self.assertEqual(strays(self.data), [])
        reader, timer = self.hold(target, 2.0)
        try:
            with self.assertRaises(PermissionError):
                doctor.write_report(self.data, {"python": "3.13"})
        finally:
            timer.cancel()
            reader.close()
        self.assertEqual(strays(self.data), [])


if __name__ == "__main__":
    unittest.main()
