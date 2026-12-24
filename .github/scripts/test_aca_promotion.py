"""Offline workflow and revision state-machine tests (no Azure credentials)."""
import importlib.util
import re
import unittest
from pathlib import Path
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "examples/bicep-aca-promotion"
SPEC = importlib.util.spec_from_file_location("blue_green", EXAMPLE / "scripts/blue_green.py")
BG = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BG)
IMAGE = "example.azurecr.io/aca-promotion@sha256:" + "a" * 64
OLD, NEW = "example--blue", "example--r1-1"


class PromotionTest(unittest.TestCase):
    def test_workflows(self):
        workflows = []
        for stem in ("aca-promotion", "aca-promotion-rollback"):
            text = (ROOT / f".github/workflows/{stem}.yml").read_text(encoding="utf-8")
            body = yaml.safe_load(text)
            self.assertEqual(set(body.get("on", body.get(True))), {"workflow_dispatch"})
            uses = [s["uses"] for j in body["jobs"].values() for s in j["steps"] if "uses" in s]
            self.assertEqual(len(uses), len(re.findall(r"(?m)uses: \S+@[0-9a-f]{40} # v\S+$", text)))
            workflows.append(body)
        promote, rollback = workflows
        jobs = promote["jobs"]
        self.assertEqual(jobs["build"]["needs"], "test")
        self.assertEqual(jobs["dev"]["needs"], "build")
        self.assertEqual(set(jobs["prd"]["needs"]), {"build", "dev"})
        self.assertEqual(jobs["build"]["outputs"]["image"], "${{ steps.image.outputs.ref }}")
        scanner = next(s for s in jobs["build"]["steps"] if "trivy-action@" in s.get("uses", ""))
        self.assertEqual(scanner["with"]["image-ref"], "${{ steps.image.outputs.ref }}")
        self.assertEqual(scanner["with"]["exit-code"], "1")
        for tier in ("dev", "prd"):
            self.assertEqual(jobs[tier]["environment"], tier)
            step = jobs[tier]["steps"][-1]
            self.assertEqual(step["env"]["IMAGE"], "${{ needs.build.outputs.image }}")
            self.assertIn('--image "$IMAGE"', step["run"])
        self.assertEqual(rollback["jobs"]["rollback"]["environment"], "prd")
        self.assertEqual(promote["concurrency"], rollback["concurrency"])

    def exercise(self, *, rollback=False, failure=None):
        serving, events = "latest", []

        def az(*args):
            nonlocal serving
            if args[0] == "show":
                weight = {"latestRevision": True} if serving == "latest" else {"revisionName": serving}
                return {"properties": {"latestRevisionName": OLD, "latestReadyRevisionName": OLD,
                        "configuration": {"activeRevisionsMode": "Multiple", "ingress": {
                            "fqdn": "app.example", "traffic": [{"weight": 100, **weight}]}}}}
            if args[:3] == ("ingress", "traffic", "set"):
                self.assertEqual(args[-1], f"{serving}=0")
                serving = args[-2].split("=")[0]
                events.append(("traffic", serving))
            elif args[:2] == ("revision", "show"):
                return {"properties": {"active": not rollback, "fqdn": "revision.example",
                        "template": {"containers": [{"name": "app", "image": IMAGE}]}}}
            else:
                events.append((args[1], serving if args[1] == "copy" else args[-1]))

        def smoke(host, revision):
            events.append(("smoke", host, revision, serving))
            if host == failure and revision == NEW:
                raise RuntimeError("fixture failure")

        with patch.object(BG, "az", az), patch.object(BG, "smoke", smoke):
            kwargs = {"rollback": NEW} if rollback else {"image": IMAGE, "suffix": "r1-1"}
            if failure:
                with self.assertRaisesRegex(RuntimeError, "fixture failure"):
                    BG.release("rg-example", "example", **kwargs)
            else:
                BG.release("rg-example", "example", **kwargs)
        return events

    def test_revision_transitions(self):
        pin = ("traffic", OLD)
        smoke = ("smoke", "revision.example", NEW, OLD)
        cutover = [("traffic", NEW), ("smoke", "app.example", NEW, NEW)]
        tail = [*cutover, ("deactivate", OLD)]
        self.assertEqual(self.exercise(), [pin, ("copy", OLD), smoke, *tail])
        self.assertEqual(self.exercise(rollback=True), [pin, ("activate", NEW), smoke, *tail])
        self.assertEqual(self.exercise(failure="revision.example"), [pin, ("copy", OLD), smoke])
        self.assertEqual(self.exercise(failure="app.example"), [pin, ("copy", OLD), smoke,
                         *cutover, ("traffic", OLD), ("smoke", "app.example", OLD, OLD),
                         ("deactivate", NEW)])


if __name__ == "__main__":
    unittest.main()
