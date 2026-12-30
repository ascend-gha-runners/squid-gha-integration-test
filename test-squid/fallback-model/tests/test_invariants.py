"""Invariant / matrix tests over the committed facts (stdlib unittest)."""
import json
import sys
import unittest
from pathlib import Path

BASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BASE))

from fbmodel import corpus  # noqa: E402
from fbmodel.invariants import run_checks  # noqa: E402
from fbmodel.simulator import Outcome, Scenario, simulate  # noqa: E402
from fbmodel.squid import cache_decision  # noqa: E402

FACTS = json.loads((BASE / "facts" / "snapshot.json").read_text(encoding="utf-8"))
DECLARED = json.loads((BASE / "declared" / "expectations.json").read_text(encoding="utf-8"))


class InvariantTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.res = run_checks(FACTS, DECLARED)

    def test_hard_invariants_green(self):
        self.assertEqual(self.res["failures"], [])

    def test_residuals_declared_minimal(self):
        allow = {r["id"] for r in DECLARED["residual_allowlist"]}
        self.assertTrue(self.res["observed_residual_ids"])
        self.assertTrue(set(self.res["observed_residual_ids"]) <= allow)
        self.assertIn("R-T1-OUTSIDE-3XX-PASSTHROUGH", self.res["observed_residual_ids"])
        self.assertIn("R-C1-FILES-PYTHONHOSTED-EXTERNAL", self.res["observed_residual_ids"])
        self.assertIn("R-C2-METADATA-DPO-ONLY", self.res["observed_residual_ids"])
        self.assertNotIn("R-N1-INTERNAL-PASSTHROUGH-ENDPOINT", self.res["observed_residual_ids"])

    def test_switch_and_cluster_matrix(self):
        c = self.res["counts"]
        self.assertEqual(c["variants"], 80)
        self.assertEqual(c["fallback_on"], 64)
        self.assertEqual(c["fallback_off"], 16)
        self.assertEqual(c["clusters"], 16)
        self.assertEqual(len(FACTS["clusters"]), 16)
        self.assertEqual(len({v["key"] for v in FACTS["variants"]}), 80)

    def test_exhaustive_failure_and_status_counts(self):
        c = self.res["counts"]
        self.assertGreaterEqual(c["failure_masks"], 7000)
        self.assertGreaterEqual(c["status_matrix"], 18000)
        self.assertGreaterEqual(c["routing_checks"], 5000)
        self.assertGreaterEqual(c["follow_required"], 4000)
        self.assertGreaterEqual(c["follow_outside"], 7000)
        self.assertGreaterEqual(c["install_tier_checks"], 3000)
        self.assertEqual(c["code_sets_seen"], ["follow", "mirror", "pytorch"])

    def test_third_input_and_profiles(self):
        # hw enabled only in hk-001; third input server/ACL only when hw=true
        hw = [v for v in FACTS["variants"] if v["switches"]["fallback"] and v["switches"]["hw"]]
        self.assertTrue(hw)
        for v in hw:
            names = [s["name"][0] for s in FACTS["artifacts"]["nginx"][v["nginx"]]["servers"]]
            self.assertIn("mirrors.huaweicloud.com", names)
        for v in FACTS["variants"]:
            if v["switches"]["fallback"] and not v["switches"]["hw"]:
                names = [s["name"][0] for s in FACTS["artifacts"]["nginx"][v["nginx"]]["servers"]]
                self.assertNotIn("mirrors.huaweicloud.com", names)

    def test_two_tier_scenario(self):
        # domestic PyTorch index: mirror fails 503 -> DPO succeeds; first success at tier 2.
        v = next(v for v in FACTS["variants"] if v["switches"] == {
            "fallback": True, "profile": "domestic", "hw": False, "mirror": True,
            "gitCdn": True, "pytorchIndex": True, "pytorchWheel": False,
        })
        sc = Scenario(per_host={"mirror.sjtu.edu.cn": Outcome(status="503"),
                                "download.pytorch.org": Outcome(status="200")})
        r = simulate(FACTS, v, "dpo_index", scenario=sc)
        self.assertEqual([a["host"] for a in r["attempts"]], ["mirror.sjtu.edu.cn", "download.pytorch.org"])
        self.assertEqual(r["final_status"], "200")
        self.assertTrue(r["fallback_header"])
        self.assertNotIn("download-r2.pytorch.org", r["body"])
        self.assertIn("files.pythonhosted.org", r["body"])

    def test_pytorch_404_does_not_fall_back(self):
        v = next(v for v in FACTS["variants"] if v["switches"] == {
            "fallback": True, "profile": "domestic", "hw": False, "mirror": True,
            "gitCdn": True, "pytorchIndex": True, "pytorchWheel": False,
        })
        sc = Scenario(per_host={"mirror.sjtu.edu.cn": Outcome(status="404")})
        r = simulate(FACTS, v, "dpo_index", scenario=sc)
        self.assertEqual([a["host"] for a in r["attempts"]], ["mirror.sjtu.edu.cn"])
        self.assertEqual(r["final_status"], "404")

    def test_cache_classes(self):
        v = next(v for v in FACTS["variants"] if v["switches"] == {
            "fallback": True, "profile": "domestic", "hw": False, "mirror": True,
            "gitCdn": True, "pytorchIndex": True, "pytorchWheel": False,
        })
        squid = FACTS["artifacts"]["squid"][v["squid"]]
        self.assertEqual(cache_decision(squid, "download.pytorch.org", "/whl/cpu/x.whl", "", "GET")["class"],
                         "IMMUTABLE_LONG")
        self.assertEqual(cache_decision(squid, "download.pytorch.org", "/whl/cpu/", "", "GET")["class"],
                         "CATCHALL_REVALIDATE")
        self.assertEqual(cache_decision(squid, "download.pytorch.org", "/whl/cpu/x.whl.metadata", "", "GET")["class"],
                         "DENY")

    def test_helper_partition_hk_and_domestic(self):
        v = next(v for v in FACTS["variants"] if v["switches"] == {
            "fallback": True, "profile": "hk", "hw": True, "mirror": False,
            "gitCdn": True, "pytorchIndex": False, "pytorchWheel": False,
        })
        vals = FACTS["artifacts"]["helper"][v["helper"]]["values"]
        hd = {u: vals[i] for i, u in enumerate(corpus.HELPER_URLS)}
        self.assertEqual(hd[corpus.CLASS_BY_ID["dpo_index"][0]]["a"], "OK")
        self.assertEqual(hd[corpus.CLASS_BY_ID["rust_manifest"][0]]["a"], "OK")
        self.assertEqual(hd[corpus.CLASS_BY_ID["github_clone_info"][0]]["a"], "302")
        self.assertEqual(hd[corpus.CLASS_BY_ID["pypi_simple"][0]]["a"], "OK")

    def test_internal_passthrough_endpoint_is_not_exposed(self):
        v = next(v for v in FACTS["variants"] if v["switches"] == {
            "fallback": True, "profile": "domestic", "hw": False, "mirror": True,
            "gitCdn": True, "pytorchIndex": True, "pytorchWheel": False,
        })
        r = simulate(FACTS, v, "dpo_passthrough_endpoint")
        # internal location is skipped for external requests -> falls to location / pass-through
        self.assertEqual(r["location"], "/")
        self.assertTrue(r["peer_selected"])
        self.assertEqual(r["final_status"], "200")

    def test_empty_location_guard_502(self):
        v = next(v for v in FACTS["variants"] if v["switches"] == {
            "fallback": True, "profile": "domestic", "hw": False, "mirror": True,
            "gitCdn": True, "pytorchIndex": True, "pytorchWheel": False,
        })
        sc = Scenario(per_host={"mirror.sjtu.edu.cn": Outcome(status="302", location=None)})
        r = simulate(FACTS, v, "dpo_index", scenario=sc)
        self.assertEqual([a["host"] for a in r["attempts"]], ["mirror.sjtu.edu.cn"])
        self.assertEqual(r["final_status"], "502")
        self.assertIsNone(r["client_location"])


if __name__ == "__main__":
    unittest.main()
