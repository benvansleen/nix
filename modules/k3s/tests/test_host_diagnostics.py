import json
import runpy
import unittest
from pathlib import Path
from unittest.mock import patch

diagnostics = runpy.run_path(
    str(Path(__file__).resolve().parents[2] / "kubernetes/opencode/scripts/host_diagnostics.py")
)


class HostDiagnosticsTest(unittest.TestCase):
    def test_journal_only_returns_selected_metadata(self):
        records = [
            json.dumps(
                {
                    "_SYSTEMD_UNIT": unit,
                    "__REALTIME_TIMESTAMP": "100",
                    "PRIORITY": "4",
                    "MESSAGE": "sensitive payload",
                    "MESSAGE_ID": "unexpected field",
                    "_CMDLINE": "sensitive arguments",
                }
            )
            for unit in ("k3s.service", "other.service")
        ]
        with patch("subprocess.check_output", return_value="\n".join(records)):
            self.assertEqual(
                diagnostics["journal"](),
                [{"unit": "k3s.service", "timestamp_us": 100, "priority": 4}],
            )

    def test_failed_units_exclude_descriptions(self):
        record = {"unit": "test.service", "active": "failed", "sub": "failed"}
        reply = json.dumps([dict(record, description="private")])
        with patch("subprocess.check_output", return_value=reply):
            self.assertEqual(diagnostics["failed_units"](), [record])

    def test_missing_systemd_does_not_hide_disk_usage(self):
        with patch("subprocess.check_output", side_effect=FileNotFoundError):
            report = diagnostics["snapshot"]()
        self.assertIsNone(report["failed_units"])
        self.assertIsNone(report["journal"])
        self.assertIn("/", report["disks"])
