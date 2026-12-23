import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import importlib.util

SPEC = importlib.util.spec_from_file_location(
    "macos_system_proxy", Path(__file__).parents[1] / "macos_system_proxy.py"
)
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class ProxyHelperTests(unittest.TestCase):
    def test_set_saves_once_and_configures_http_and_https(self):
        calls = []
        def fake(args, **kwargs):
            calls.append(args)
            if "-listallnetworkservices" in args:
                return type("R", (), {"returncode": 0, "stdout": "An asterisk (*) denotes...\nWi-Fi\n*Bluetooth PAN\nUSB 10/100/1000 LAN\n", "stderr": ""})()
            if any(x.startswith("-get") for x in args):
                return type("R", (), {"returncode": 0, "stdout": "Enabled: No\nServer: \nPort: 0\n", "stderr": ""})()
            return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()
        with tempfile.TemporaryDirectory() as d:
            backup = Path(d) / "proxy.json"
            mod.set_proxy(1087, backup, fake)
            saved = json.loads(backup.read_text())
            self.assertEqual(set(saved), {"Wi-Fi", "USB 10/100/1000 LAN"})
            mod.set_proxy(1088, backup, fake)
            self.assertEqual(json.loads(backup.read_text()), saved)
            self.assertTrue(any("-setsecurewebproxy" in c for c in calls))
            self.assertTrue(any("-setwebproxy" in c for c in calls))

    def test_restore_reverts_enabled_state_and_removes_backup(self):
        calls = []
        def fake(args, **kwargs):
            calls.append(args)
            return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()
        with tempfile.TemporaryDirectory() as d:
            backup = Path(d) / "proxy.json"
            backup.write_text(json.dumps({"Wi-Fi": {
                "web": {"enabled": False, "server": "proxy.example", "port": 8080},
                "secureweb": {"enabled": True, "server": "127.0.0.1", "port": 4443}
            }}))
            mod.restore_proxy(backup, fake)
            self.assertFalse(backup.exists())
            self.assertIn(["/usr/sbin/networksetup", "-setwebproxystate", "Wi-Fi", "off"], calls)
            self.assertIn(["/usr/sbin/networksetup", "-setsecurewebproxystate", "Wi-Fi", "on"], calls)

    def test_invalid_port_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(ValueError):
                mod.set_proxy(70000, Path(d) / "proxy.json", lambda *a, **k: None)


if __name__ == "__main__":
    unittest.main()
