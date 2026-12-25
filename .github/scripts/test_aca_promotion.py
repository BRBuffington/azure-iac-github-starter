"""Offline workflow and revision state-machine tests (no Azure credentials)."""
import importlib.util
import re
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "examples/bicep-aca-promotion"
SPEC = importlib.util.spec_from_file_location("blue_green", EXAMPLE / "scripts/blue_green.py")
BG = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BG)
REPO, DIGEST = "example.azurecr.io/aca-promotion", "sha256:" + "a" * 64
IMAGE = f"{REPO}:10@{DIGEST}"
OLD, NEW = "example--blue", "example--r1-1"
ROLLBACK = {"confirm_live": OLD, "live_version": 11, "target_version": 10,
            "lost_features": "New <filter>", "reason": "Fix <regression>"}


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
        build = next(s["run"] for s in jobs["build"]["steps"] if s.get("id") == "image")
        for line in ('tag="$repo:$GITHUB_RUN_NUMBER"', '--tag "$tag"', 'ref=$tag@$digest'):
            self.assertIn(line, build)
        scanner = next(s for s in jobs["build"]["steps"] if "trivy-action@" in s.get("uses", ""))
        self.assertEqual(scanner["with"]["image-ref"], "${{ steps.image.outputs.ref }}")
        self.assertEqual(scanner["with"]["exit-code"], "1")
        for tier in ("dev", "prd"):
            self.assertEqual(jobs[tier]["environment"], tier)
            step = jobs[tier]["steps"][-1]
            self.assertEqual(step["env"]["IMAGE"], "${{ needs.build.outputs.image }}")
            self.assertIn('--image "$IMAGE"', step["run"])
        request, deploy = (rollback["jobs"][name] for name in ("request", "rollback"))
        self.assertNotIn("environment", request)
        self.assertEqual(request["permissions"], {})
        self.assertTrue(all("run" in step and "uses" not in step for step in request["steps"]))
        self.assertEqual((deploy["needs"], deploy["environment"]), ("request", "prd"))
        self.assertEqual(promote["concurrency"], rollback["concurrency"])
        inputs = rollback.get("on", rollback.get(True))["workflow_dispatch"]["inputs"]
        self.assertEqual(set(inputs), {"revision", "confirm_live", "live_version",
                                      "target_version", "lost_features", "reason"})
        preview, step = request["steps"][-1], deploy["steps"][-1]
        self.assertIn("$GITHUB_STEP_SUMMARY", preview["run"])
        self.assertIn("${{ inputs.live_version }} -> ${{ inputs.target_version }}", rollback["run-name"])
        for name in inputs:
            flag = "rollback" if name == "revision" else name.replace("_", "-")
            self.assertEqual((inputs[name]["type"], inputs[name]["required"]), ("string", True))
            for job_step in (preview, step):
                self.assertEqual(job_step["env"][name.upper()], "${{ inputs." + name + " }}")
                self.assertNotIn("${{", job_step["run"])
            self.assertIn(f'"${name.upper()}"', preview["run"])
            self.assertIn(f'--{flag}="${name.upper()}"', step["run"])

    def exercise(self, *, rollback=None, failure=None, drift=None, stuck=False,
                 image=IMAGE, live_image=IMAGE, error=None, summary="", pinned=False):
        serving, events = (OLD if pinned else "latest"), []
        latest = NEW if pinned else OLD
        active = {OLD: True, NEW: rollback is None}
        drifted = False

        def az(*args):
            nonlocal serving
            if args[0] == "show":
                weight = {"latestRevision": True} if serving == "latest" else {"revisionName": serving}
                return {"properties": {"latestRevisionName": latest, "latestReadyRevisionName": latest,
                        "template": {"containers": [{"name": "app", "image": f"{REPO}:999@{DIGEST}"}]},
                        "configuration": {"activeRevisionsMode": "Multiple", "ingress": {
                            "fqdn": "app.example",
                            "traffic": drift if drifted else [{"weight": 100, **weight}]}}}}
            if args[:3] == ("ingress", "traffic", "set"):
                self.assertEqual(args[-1], f"{serving}=0")
                serving = args[-2].split("=")[0]
                events.append(("traffic", serving))
            elif args[:2] == ("revision", "show"):
                name = args[-1]
                return {"properties": {"active": active[name], "fqdn": "revision.example",
                        "template": {"containers": [{"name": "app", "image": live_image if name == OLD else image}]}}}
            else:
                events.append((args[1], serving if args[1] == "copy" else args[-1]))
                if args[1] == "deactivate" and not stuck:
                    active[args[-1]] = False

        def smoke(host, revision):
            nonlocal drifted
            events.append(("smoke", host, revision, serving))
            if host == failure and revision == NEW:
                raise RuntimeError("fixture failure")
            if drift and host == "app.example":
                drifted = True

        with (patch.object(BG, "az", az), patch.object(BG, "smoke", smoke),
              patch.object(BG.time, "sleep"), patch.dict(BG.os.environ, GITHUB_STEP_SUMMARY=summary)):
            kwargs = ({"rollback": NEW, **rollback} if rollback is not None
                      else {"image": image, "suffix": "r1-1"})
            if error or failure:
                with self.assertRaisesRegex(*(error or (RuntimeError, "fixture failure"))):
                    BG.release("rg-example", "example", **kwargs)
            else:
                BG.release("rg-example", "example", **kwargs)
        return events

    def test_revision_transitions(self):
        pin = ("traffic", OLD)
        smoke = ("smoke", "revision.example", NEW, OLD)
        cutover = [("traffic", NEW), ("smoke", "app.example", NEW, NEW)]
        tail = [*cutover, ("deactivate", OLD)]
        with TemporaryDirectory() as directory:
            summary = Path(directory) / "promotion"
            self.assertEqual(self.exercise(live_image=f"{REPO}:9@{DIGEST}", summary=str(summary)),
                             [pin, ("copy", OLD), smoke, *tail])
            self.assertIn(f"Serving: {NEW} (version 10). Retained for rollback: {OLD} (version 9)",
                          summary.read_text(encoding="utf-8"))
            summary = Path(directory) / "rollback"
            self.assertEqual(self.exercise(rollback=ROLLBACK, live_image=f"{REPO}:11@{DIGEST}",
                                           summary=str(summary)), [pin, ("activate", NEW), smoke, *tail])
            self.assertIn(f"Serving: {OLD} (version 11)\nTarget: {NEW} (version 10)\n"
                          "Lost features: New &lt;filter&gt;\nReason: Fix &lt;regression&gt;",
                          summary.read_text(encoding="utf-8"))
        self.assertEqual(self.exercise(failure="revision.example"), [pin, ("copy", OLD), smoke])
        self.assertEqual(self.exercise(failure="app.example"), [pin, ("copy", OLD), smoke,
                         *cutover, ("traffic", OLD), ("smoke", "app.example", OLD, OLD),
                         ("deactivate", NEW)])

    def test_deactivation_refused_on_traffic_drift(self):
        for failure, target, live in ((None, OLD, NEW), ("app.example", NEW, OLD)):
            for drift in ([{"revisionName": target, "weight": 1}, {"revisionName": live, "weight": 99}],
                          [{"revisionName": target, "weight": 100}],
                          [{"latestRevision": True, "weight": 100}],
                          [{"revisionName": live, "label": "live", "weight": 100}]):
                with self.subTest(failure=failure, drift=drift), patch("builtins.print") as log:
                    events = self.exercise(failure=failure, drift=drift,
                                           error=(RuntimeError, f"Refusing to deactivate {target}"))
                    self.assertFalse(any(event[0] == "deactivate" for event in events))
                    self.assertIn(f"{live}=100%, {target}=0%", log.call_args.args[0])

    def test_deactivation_must_converge(self):
        self.assertIn(("deactivate", OLD), self.exercise(
            stuck=True, error=(RuntimeError, "Deactivation .* did not converge")))

    def test_forward_version_guard(self):
        self.assertEqual(self.exercise(image=f"{REPO}:9@{DIGEST}", pinned=True,
                                       error=(RuntimeError, "older than serving version")), [])
        for arg in ("image", "live_image"):
            for ref in (f"{REPO}@{DIGEST}", f"{REPO}:latest@{DIGEST}"):
                with self.subTest(arg=arg, ref=ref):
                    self.assertEqual(self.exercise(**{arg: ref},
                                                   error=(ValueError, "integer run-number tag")), [])
        self.assertIn(("deactivate", OLD), self.exercise())  # Equal run number is a valid retry.

    def test_rollback_requires_complete_request_and_matching_live_revision(self):
        for field, value in (("confirm_live", None), ("live_version", None), ("target_version", None),
                             ("lost_features", " "), ("reason", " ")):
            with self.subTest(field=field):
                self.assertEqual(self.exercise(rollback={**ROLLBACK, field: value},
                                               error=(ValueError, "Rollback requires")), [])
        self.assertEqual(self.exercise(rollback={**ROLLBACK, "confirm_live": NEW},
                                       error=(RuntimeError, "does not match serving revision")), [])

    def test_rollback_version_mismatches_do_not_mutate(self):
        for field, value in (("live_version", 12), ("target_version", 9)):
            with self.subTest(field=field):
                self.assertEqual(self.exercise(
                    rollback={**ROLLBACK, field: value}, live_image=f"{REPO}:11@{DIGEST}",
                    error=(RuntimeError, rf"serving {OLD} is version 11 .*target {NEW} is version 10")), [])


if __name__ == "__main__":
    unittest.main()
