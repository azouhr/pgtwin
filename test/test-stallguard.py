#!/usr/bin/python3
"""Unit test for stallguard: clock decisions, configuration, metadata.
No root, no nftables needed. Usage: python3 test/test-stallguard.py"""
import importlib.machinery
import importlib.util
import os
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

sys_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "stallguard")
loader = importlib.machinery.SourceFileLoader("stallguard", sys_path)
import sys
sys.dont_write_bytecode = True
sg = importlib.util.module_from_spec(importlib.util.spec_from_loader("stallguard", loader))
loader.exec_module(sg)


def conf(**kw):
    return sg.config({"OCF_RESKEY_" + k: v for k, v in dict({"interfaces": "eth0"}, **kw).items()})


class Judge(unittest.TestCase):
    def verdict(self, guest, host, **kw):
        after = (100 + guest, None if host is None else 5000 + host)
        return sg.judge((100, None if host is None else 5000), after, conf(**kw))[0]

    def test_cases(self):
        for name, guest, host, want in (
                ("normal", 1, 1, "ok"),
                ("coarse hardware clock", 1, 2, "ok"),
                ("hardware clock not yet ticked", 1, 0, "ok"),
                ("frozen, guest clock went on", 60, 60, "stall"),
                ("paused, guest clock stopped", 1, 60, "stall"),
                ("short pause", 1, 7, "ok"),
                ("exactly the limit", 10, 10, "stall"),
                ("no host clock, frozen", 60, None, "stall"),
                ("no host clock, normal", 1, None, "ok"),
                ("moved to a host 15 s ahead", 1, 16, "stall"),
                ("moved to a host 8 s behind", 1, -7, "backward"),
                ("12 s stall hidden by a host 8 s behind", 1, 5, "ok"),
                ("guest saw the stall, host clock behind", 12, 4, "stall")):
            with self.subTest(name):
                self.assertEqual(self.verdict(guest, host), want)

    def test_limits(self):
        self.assertEqual(self.verdict(25, 25, timeout="30"), "ok")
        self.assertEqual(self.verdict(1, -2, clock_tolerance="5"), "ok")


class ClockSource(unittest.TestCase):
    def test_names(self):
        for name, want in (("KVM virtual PTP\n", True), ("s390 Physical Clock\n", True),
                           ("s390 STCKE Clock\n", False), ("e1000e-52:54:00:00:00:01\n", False)):
            with self.subTest(name):
                self.assertEqual(sg.host_clock_name(name), want)

    def test_no_clock_is_refused(self):
        with mock.patch.object(sg.Clocks, "_ptp", return_value=False), \
             mock.patch.object(sg.Clocks, "_rtc", return_value=False):
            for source in ("auto", "ptp", "rtc"):
                with self.subTest(source), self.assertRaises(sg.ConfigError):
                    sg.Clocks(source)
            self.assertEqual(sg.Clocks("none").kind, "none")


class Config(unittest.TestCase):
    def test_units(self):
        self.assertEqual(conf(timeout="30s")["timeout"], 30)
        self.assertEqual(conf(interval="500ms")["interval"], 0.5)
        self.assertEqual(conf(interfaces="a, b c")["interfaces"], ["a", "b", "c"])

    def test_refused(self):
        for kw in ({"timeout": "x"}, {"timeout": "0"}, {"timeout": "nan"}, {"timeout": "2"},
                   {"action": "halt"}, {"action": "reboot"}, {"clock_backward": "yes"}):
            with self.subTest(kw), self.assertRaises(sg.ConfigError):
                conf(**kw)

    def test_missing_interface(self):
        with self.assertRaises(sg.ConfigError):
            sg.validate(conf(interfaces="doesnotexist0"))
        with self.assertRaises(sg.ConfigError):
            sg.validate(conf(interfaces="lo"))

    def test_wrong_value_does_not_fail_stop(self):
        env = {"OCF_RESKEY_action": "reboot", "OCF_RESKEY_interfaces": "eth0"}
        for action, want in (("stop", sg.OK), ("monitor", sg.OK), ("start", sg.ERR_CONFIGURED)):
            with self.subTest(action), mock.patch.dict(os.environ, env), mock.patch.object(sg, "Nft"), \
                 mock.patch.object(sg, "stop", return_value=sg.OK) as stop, \
                 mock.patch.object(sg, "monitor", return_value=sg.OK), \
                 mock.patch.object(sg, "log"), mock.patch.object(sys, "argv", ["stallguard", action]):
                self.assertEqual(sg.main(), want)
                if action == "stop":
                    self.assertEqual(stop.call_args[0][0]["interfaces"], ["eth0"])

    def test_metadata(self):
        root = ET.fromstring(sg.METADATA.format(version=sg.VERSION, **sg.DEFAULTS).split("\n", 2)[2])
        self.assertEqual({p.get("name") for p in root.iter("parameter")}, set(sg.DEFAULTS))


if __name__ == "__main__":
    unittest.main()
