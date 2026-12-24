"""Release archive, profile and benchmark inputs. Runs without a GPU."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import unittest

import agent
import verify

POOL = Path(__file__).resolve().parent.parent
ROOT = POOL.parents[1]


class Release(unittest.TestCase):
    def test_default_runtime(self):
        script = (ROOT / "install.sh").read_text()
        self.assertRegex(script, r'(?m)^PINNED_VERSION="0\.11\.0"$')
        self.assertIn('BASALT_SHA256="393250d0c20e77e64867fb1edc11b9703d5d31d4ea129343b500070515854fdc"', script)
        help_text = subprocess.check_output(["bash", ROOT / "install.sh", "--help"], text=True)
        self.assertIn("v0.11.0", help_text)

    def test_agent_inputs(self):
        for module, (_, digest) in agent.FIXTURES.items():
            with self.subTest(module=module):
                original = agent.read_fixture(module, None)
                self.assertEqual(hashlib.sha256(original.encode()).hexdigest(), digest)
                with TemporaryDirectory() as tmp:
                    source = Path(tmp)
                    (source / "serve/api").mkdir(parents=True)
                    (source / f"serve/api/{module}.py").write_text(original + "changed\n")
                    with self.assertRaises(ValueError):
                        agent.read_fixture(module, source)

    def test_wide_profile(self):
        cfg = json.loads((POOL / "config.json").read_text())
        model, = cfg["models"]
        self.assertEqual((cfg["engine"]["spec"], model["max-running"], model["max-context"]),
                         (8, 16, 1048576))
        flags = cfg["engine"]["exp"].split(",")
        for flag in ("wide_copy=120", "qsa_pool_k=4096", "qsa_index_fp16=1"):
            self.assertIn(flag, flags)
        self.assertEqual(len(flags), len({f.split("=")[0] for f in flags}))
        self.assertEqual((model["kv"], model["kv-resident"]), ("nvfp4", 4608))

    def test_prepare_rejects_bad_archive(self):
        with TemporaryDirectory() as tmp:
            archive = Path(tmp) / "src.tar.gz"
            archive.write_bytes(b"truncated")
            dest = Path(tmp) / "output"
            result = subprocess.run(["python3", POOL / "prepare.py", "--archive", archive, "--dest", dest],
                                    text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("SHA-256", result.stderr)
            self.assertFalse(dest.exists())

    def test_controlled_runs(self):
        rows = verify.v11_rows("paired")
        tables = verify.v11_pairs(rows)
        self.assertIn("1.57×", tables["controlled"])
        self.assertIn("1.94×", tables["controlled"])
        self.assertIn("2.31×", tables["direct_v11"])
        with self.assertRaises(ValueError):
            verify.v11_pairs(rows[:-1] + [rows[0]])
        bad = [dict(r) for r in rows]
        next(r for r in bad if "output_id" in r)["output_id"] = "unexpected"
        with self.assertRaises(ValueError):
            verify.v11_pairs(bad)
        bad = [dict(r) for r in rows]
        next(r for r in bad if r["profile"] == "on")["allocated"] = 64
        with self.assertRaises(ValueError):
            verify.v11_pairs(bad)

    def test_correctness_checks(self):
        rows = verify.v11_rows("guards")
        verify.v11_guards(rows)
        next(r for r in rows if r["case"] == "limit33")["tokens"] += 1
        with self.assertRaises(ValueError):
            verify.v11_guards(rows)
        self.assertIn("13/16", verify.v11_concurrency())

    def test_live_results(self):
        data = verify.v11_tables()
        self.assertIn("10,775", data["production"])
        self.assertIn("131,189", data["long_v11"])
        self.assertIn("154.5", data["long_v11"])
        self.assertIn("1,043,573", data["long_v11"])

    def test_probe_prompts_and_grading(self):
        import probes
        for r in verify.v11_rows("concurrency"):
            if r["suite"] == "tickets":
                continue
            raw = probes.target(r["slot_request"])
            if r["exact"]:
                self.assertEqual(probes.digest(raw), r["output_digest"])
            elif r["profile"] != "auto":
                self.assertTrue(any(probes.digest(s) == r["output_digest"] for s in probes.wrapped(raw)))
        prompt, expected = probes.request_body("tickets", 2)
        self.assertNotIn(expected["ticket"], json.dumps(prompt["response_format"]))
        self.assertTrue(probes.grade("tickets", json.dumps(expected), expected)["values_ok"])
        invalid = json.dumps(expected).replace("{", '{"slot": 2,')
        self.assertFalse(probes.grade("tickets", invalid, expected)["values_ok"])
        self.assertFalse(probes.grade("tickets", "[]", expected)["tag_ok"])
        text = probes.target(5)
        self.assertFalse(probes.grade("copy", "Note\n" + text, json.loads(text))["exact"])
        self.assertTrue(probes.grade("copy", "Note\n" + text, json.loads(text))["contains"])

    def test_source_patch(self):
        patch = (POOL / "basalt-0.11.0.patch").read_text()
        targets = re.findall(r"^\+\+\+ b/(.+)$", patch, re.M)
        self.assertIn("src/program/serve/slot_window.cpp", targets)
        self.assertIn("serve/engine/history_policy.py", targets)
        self.assertIn("src/models/qwen4exp/kernels/qsa_dec_attn_body_verify.inc", targets)
        self.assertEqual(len(targets), len(set(targets)))
        self.assertFalse(any(Path(p).is_absolute() or ".." in Path(p).parts for p in targets))
        self.assertNotRegex(patch, r"(?m)^[+ ](?:<<<<<<< |>>>>>>> )")


if __name__ == "__main__":
    unittest.main()
