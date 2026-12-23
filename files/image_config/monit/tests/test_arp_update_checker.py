import runpy
import subprocess
import syslog
import unittest
from pathlib import Path
from unittest.mock import patch


CHECKER = Path(__file__).resolve().parents[1] / "arp_update_checker"
WORKER = (100, 1, 120, "arp_update")


class TestArpUpdateChecker(unittest.TestCase):
    def check_tree(self, *processes, error=None):
        """Rows are (PID, parent PID, elapsed seconds, comm)."""
        rows = "".join(f"{pid} {ppid} {age}\n" for pid, ppid, age, _ in processes)
        names = {Path(f"/proc/{pid}/comm"): name for pid, _, _, name in processes}

        def read_comm(path):
            if names[path] is None:
                raise FileNotFoundError(path)
            return names[path] + "\n"

        ps = subprocess.CompletedProcess(["ps"], 0 if rows else 1, rows, error or "")
        with patch("subprocess.run", return_value=ps) as run, \
             patch.object(Path, "read_text", autospec=True, side_effect=read_comm), \
             patch("subprocess.check_call") as restart, patch("syslog.syslog") as log:
            with self.assertRaises(SystemExit) as result:
                runpy.run_path(str(CHECKER), run_name="__main__")
        restart.assert_not_called()
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0][0], "ps")
        self.assertEqual(run.call_args.args[0][-1], "pid=,ppid=,etimes=")
        return result.exception.code, [call.args for call in log.call_args_list]

    def test_persistent_probe_alerts_without_restarting_its_parent(self):
        for probe in ("ping", "ping6", "arping", "ndisc6"):
            with self.subTest(probe=probe):
                code, logs = self.check_tree(WORKER, (200, 100, 9, "timeout"), (300, 200, 8, probe))
                self.assertEqual(code, 1)
                self.assertEqual(logs[0][0], syslog.LOG_WARNING)
                self.assertIn(probe, logs[0][1])

    def test_slow_direct_probe_under_second_worker(self):
        code, logs = self.check_tree(WORKER, (101, 1, 90, "arp_update"),
                                     (200, 100, 60, "sleep"), (301, 101, 8, "ndisc6"))
        self.assertEqual(code, 1)
        self.assertEqual(len(logs), 1)
        self.assertIn("101", logs[0][1])
        self.assertIn("301", logs[0][1])

    def test_healthy_or_unrelated_processes(self):
        for age in (1, 5):
            with self.subTest(age=age):
                self.assertEqual(self.check_tree(
                    WORKER, (200, 100, 9, "timeout"), (300, 200, age, "ping6"),
                    (400, 100, 60, "sleep"), (500, 999, 10, "ping"),
                ), (0, []))

    def test_no_worker_or_probe_exited_during_snapshot(self):
        self.assertEqual(self.check_tree(), (0, []))
        self.assertEqual(self.check_tree(WORKER, (200, 100, 7, None)), (0, []))

    def test_ps_failure_is_not_a_healthy_result(self):
        code, logs = self.check_tree(error="ps failed")
        self.assertEqual(code, 1)
        self.assertEqual(logs[0][0], syslog.LOG_ERR)


if __name__ == "__main__":
    unittest.main()
