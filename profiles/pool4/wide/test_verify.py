"""Reconcile the topline with the individual observations."""
import json
import unittest

import verify


class EvidenceTest(unittest.TestCase):
    def test_f_and_w120(self):
        data = verify.read("agents")
        self.assertEqual(len(data), 400)
        f = verify.select(data, suite="field", width=0)
        w = verify.select(data, suite="field", width=120)
        self.assertEqual(len(f), 36)
        self.assertEqual(verify.total(w, "ok"), 29)
        self.assertEqual(verify.total(w, "files_ok"), 24)
        self.assertAlmostEqual(verify.total(f, "wall") / verify.total(w, "wall"), 1.3075, places=4)
        self.assertTrue(all(r["wide"] == "" for r in w))
        verify.paired(f, w)
        with self.assertRaises(ValueError):
            verify.paired(f, w[:-1] + [w[0]])

    def test_deployed_build(self):
        live = verify.read("live")
        files = verify.select(live, suite="agent")
        direct = verify.select(live, suite="direct")
        self.assertEqual(len(files), 9)
        self.assertEqual(verify.total(files, "requests"), 37)
        self.assertTrue(all(r["files_ok"] == "True" and r["ok"] == "True" for r in files))
        self.assertEqual(len(direct), 24)
        self.assertTrue(all(r["ok"] == "True" for r in direct))
        verify.paired(verify.select(verify.read("direct"), width=120), direct,
                      ("input_id", "output_id", "repeat"))
        parity = verify.read("parity")
        self.assertEqual(verify.total(parity, "bitwise_equal"), 6237)
        self.assertTrue(all(r["candidate_digest"] == r["reference_digest"] for r in parity))

    def test_dashboard_matches_csv(self):
        html = (verify.HERE / "dashboard.html").read_text(encoding="utf-8")
        data = json.loads(html.split("const data=", 1)[1].split(";\n", 1)[0])
        agents = verify.read("agents")
        for name in ("field", "mix"):
            for suffix in ("", "Omit"):
                rows = verify.select(agents, suite=name)
                if suffix:
                    rows = [r for r in rows if r["task"] != "api_choice"]
                series = data[name + suffix]
                self.assertEqual(set(series), {r["width"] for r in rows})
                for width, split in series.items():
                    for group in ("short", "long"):
                        sample = verify.select(rows, width=width, group=group)
                        cell = split[group]
                        self.assertEqual(cell["n"], len(sample))
                        for k in ("wall", "files", "ok", "joules"):
                            self.assertAlmostEqual(cell[k], verify.total(sample, k), places=5)
                        self.assertEqual(cell["verified"], verify.total(sample, "files_ok"))
                        self.assertAlmostEqual(cell["work"], verify.total(verify.select(sample, files=1), "wall"))
        for row in data["stream"]:
            width = int(row["width"])
            cases = verify.select(verify.read("direct"), width=width, run="W" if width else "F2")
            self.assertAlmostEqual(row["seconds"], verify.total(cases, "wall"))
            self.assertEqual(row["visible_max_ms"], max(float(r["max_gap_ms"]) for r in cases))
        for row in data["format"]:
            for i, letter in enumerate(("a", "b")):
                cases = verify.select(verify.read("format"), width=int(row["width"]), enabled=i)
                self.assertEqual(row["strict_" + letter], verify.total(cases, "ok"))
                self.assertAlmostEqual(row["seconds_" + letter], verify.total(cases, "wall"))

    def test_tables(self):
        tables = verify.tables()
        self.assertIn("609.3", tables["decode"])
        self.assertIn("115.97", tables["agents"])
        self.assertIn("29/36", tables["agents"])
        self.assertIn("2.214×", tables["direct"])
        self.assertIn("156.9", tables["long"])
        self.assertIn("35.17", tables["waves"])
        self.assertIn("72.69", tables["sensitivity"])
        self.assertIn("8/8", tables["format"])


if __name__ == "__main__":
    unittest.main()
