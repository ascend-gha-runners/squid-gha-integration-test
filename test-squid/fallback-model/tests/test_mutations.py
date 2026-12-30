"""Mutation tests: the checker must detect deliberately corrupted facts."""
import json
import sys
import unittest
from pathlib import Path

BASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BASE))

from fbmodel.mutations import MUTATIONS, run_mutations  # noqa: E402

FACTS = json.loads((BASE / "facts" / "snapshot.json").read_text(encoding="utf-8"))
DECLARED = json.loads((BASE / "declared" / "expectations.json").read_text(encoding="utf-8"))


class MutationTest(unittest.TestCase):
    def test_mutations_are_detected(self):
        results = run_mutations(FACTS, DECLARED)
        self.assertEqual(len(results), len(MUTATIONS))
        for m in results:
            self.assertTrue(m["detected"], f"mutation {m['name']} was NOT detected: {m}")
            self.assertTrue(set(m["observed"]) & set(m["expected"]), m)


if __name__ == "__main__":
    unittest.main()
