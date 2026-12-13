import json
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

    def test_registered_handlers(self):
        handlers = {}

        class Context:
            def register_tool(self, **kwargs):
                handlers[kwargs["name"]] = kwargs["handler"]

        orchard.register(Context())
        self.assertEqual(set(handlers), set(orchard.TOOLS))
        self.assertEqual(json.loads(handlers["orchard_changes"]({}))["changes"], [])
        self.assertIn("devices", json.loads(handlers["orchard_status"]({})))


if __name__ == "__main__":
    unittest.main()
