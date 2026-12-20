import contextlib
from decimal import Decimal
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

import tracker as t


class TestConfig(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "input.json"
        self.example = t.config(Path(__file__).with_name("config.example.json"))
        self.r = self.example["groups"][0]

    def load(self, x):
        self.path.write_text(json.dumps(x), encoding="utf-8")
        return t.config(self.path)

    def invalid(self, **values):
        with self.assertRaises(t.Invalid):
            self.load(dict(self.example, groups=[dict(self.r, **values)]))

    def test_demo(self):
        self.assertFalse(t.demo()["applied"])
        self.assertEqual(
            [r["action"] for r in t.demo()["events"]],
            ["baseline", "raise", "observe", "observe", "raise", "paused"],
        )

    def test_fixed_anchor(self):
        self.assertEqual(
            [Decimal(r["new_price"]) for r in t.demo()["events"]],
            [Decimal(v) for v in ("1.25", "1.5", "1.5", "1.5", "1.875", "1.875")],
        )

    def test_exact_args(self):
        self.assertEqual(t.rule_args(self.r), (1, 10, Decimal("2.5000"), True))

    def test_cap(self):
        for v in [
            "0",
            "0.0000",
            "-1",
            "1e1",
            "+1",
            "1.00001",
            "1000000",
            "0.1 ",
            "Infinity",
            "NaN",
            False,
            1.22,
            None,
        ]:
            self.invalid(max_rate=v)
        for v in ["0.0001", "999999.9999"]:
            self.load(dict(self.example, groups=[dict(self.r, max_rate=v)]))

    def test_unknown(self):
        self.invalid(allow_all=True)
        with self.assertRaises(t.Invalid):
            self.load(dict(self.example, all=True))

    def test_no_implicit_enabled(self):
        for v in ["true", 1, 0, None]:
            self.invalid(enabled=v)
        del self.r["enabled"]
        with self.assertRaises(t.Invalid):
            self.load(self.example)

    def test_ids(self):
        for v in [True, 0, -1, 2**63, "2", 1.5]:
            self.invalid(group_id=v)
            self.invalid(account_id=v)

    def test_ambiguous_rule(self):
        with self.assertRaises(t.Invalid):
            self.load(dict(self.example, groups=[self.r, self.r]))
        self.path.write_text('{"groups":[],"groups":[]}', encoding="utf8")
        with self.assertRaises(t.Invalid):
            t.config(self.path)

    def test_period(self):
        for n in [0, 2, 86401, False, "900", None]:
            with self.assertRaises(t.Invalid):
                self.load(dict(self.example, interval_seconds=n))

    def test_preview(self):
        db = MagicMock()
        t.process(db, self.r, False)
        calls = [item.args[0] for item in db.execute.call_args_list]
        self.assertIn("READ ONLY", calls[0])
        self.assertIn("yeclaw_cost.preview", calls[1])
        self.assertNotIn("apply_rule", str(calls))

    def test_apply(self):
        db = MagicMock()
        t.process(db, self.r, True)
        stmt, args = db.execute.call_args.args
        self.assertIn("yeclaw_cost.apply_rule", stmt)
        self.assertEqual(args, t.rule_args(self.r))

    def test_default_preview(self):
        self.load(self.example)
        with (
            patch.object(t.sys, "argv", ["tracker.py", str(self.path)]),
            patch.object(t, "cycle", return_value={"needs_review": 0}) as run,
            patch.dict("sys.modules", {"psycopg": MagicMock()}),
            patch.object(t, "show"),
        ):
            self.assertEqual(t.main(), 0)
            self.assertFalse(run.call_args.args[-1])

    def test_demo_does_not_connect(self):
        self.load(self.example)
        with (
            patch.object(t.sys, "argv", ["tracker.py", str(self.path), "--demo"]),
            patch.object(t, "connect", side_effect=AssertionError),
            patch.object(t, "show"),
        ):
            self.assertEqual(t.main(), 0)

    def test_zero_price_when_previewing(self):
        with (
            patch.object(t, "connect", return_value=contextlib.nullcontext(None)),
            patch.object(
                t,
                "process",
                side_effect=[
                    {"action": "raise", "reason": "cost_increased"},
                    {"action": "paused", "reason": "invalid_time"},
                ],
            ),
        ):
            report = t.cycle(MagicMock(), self.example, False)
            self.assertEqual(report["price_changes"], 0)
            self.assertEqual(report["needs_review"], 1)

    def test_refuse_config_overwrite(self):
        db = MagicMock()
        db.execute.return_value.fetchone.return_value = (True,)
        with self.assertRaises(t.Invalid):
            t.set_rules(db, self.example, True)
        self.assertEqual(db.execute.call_count, 1)


if __name__ == "__main__":
    unittest.main()
