#!/usr/bin/env python3
"""Offline contract tests for the Container Apps release stamp."""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
STAMP = REPO / "examples/bicep-aca-app-release"
SUB = "00000000-0000-0000-0000-000000000101"
RG = "rg-coe-msgpt-dev-eus"
SCOPE = f"/subscriptions/{SUB}/resourceGroups/{RG}"
REGISTRY = "crcoeaiplatformdeveus.azurecr.io"
IMAGE = f"{REGISTRY}/msgpt/api@sha256:" + "a" * 64
APP_ID = f"{SCOPE}/providers/Microsoft.App/containerApps/ca-msgpt-api-dev-eus"
CLIENT_ID = "00000000-0000-0000-0000-000000000201"
IDENTITY = f"{SCOPE}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-coe-msgpt-dev-eus"
CAPTURE = "OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT"
CONNECTION = "APPLICATIONINSIGHTS_CONNECTION_STRING"
RELEASE = "msgpt-app-eus-dev"
PILOT = "msgpt-pilot-eus-dev"


def bicep_cli() -> str:
    executable = "bicep.exe" if os.name == "nt" else "bicep"
    for candidate in (
        os.environ.get("BICEP_CLI"),
        shutil.which(executable),
        str(Path.home() / ".azure/bin" / executable),
    ):
        if candidate and Path(candidate).is_file():
            return candidate
    raise AssertionError("Bicep CLI v0.49.2 is required.")


def run(*args, **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(args, capture_output=True, text=True, timeout=120, **kwargs)


def snapshot(path: Path, mode: str, *, subscription_scope=False) -> subprocess.CompletedProcess:
    return run(
        bicep_cli(), "snapshot", str(path), "--mode", mode, "--deployment-name", path.stem,
        "--subscription-id", SUB, "--location", "eastus",
        "--tenant-id", "00000000-0000-0000-0000-000000000001",
        *(() if subscription_scope else ("--resource-group", RG)),
    )


def guard(changes: list, *flags) -> subprocess.CompletedProcess:
    return run(
        sys.executable, str(STAMP / "scripts/guard_whatif.py"), *flags,
        input=json.dumps({"status": "Succeeded", "changes": changes}),
    )


def change(kind: str, resource_id: str = APP_ID) -> dict:
    return {"resourceId": resource_id, "changeType": kind}


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="aca-release-")
        self.addCleanup(scratch.cleanup)
        self.copy = Path(scratch.name)

    def copy_stamp(self):
        shutil.copytree(STAMP, self.copy, dirs_exist_ok=True)

    def test_validate_both_snapshots(self):
        self.copy_stamp()
        for name in (RELEASE, PILOT):
            with self.subTest(config=name):
                filename = f"{name}.snapshot.json"
                shutil.copyfile(self.copy / "tests" / filename, self.copy / "configs" / filename)
                result = snapshot(self.copy / "configs" / f"{name}.bicepparam", "Validate")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_snapshots_own_only_an_internal_app_with_pinned_image_and_keyless_telemetry(self):
        for name, lane, role in ((RELEASE, "release", "api"), (PILOT, "pilot", "pilot")):
            with self.subTest(lane=lane):
                data = json.loads((STAMP / "tests" / f"{name}.snapshot.json").read_text(encoding="utf-8"))
                self.assertEqual(data["diagnostics"], [])
                app, = data["predictedResources"]
                self.assertEqual(app["type"], "Microsoft.App/containerApps")
                self.assertEqual(app["name"], f"ca-msgpt-{role}-dev-eus")
                self.assertEqual(app["identity"], {"type": "UserAssigned", "userAssignedIdentities": {IDENTITY: {}}})
                self.assertEqual(app["tags"]["Department Name"], "AI-CoE")
                self.assertEqual(app["tags"]["ReleaseLane"], lane)
                self.assertEqual(app["tags"]["DateModified"], "2026-01-01T00:00:00Z")
                self.assertEqual(app["tags"]["ModifiedBy"], "github-oidc@example.org")
                props = app["properties"]
                config = props["configuration"]
                self.assertEqual(config["registries"], [{"identity": IDENTITY, "server": REGISTRY}])
                self.assertEqual(config["activeRevisionsMode"], "Single")
                self.assertIs(config["ingress"]["external"], False)
                self.assertIs(config["ingress"]["allowInsecure"], False)
                self.assertEqual(config["ingress"]["targetPort"], 8080)
                self.assertEqual(config["secrets"], [])
                container, = props["template"]["containers"]
                env = {item["name"]: item["value"] for item in container["env"]}
                self.assertEqual(len(env), len(container["env"]))
                self.assertEqual(env["APP_IMAGE_DIGEST"], container["image"])
                self.assertRegex(container["image"], rf"^{re.escape(REGISTRY)}/msgpt/api@sha256:[a-f0-9]{{64}}$")
                self.assertEqual(env["APP_GIT_SHA"], "0" * 40)
                self.assertEqual(env[CAPTURE], "false")
                self.assertEqual(env["APPLICATIONINSIGHTS_AUTHENTICATION_STRING"], f"Authorization=AAD;ClientId={CLIENT_ID}")
                self.assertEqual(env["AZURE_CLIENT_ID"], CLIENT_ID)
                self.assertIn(f"/subscriptions/{SUB}/resourceGroups/rg-coe-monitor-dev-eus/", env[CONNECTION])
                self.assertIn("/Microsoft.Insights/components/appi-coe-msgpt-server-dev-eus", env[CONNECTION])
                self.assertTrue(env[CONNECTION].endswith("'2020-02-02').ConnectionString]"))
                self.assertEqual(env["OTEL_SERVICE_NAME"], f"msgpt-{role}")
                self.assertEqual(env["OTEL_AGENT_ID"], f"msgpt-{role}")
                self.assertEqual(env["AZURE_FOUNDRY_PROJECT_NAME"], "msgpt")
                self.assertEqual(env["AZURE_FOUNDRY_ENDPOINT"], "https://foundry.example.org/api/projects/msgpt")
                self.assertEqual(env["AI_GATEWAY_BASE_URL"], "https://gateway.example.org")
                suffix = "-pilot" if lane == "pilot" else ""
                self.assertEqual(env["OTEL_RESOURCE_ATTRIBUTES"], f"gen_ai.agent.id=msgpt-{role},deployment.environment=dev{suffix}")
                self.assertEqual(env.get("PARALLEL_TELEMETRY_ENABLED"), "true" if lane == "pilot" else None)
                self.assertEqual(
                    container["probes"],
                    [{"type": kind, "httpGet": {"path": "/healthz", "port": 8080, "scheme": "HTTP"}}
                     for kind in ("Startup", "Readiness", "Liveness")],
                )
                outputs = data["outputs"]
                self.assertEqual(set(outputs), {"containerAppName", "containerAppResourceId", "containerAppFqdn",
                                                "deployedImageDigest", "otelAgentId", "releaseLane"})
                self.assertEqual(outputs["containerAppResourceId"], app["id"])
                self.assertEqual(outputs["deployedImageDigest"], container["image"])
                self.assertEqual(outputs["releaseLane"], lane)
                self.assertEqual(outputs["otelAgentId"], env["OTEL_AGENT_ID"])

    def test_fail_expressions_block_invalid_releases(self):
        self.copy_stamp()
        configs = self.copy / "configs"
        release = (configs / f"{RELEASE}.bicepparam").read_text(encoding="utf-8")
        pilot = (configs / f"{PILOT}.bicepparam").read_text(encoding="utf-8")
        digest_error = "imageDigest must be"
        lane_error = "pilot release lane requires dev"
        env_error = "cannot override reserved release or telemetry variables"
        cases = {
            "mutable-tag": (release.replace(IMAGE, f"{REGISTRY}/msgpt/api:latest"), digest_error),
            "tag-plus-digest": (release.replace("/api@", "/api:latest@"), digest_error),
            "wrong-registry": (release.replace(REGISTRY, "unbound.example.org"), digest_error),
            "uppercase-hex": (release.replace("a" * 64, "A" * 64), digest_error),
            "non-hex": (release.replace("a" * 64, "z" * 64), digest_error),
            "short-hex": (release.replace("a" * 64, "a" * 63), digest_error),
            "long-hex": (release.replace("a" * 64, "a" * 65), digest_error),
            "empty-repo": (release.replace("/msgpt/api@", "/@"), digest_error),
            "pilot-uat": (pilot + "\nparam environmentName = 'uat'\n", lane_error),
            "pilot-prd": (pilot + "\nparam environmentName = 'prd'\n", lane_error),
        }
        for name in (CAPTURE, CONNECTION.lower()):
            injected = f"  envVars: [{{ name: '{name}', value: 'override' }}]"
            cases[name] = (release.replace("  targetPort: 8080", injected), env_error)
        secret_override = f"  secretBindings: [{{ appSecretName: 'credential', keyVaultSecretName: 'credential', envVarName: '{CAPTURE}' }}]"
        cases["secret-override"] = (release.replace("  targetPort: 8080", secret_override), env_error)
        for name, (content, message) in cases.items():
            with self.subTest(case=name):
                path = configs / f"{name}.bicepparam"
                path.write_text(content, encoding="utf-8")
                result = snapshot(path, "Overwrite")
                output = result.stdout + result.stderr
                self.assertNotEqual(result.returncode, 0, output)
                self.assertIn(message, output)

    def test_revision_mode_and_traffic_weights_are_not_configurable(self):
        self.copy_stamp()
        configs = self.copy / "configs"
        for lane in (RELEASE, PILOT):
            config = (configs / f"{lane}.bicepparam").read_text(encoding="utf-8")
            for prop, value in (("activeRevisionsMode", "'Multiple'"), ("trafficWeights", "[{ weight: 100 }]")):
                with self.subTest(lane=lane, property=prop):
                    path = configs / f"{lane}-{prop}.bicepparam"
                    path.write_text(config.replace("param app = {", f"param app = {{\n  {prop}: {value}"), encoding="utf-8")
                    result = snapshot(path, "Overwrite")
                    output = result.stdout + result.stderr
                    self.assertNotEqual(result.returncode, 0, output)
                    self.assertIn(f'The property "{prop}" is not allowed', output)

    def test_subscription_wrapper_and_versionless_secret_binding_without_ingress(self):
        self.copy_stamp()
        configs = self.copy / "configs"
        release = (configs / f"{RELEASE}.bicepparam").read_text(encoding="utf-8")
        custom = release.replace("../resources.bicep", "../main.bicep").replace(
            "  targetPort: 8080",
            "  envVars: [{ name: 'FEATURE_ENABLED', value: 'true' }]\n"
            "  secretBindings: [{ appSecretName: 'credential', keyVaultSecretName: 'runtime-token', envVarName: 'API_TOKEN' }]",
        )
        path = configs / "subscription.bicepparam"
        path.write_text(f"{custom}\nparam resourceGroupName = '{RG}'\n", encoding="utf-8")
        result = snapshot(path, "Overwrite", subscription_scope=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        data = json.loads(path.with_suffix(".snapshot.json").read_text(encoding="utf-8"))
        app, = data["predictedResources"]
        self.assertEqual(app["id"], APP_ID)
        props = app["properties"]
        self.assertIsNone(props["configuration"]["ingress"])
        secret, = props["configuration"]["secrets"]
        self.assertEqual(secret, {"name": "credential", "identity": IDENTITY,
                                  "keyVaultUrl": "https://kvcoemsgptdeveus.vault.azure.net/secrets/runtime-token"})
        container, = props["template"]["containers"]
        self.assertEqual(container["probes"], [])
        self.assertIn({"name": "API_TOKEN", "secretRef": "credential"}, container["env"])
        self.assertIn({"name": "FEATURE_ENABLED", "value": "true"}, container["env"])
        self.assertEqual(data["outputs"]["containerAppResourceId"], APP_ID)

    def test_guard_blocks_outside_mutations_deletes_and_ambiguous_results(self):
        outside = f"{SCOPE}/providers/Microsoft.App/managedEnvironments/shared"
        for kind, resource_id, rule in (
            ("Create", outside, "unauthorized_plane2_resource_type"),
            ("Modify", SCOPE, "unauthorized_plane2_resource_type"),
            ("Modify", f"{APP_ID}/authConfigs/current", "unauthorized_plane2_resource_type"),
            ("Delete", APP_ID, "unexpected_resource_delete"),
            ("Deploy", APP_ID, "unsupported_whatif_change"),
            ("Unsupported", APP_ID, "unsupported_whatif_change"),
            ("Unknown", APP_ID, "unsupported_whatif_change"),
        ):
            with self.subTest(kind=kind, id=resource_id):
                result = guard([change(kind, resource_id)])
                self.assertEqual(result.returncode, 1, result.stderr)
                payload = json.loads(result.stdout)
                self.assertFalse(payload["ok"])
                self.assertEqual(payload["error"], "whatif_guard_blocked")
                self.assertIn(rule, [item["rule"] for item in payload["violations"]])
        for raw in ("", "{}", "{", '{"status":"Failed","changes":[]}', '{"changes":[{}]}'):
            result = run(sys.executable, str(STAMP / "scripts/guard_whatif.py"), input=raw)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(json.loads(result.stdout)["violations"][0]["rule"], "invalid_whatif_input")

    def test_guard_rejects_top_level_error_even_on_success(self):
        for status in ({}, {"status": "Succeeded"}):
            with self.subTest(status=status):
                raw = json.dumps({**status, "changes": [], "error": {"code": "WhatIfFailed"}})
                result = run(sys.executable, str(STAMP / "scripts/guard_whatif.py"), input=raw)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(json.loads(result.stdout)["violations"][0]["rule"], "invalid_whatif_input")

    def test_guard_owned_rg_rejects_foreign_apps_and_non_app_resources(self):
        for resource_id, rule in (
            (APP_ID.replace(RG, f"{RG}-other"), "foreign_resource_group"),
            (APP_ID.replace(SUB, "00000000-0000-0000-0000-000000000102"), "foreign_resource_group"),
            (f"{APP_ID}/authConfigs/current", "unauthorized_plane2_resource_type"),
        ):
            with self.subTest(resource_id=resource_id):
                result = guard([change("Modify", resource_id)], "--owned-rg-id", SCOPE)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(json.loads(result.stdout)["violations"][0]["rule"], rule)
        result = guard([], "--owned-rg-id", RG)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(json.loads(result.stdout)["violations"][0]["rule"], "invalid_whatif_input")

    def test_guard_stdin_file_and_drift_mode(self):
        changes = [change("Create"), change("Modify", APP_ID.upper()), change("NoChange", SCOPE), change("Ignore", SCOPE)]
        result = guard(changes, "--fail-on-delete", "--owned-rg-id", SCOPE)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"ok": True, "material_changes": changes[:2]})
        path = self.copy / "whatif.json"
        path.write_text(json.dumps({"changes": changes, "error": None}), encoding="utf-8")
        result = run(sys.executable, str(STAMP / "scripts/guard_whatif.py"), "--input", str(path), "--fail-on-drift")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(json.loads(result.stdout)["violations"], [{"rule": "material_drift_detected"}])

    def test_public_repo_sanitization(self):
        files = [p for p in STAMP.rglob("*") if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts]
        files += [Path(__file__), REPO / ".github/scripts/snapshot.sh", REPO / ".github/workflows/bicep-validate.yml"]
        forbidden = (
            "med" + "star", "m" + "i2", "med" + "stargpt",
            "fu" + "ria", "over" + "lord", "verity" + "stream", "synop" + "tek",
            "10." + "118.", "10." + "116.", "az-eastus2-" + "mgmt-hub1-vnet",
        )
        for path in files:
            text = (path.relative_to(REPO).as_posix() + "\n" + path.read_text(encoding="utf-8")).casefold()
            for bad in forbidden:
                self.assertNotIn(bad, text, f"Forbidden customer identifier in {path.relative_to(REPO)}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
