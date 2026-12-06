import json, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, r"D:\gate_bench\enforcer")
import review_queue as rq


class ReviewQueueTest(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp())
        self.q, self.ds, self.bk = self.d / "q.json", self.d / "ds.jsonl", self.d / "bak"

    def add(self, iid="a1", kind="auto_answer"):
        return rq.add_item(kind, "claude", "t", "Want me to land it?", "Yes, land it.", "ctx", "AGENTS.md", item_id=iid, queue_path=self.q)

    def test_add_idempotent_and_summary(self):
        self.add(); self.add(); self.add("t1", "time_waste")
        s = rq.summary(self.q)
        self.assertEqual(s["pending"], 2); self.assertEqual(s["pending_by_kind"], {"auto_answer": 1, "time_waste": 1})

    def test_approve_and_disapprove_write_labels_backup_atomic(self):
        self.add(); self.add("a2")
        r1 = rq.apply_review("a1", "approve", "ignored", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk)
        r2 = rq.apply_review("a2", "disapprove", "No: run the full gate first.", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk)
        self.assertIn("-> approved", r1); self.assertIn("-> disapproved", r2)
        labels = [json.loads(l) for l in self.ds.read_text(encoding="utf-8").splitlines()]
        self.assertEqual([l["label"] for l in labels], ["positive", "negative"])
        self.assertEqual(labels[0]["correction"], "")
        self.assertEqual(labels[1]["correction"], "No: run the full gate first.")
        for k in ("question", "context", "answer", "label"):
            self.assertIn(k, labels[1])
        self.assertEqual(len(list(self.bk.glob("review_queue.json.bak_*"))), 2)
        json.loads(self.q.read_text(encoding="utf-8"))
        self.assertEqual(rq.summary(self.q)["pending"], 0)

    def test_refusals(self):
        self.add()
        self.assertTrue(rq.apply_review("a1", "maybe", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk).startswith("refused"))
        self.assertTrue(rq.apply_review("nope", "approve", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk).startswith("refused"))
        self.assertFalse(self.ds.exists())

    def test_fewshot_negative_examples_latest_wins(self):
        self.add(); self.add("a2")
        rq.apply_review("a1", "disapprove", "Do X instead", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk)
        rq.apply_review("a2", "disapprove", "Do Y", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk)
        rq.apply_review("a2", "approve", queue_path=self.q, dataset_path=self.ds, bak_dir=self.bk)
        ex = rq.recent_examples("negative", dataset_path=self.ds)
        self.assertEqual([e["correction"] for e in ex], ["Do X instead"])

    def test_payload_fits_feed(self):
        for i in range(80):
            rq.add_item("auto_answer", "codex", "t", "q" * 3000, "a" * 3000, item_id=f"x{i}", queue_path=self.q)
        p = rq.chunked_payload(self.q)
        self.assertLessEqual(len(json.dumps(p)), 30000 + 5000)
        self.assertEqual(p["pending"], 80)


if __name__ == "__main__":
    unittest.main()
