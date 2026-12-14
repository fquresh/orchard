import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

import orchard


class Reports(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "fleet.json"
        override = patch.object(orchard, "REPORT", self.path)
        override.start()
        self.addCleanup(override.stop)
        self.now = int(time.time() * 1000)
        self.data = {
            "schema": "orchard.fleet.v1", "captured_ms": self.now, "changes": [],
            "devices": [{"device": 1, "live": True, "unreadable_entities": 0, "snapshot": {"agents": [
                {"state": "needs_input", "provider": "hermes", "project": 1, "title": "PRIVATE"},
                {"state": "idle", "dormant": True, "provider": "PRIVATE", "project": 2},
            ]}}, {"device": 2, "live": False, "last_known": {"agents": [{"state": "failed"}]}}],
        }
        self.write()

    def write(self):
        self.path.write_text(json.dumps(self.data))
        self.path.chmod(0o600)

    def test_redaction(self):
        result = orchard.query("orchard_status", {})
        self.assertNotIn("PRIVATE", json.dumps(result))
        self.assertTrue(result["devices"][0]["agents"][1]["dormant"])
        self.assertEqual(result["devices"][1], {"device": 2, "live": False})
        attention = orchard.query("orchard_attention", {})
        self.assertEqual(len(attention["devices"][0]["agents"]), 1)

    def test_snapshot_scoped(self):
        args = {"device": 1, "project": 1, "captured_ms": self.now}
        self.assertEqual(len(orchard.query("orchard_project", args)["devices"][0]["agents"]), 1)
        args["captured_ms"] -= 1
        self.assertIn("error", orchard.query("orchard_project", args))

    def test_reject(self):
        self.assertIn("error", orchard.query("orchard_status", {"host": "worker"}))
        self.path.chmod(0o644)
        self.assertIn("error", orchard.query("orchard_status", {}))
        self.data["captured_ms"] -= 50000
        self.write()
        self.assertIn("error", orchard.query("orchard_status", {}))
        self.path.write_text("{")
        self.assertIn("error", orchard.query("orchard_status", {}))
        self.path.unlink()
        self.assertIn("error", orchard.query("orchard_status", {}))

    def test_validate_before_read(self):
        self.assertEqual(orchard.query("orchard_status", None), orchard.query("orchard_status", {}))
        self.path.unlink()
        bad = [("unknown", {}), ("orchard_status", []), ("orchard_attention", False),
               ("orchard_status", {"host": "worker"}), ("orchard_changes", ""),
               ("orchard_changes", {"since_minutes": 1, "extra": 2}), ("orchard_project", None),
               ("orchard_project", {"device": True, "project": 1, "captured_ms": self.now}),
               ("orchard_project", {"device": 1, "project": 0, "captured_ms": self.now})]
        bad.extend(("orchard_changes", {"since_minutes": value})
                   for value in (None, True, 0, -1, 10081, "1", 1.0))
        with patch.object(orchard, "_read") as read:
            for tool, args in bad:
                with self.subTest(tool=tool, args=args):
                    self.assertEqual(orchard.query(tool, args), {"error": "Unexpected tool or arguments."})
            read.assert_not_called()

    def test_changes(self):
        event = {"kind": "context_pressure", "device": 1, "project": 2, "provider": "hermes",
                 "after": "working", "pressure": "critical", "at_ms": self.now - 60000}
        self.data["changes"] = [
            {"after": "ended", "at_ms": self.now - 60001},
            dict(event, title="PRIVATE", command="PRIVATE", session_id="PRIVATE"),
            {"before": "PRIVATE", "after": "PRIVATE", "kind": "PRIVATE", "provider": "PRIVATE",
             "pressure": "PRIVATE", "at_ms": self.now, "prompt": "PRIVATE"},
        ]
        self.write()
        result = orchard.query("orchard_changes", {"since_minutes": 1})
        self.assertEqual(result["changes"], [
            event, {"before": "unknown", "after": "unknown", "provider": "other", "at_ms": self.now}])
        self.assertNotIn("PRIVATE", json.dumps(result))
        self.assertEqual(len(orchard.query("orchard_changes", None)["changes"]), 3)

    def test_pressure_and_collisions(self):
        snapshot = self.data["devices"][0]["snapshot"]
        counts = {"overlapping_files": 0, "shared_workspace": 1, "same_branch": 2}
        snapshot["collisions"] = dict(counts, branch="PRIVATE")
        snapshot["agents"][0]["context_pressure"] = "high"
        snapshot["agents"][1]["context_pressure"] = "PRIVATE"
        self.write()
        for tool in ("orchard_status", "orchard_attention"):
            result = orchard.query(tool, {})
            device = result["devices"][0]
            self.assertEqual(device["collisions"], counts)
            self.assertEqual(device["agents"][0]["context_pressure"], "high")
            self.assertNotIn("PRIVATE", json.dumps(result))
        snapshot["collisions"]["same_branch"] = -1
        self.write()
        self.assertIn("error", orchard.query("orchard_status", {}))

    def test_directory_permissions(self):
        self.path.parent.chmod(0o777)
        try:
            self.assertIn("error", orchard.query("orchard_status", {}))
        finally:
            self.path.parent.chmod(0o700)
        self.assertIn("devices", orchard.query("orchard_status", {}))

    def test_clock_skew(self):
        with patch.object(orchard.time, "time", return_value=self.now / 1000):
            self.data["captured_ms"] = self.now + 2000
            self.write()
            self.assertIn("devices", orchard.query("orchard_status", {}))
            self.data["captured_ms"] = self.now + 10000
            self.write()
            self.assertIn("error", orchard.query("orchard_status", {}))

    def test_orchard_home(self):
        with patch.dict(os.environ, ORCHARD_HOME=str(self.path.parent / "unused")):
            self.assertEqual(orchard._report_path(), self.path)
            with patch.object(orchard, "REPORT", orchard._DEFAULT_REPORT):
                os.environ["ORCHARD_HOME"] = str(self.path.parent)
                self.assertIn("devices", orchard.query("orchard_status", {}))
                os.environ["ORCHARD_HOME"] = ""
                self.assertEqual(orchard._report_path(), orchard.REPORT)

    def test_registered_handlers(self):
        handlers = {}
        schemas = {}

        class Context:
            def register_tool(self, **kwargs):
                schemas[kwargs["name"]] = kwargs["schema"]["parameters"]
                handlers[kwargs["name"]] = kwargs["handler"]

        orchard.register(Context())
        self.assertEqual(schemas["orchard_changes"]["properties"]["since_minutes"],
                         {"type": "integer", "minimum": 1, "maximum": 10080})
        self.assertEqual(schemas["orchard_changes"]["required"], [])
        self.assertEqual(set(handlers), set(orchard.TOOLS))
        self.assertEqual(json.loads(handlers["orchard_changes"]({}))["changes"], [])
        self.assertIn("devices", json.loads(handlers["orchard_status"]({})))


if __name__ == "__main__":
    unittest.main()
