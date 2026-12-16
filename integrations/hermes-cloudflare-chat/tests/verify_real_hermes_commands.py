"""Check native client commands against the real Hermes v1.0.0 runtime.

Run separately from the stub-based unit suite. Set PYTHONPATH to the exact
Hermes checkout and HERMES_HOME to a disposable directory. Requires JDK 17+.
Compiles the actual Android catalog; no relay, model, phone or NAS is contacted.
"""
from pathlib import Path
import re
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

from hermes_cli.commands import resolve_command, retired_command
from hermes_cli.goal_command import dispatch_goal_command
from hermes_cli.loops import parse_loop_args
from gateway.chat_mute import parse_mute_duration

ROOT = Path(__file__).resolve().parents[3]
ANDROID = ROOT / "android/MyNotes/app/src/main/java/io/qzz/superstar1014/mynotes/HermesCommandCatalog.java"
SWIFT = ROOT / "macos/AIBuildNotes/Sources/NotesCore/HermesCommandCatalog.swift"

EXPORTER = r'''
package io.qzz.superstar1014.mynotes;
public final class ExportCommands {
  public static void main(String[] args) {
    for (var c : HermesCommandCatalog.all()) {
      System.out.println("C\t" + c.name + "\t" + String.join(",", c.aliases));
      for (var a : c.actions) {
        System.out.println("A\t" + c.name + "\t" + a.label + "\t" + a.prefix
          + "\t" + a.suffix + "\t" + a.needsInput());
        // Exercise the same Action methods used by the Android composer.
        String expected = a.prefix + (a.needsInput() ? "sample" : "") + a.suffix;
        String actual = a.needsInput() ? a.commandWith("  sample  ") : a.fixedCommand();
        if (!expected.equals(actual)) throw new AssertionError(actual);
      }
    }
  }
}
'''


class RealHermesClientCommands(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.commands, cls.actions = [], []
        with tempfile.TemporaryDirectory(prefix="hermes-command-catalog-") as scratch:
            runner = Path(scratch) / "ExportCommands.java"
            runner.write_text(EXPORTER)
            subprocess.run(["javac", "-encoding", "UTF-8", "-d", scratch, str(ANDROID), str(runner)],
                           check=True, capture_output=True, text=True)
            result = subprocess.run(["java", "-cp", scratch,
                                     "io.qzz.superstar1014.mynotes.ExportCommands"],
                                    check=True, capture_output=True, text=True)
        for line in result.stdout.splitlines():
            kind, *fields = line.split("\t")
            (cls.commands if kind == "C" else cls.actions).append(fields)

    def assert_gateway_command(self, text):
        name = text.split()[0].lstrip("/")
        self.assertIsNone(retired_command(name), text)
        command = resolve_command(name)
        self.assertIsNotNone(command, text)
        self.assertFalse(command.cli_only, text)
        return command

    def test_android_and_swift_have_identical_gateway_names(self):
        swift = re.findall(r'\bcommand\("([^"\n]+)"', SWIFT.read_text())
        android = [name for name, _ in self.commands]
        self.assertTrue(android)
        self.assertEqual(android, swift)
        self.assertEqual(len(android), len(set(android)))
        for name in android:
            with self.subTest(command=name):
                self.assert_gateway_command(name)

    def test_all_aliases_and_action_prefixes_resolve(self):
        for name, aliases in self.commands:
            for alias in filter(None, aliases.split(",")):
                self.assertEqual(self.assert_gateway_command(alias).name,
                                 self.assert_gateway_command(name).name)
        for alias in re.findall(r'aliases: \["([^"\n]+)"\]', SWIFT.read_text()):
            self.assert_gateway_command(alias)
        for name, label, prefix, suffix, needs_input in self.actions:
            with self.subTest(action=label):
                self.assertEqual(self.assert_gateway_command(prefix).name,
                                 self.assert_gateway_command(name).name)

    def action(self, prefix, *, suffix="", value=""):
        matches = [a for a in self.actions if a[2] == prefix and a[3] == suffix]
        self.assertEqual(len(matches), 1, (prefix, suffix))
        return prefix + value + suffix

    def test_goal_criteria_commands_do_not_clear_or_replace_the_goal(self):
        manager = Mock()
        manager.state = SimpleNamespace(subgoals=["criterion"])
        manager.add_subgoal.return_value = "criterion"
        manager.clear_subgoals.return_value = 1
        manager.remove_subgoal.return_value = "criterion"
        manager.status_line.return_value = "active"
        manager.render_subgoals.return_value = "1. criterion"
        cases = [
            (self.action("/goal subgoals"), "render_subgoals", ()),
            (self.action("/goal add ", value="criterion"), "add_subgoal", ("criterion",)),
            (self.action("/goal remove ", value="1"), "remove_subgoal", (1,)),
            (self.action("/goal remove all"), "clear_subgoals", ()),
        ]
        for command, method, args in cases:
            with self.subTest(command=command):
                manager.reset_mock()
                result = dispatch_goal_command(manager, command.removeprefix("/goal "),
                                               authorize_gate=lambda: "not authorized")
                self.assertFalse(result.error)
                getattr(manager, method).assert_called_once_with(*args)
                manager.clear.assert_not_called()
                manager.set.assert_not_called()

    def test_recurring_preset_preserves_heartbeat_timing_and_limit(self):
        for suffix, value, forever, times in [
            (" --later --forever", "30m 检查服务状态", True, 0),
            (" --later", "30m 检查服务状态 --times 3", False, 3),
        ]:
            command = self.action("/loop ", suffix=suffix, value=value)
            parsed = parse_loop_args(command.removeprefix("/loop "))
            self.assertIsNone(parsed["error"])
            self.assertEqual(parsed["interval_seconds"], 1800)
            self.assertEqual(parsed["prompt"], "检查服务状态")
            self.assertTrue(parsed["later"])
            self.assertEqual(parsed["forever"], forever)
            self.assertEqual(parsed["times"], times)
        self.assertEqual(self.action("/loop stop"), "/loop stop")

    def test_folded_actions_use_supported_forms(self):
        for command in ("/reload mcp", "/reload skills", "/model --runtime",
                        "/model --runtime auto", "/model --runtime codex_app_server",
                        "/resume all", "/resume full", "/platforms list", "/help skills"):
            self.action(command)
        for command in ("/help ", "/resume search ", "/platforms pause ", "/platforms resume "):
            self.action(command, value="sample")
        self.assertFalse(any("/codex-runtime" in a[2] for a in self.actions))

    def test_mute_presets_use_toggle_and_duration_not_on_off(self):
        self.assertEqual(self.action("/mute"), "/mute")
        self.assertEqual(parse_mute_duration(""), (True, None))
        for value, seconds in [("30m", 1800), ("2h", 7200), ("1d", 86400)]:
            command = self.action("/mute ", value=value)
            self.assertEqual(parse_mute_duration(command.removeprefix("/mute ")),
                             (True, seconds))


if __name__ == "__main__":
    unittest.main(verbosity=2)
