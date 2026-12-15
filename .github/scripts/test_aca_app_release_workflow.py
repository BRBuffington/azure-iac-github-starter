"""Offline contract for the manual and reusable Plane 2 app release workflow."""

import hashlib
import json
import os
import re
import subprocess
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/aca-app-release.yml"
LINT = ROOT / ".github/workflows/workflow-lint.yml"
STAMP = "examples/bicep-aca-app-release"
SHA = "a" * 40
DIGEST = "example.azurecr.io/msgpt/api@sha256:" + "b" * 64
UUID = "00000000-0000-0000-0000-000000000001"
CD_UUID = "00000000-0000-0000-0000-000000000002"
PINS = {
    "actions/checkout": ("11d5960a326750d5838078e36cf38b85af677262", "v4"),
    "azure/login": ("a641126d1b8aa4d1fa005f4f92df94a3a4c4c906", "v3.1.0"),
    "azure/bicep-deploy": ("c66bb161da87636b24a64aa8e0a427645d846c57", "v2"),
    "actions/upload-artifact": ("ea165f8d65b6e75b540449e92b4886f43607fa02", "v4"),
}


class ActionsLoader(yaml.SafeLoader):
    """Keep `on` and `off` as keys instead of YAML 1.1 booleans."""


ActionsLoader.yaml_implicit_resolvers = {
    key: [(tag, regex) for tag, regex in values if tag != "tag:yaml.org,2002:bool"]
    for key, values in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
ActionsLoader.add_implicit_resolver(
    "tag:yaml.org,2002:bool", re.compile(r"^(?:true|false)$", re.IGNORECASE), list("tTfF")
)


def python_body(step):
    match = re.search(r"(?m)^[^\n]+ - <<'PY'\n([\s\S]*?)^PY$", step["run"])
    return compile(match[1], step["name"], "exec")


class AcaAppReleaseContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = WORKFLOW.read_text(encoding="utf-8")
        cls.workflow = yaml.load(cls.text, Loader=ActionsLoader)
        cls.preview = cls.workflow["jobs"]["preview"]
        cls.apply_job = cls.workflow["jobs"]["apply"]

    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.temp = Path(directory.name).resolve()
        files = {
            "PARAM_FILE": f"{STAMP}/configs/example.bicepparam",
            "TEMPLATE_FILE": f"{STAMP}/resources.bicep",
            "DOCKERFILE_PATH": "Dockerfile",
        }
        for path in files.values():
            fixture = self.temp / path
            fixture.parent.mkdir(parents=True, exist_ok=True)
            fixture.touch()
        self.env = {
            **files,
            "TARGET_ENV": "dev-pilot", "BUILD_MODE": "runner-buildx", "REQUEST_APPLY": "false",
            "RELEASE_BRANCH": "", "GITHUB_REF": "refs/heads/feat/example", "GITHUB_SHA": SHA,
            "VALIDATION_LEVEL": "ProviderNoRbac", "RESOURCE_GROUP": "rg-example", "STACK_NAME": "example-app",
            "ACR_LOGIN_SERVER": "example.azurecr.io", "IMAGE_REPOSITORY": "msgpt/api", "ACR_AGENT_POOL": "",
            "AZURE_TENANT": UUID, "AZURE_SUBSCRIPTION": UUID, "AZURE_CLIENT_ID": UUID,
            "CUSTOM_CA_BUNDLE_PATH": "", "RUNNER_TEMP": str(self.temp),
            "GITHUB_OUTPUT": str(self.temp / "out"), "GITHUB_ENV": str(self.temp / "env"),
            "RESOLVED_IMAGE_DIGEST": DIGEST, "GITHUB_STEP_SUMMARY": str(self.temp / "summary"),
        }

    def step(self, key, job=None):
        return next(s for s in (job or self.preview)["steps"] if s.get("id") == key or s.get("name") == key)

    def validate(self, **changes):
        out = Path(self.env["GITHUB_OUTPUT"])
        out.unlink(missing_ok=True)
        with patch.dict(os.environ, self.env | changes), patch.object(Path, "cwd", return_value=self.temp), \
                patch.object(subprocess, "check_output", return_value=SHA + "\n"):
            exec(python_body(self.step("validate")), {})
        return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines())

    def compile_params(self, lane="pilot", environment="dev", capture="false", **changes):
        params = {
            "releaseLane": {"value": lane}, "environmentName": {"value": environment},
            "telemetry": {"value": {"captureMessageContent": capture, "otelAgentId": "example-agent"}},
            "platformBinding": {"value": {"containerRegistryLoginServer": "example.azurecr.io"}},
        }
        raw = self.temp / "aca-release-params.raw.json"
        raw.write_text(json.dumps({"parametersJson": json.dumps({"parameters": params})}), encoding="utf-8")
        with patch.dict(os.environ, self.env | changes, clear=True):
            exec(python_body(self.step("Compile parameters and run guarded ARM what-if")), {})
        return json.loads((self.temp / "aca-release-params.json").read_text(encoding="utf-8"))["parameters"]

    def test_exact_input_contract_and_line_budget(self):
        triggers = self.workflow["on"]
        self.assertEqual(set(triggers), {"workflow_dispatch", "workflow_call"})
        dispatch, call = (triggers[key]["inputs"] for key in ("workflow_dispatch", "workflow_call"))
        required = {"parameters_file", "stack_name", "resource_group_name", "image_repository"}
        defaults = {
            "environment": "dev-pilot", "build_mode": "runner-buildx", "image_digest": "",
            "dockerfile_path": "Dockerfile", "apply": False, "register_external_agent": False,
        }
        self.assertLessEqual(len(dispatch), 10)
        self.assertLessEqual(len(self.text.splitlines()), 290)
        self.assertEqual(set(dispatch), required | defaults.keys())
        self.assertEqual(set(call), set(dispatch))
        for key in required:
            for config in (dispatch, call):
                self.assertEqual(config[key]["type"], "string")
                self.assertIs(config[key]["required"], True)
        for key, default in defaults.items():
            expected_type = "boolean" if isinstance(default, bool) else "string"
            for config in (dispatch, call):
                self.assertEqual(config[key]["default"], default)
                self.assertIsInstance(config[key]["default"], type(default))
            self.assertEqual(call[key]["type"], expected_type)
            self.assertEqual(dispatch[key]["type"], "choice" if "options" in dispatch[key] else expected_type)
        self.assertEqual(dispatch["environment"]["options"], ["dev-pilot", "dev", "uat", "prd"])
        self.assertEqual(dispatch["build_mode"]["options"], ["runner-buildx", "acr-agent-pool", "promote-digest"])

    def test_security_and_exact_version_pins(self):
        self.assertEqual(self.workflow["permissions"], {})
        self.assertEqual(self.workflow["concurrency"], {
            "group": "aca-app-release-${{ inputs.environment }}-${{ inputs.stack_name }}", "cancel-in-progress": False,
        })
        seen = set()
        for job in self.workflow["jobs"].values():
            self.assertEqual(job["permissions"], {"contents": "read", "id-token": "write"})
            for step in job["steps"]:
                self.assertNotRegex(step.get("run", ""), r"\$\{\{[^}]*\binputs\b")
                if "uses" in step:
                    name, sha = step["uses"].split("@")
                    self.assertRegex(sha, r"^[0-9a-f]{40}$")
                    self.assertEqual(sha, PINS[name][0])
                    self.assertIn(f"uses: {name}@{sha} # {PINS[name][1]}", self.text)
                    if name == "actions/checkout":
                        self.assertIs(step["with"]["persist-credentials"], False)
                    seen.add(name)
        self.assertEqual(seen, set(PINS))

    def test_pilot_feature_and_configured_release_branch(self):
        self.assertEqual(self.workflow["env"]["RELEASE_BRANCH"], "${{ vars.RELEASE_BRANCH || 'main' }}")
        self.assertEqual(self.validate()["reviewed_sha"], SHA)
        self.validate(GITHUB_REF="refs/heads/main", REQUEST_APPLY="true")
        self.validate(GITHUB_REF="refs/heads/master", RELEASE_BRANCH="master")
        for ref in ("refs/heads/feature/example", "refs/pull/42/merge", "refs/tags/main"):
            with self.subTest(ref=ref), self.assertRaisesRegex(SystemExit, "Pilot requires"):
                self.validate(GITHUB_REF=ref)
        with self.assertRaisesRegex(SystemExit, "Invalid RELEASE_BRANCH"):
            self.validate(RELEASE_BRANCH="bad/../branch")

    def test_release_lanes_and_promotion(self):
        self.validate(TARGET_ENV="dev")
        with self.assertRaisesRegex(SystemExit, "Dev apply requires"):
            self.validate(TARGET_ENV="dev", REQUEST_APPLY="true")
        self.validate(TARGET_ENV="dev", REQUEST_APPLY="true", GITHUB_REF="refs/heads/master", RELEASE_BRANCH="master")
        for target in ("uat", "prd"):
            common = {"TARGET_ENV": target, "RELEASE_BRANCH": "master"}
            self.validate(**common, GITHUB_REF="refs/heads/master", BUILD_MODE="promote-digest")
            for apply in ("true", "false"):
                with self.subTest(target=target, apply=apply), self.assertRaisesRegex(SystemExit, "require the release branch"):
                    self.validate(**common, REQUEST_APPLY=apply, BUILD_MODE="promote-digest")
                with self.subTest(target=target, apply=apply), self.assertRaisesRegex(SystemExit, "promote-digest"):
                    self.validate(**common, REQUEST_APPLY=apply, GITHUB_REF="refs/heads/master", BUILD_MODE="runner-buildx")

    def test_agent_pool_ca_exports_and_invalid_paths(self):
        with self.assertRaisesRegex(SystemExit, "default ACR Quick Tasks run outside the VNet"):
            self.validate(BUILD_MODE="acr-agent-pool")
        self.assertIn('${{ vars.ACR_AGENT_POOL }}', self.workflow["env"].values())
        bundle = self.temp / "corporate CA.pem"
        bundle.touch()
        self.assertEqual(self.workflow["env"]["CUSTOM_CA_BUNDLE_PATH"], "${{ vars.CUSTOM_CA_BUNDLE_PATH }}")
        self.validate(BUILD_MODE="acr-agent-pool", ACR_AGENT_POOL="privatepool", CUSTOM_CA_BUNDLE_PATH=str(bundle))
        exports = Path(self.env["GITHUB_ENV"]).read_text(encoding="utf-8").splitlines()
        for name in ("REQUESTS_CA_BUNDLE", "AZURE_CLI_CA_BUNDLE", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "PIP_CERT"):
            self.assertIn(f"{name}={bundle}", exports)
        with self.assertRaisesRegex(SystemExit, "FOUNDRY_PROJECT_ENDPOINT"):
            self.validate(REGISTER_EXTERNAL_AGENT="true")
        self.validate(REGISTER_EXTERNAL_AGENT="true", FOUNDRY_PROJECT_ENDPOINT="https://example.services.ai.azure.com/api/projects/proj")
        for invalid in ("missing.pem", f"{self.temp}/../corporate.pem", f"{bundle}\nNAME=value"):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(SystemExit, "Invalid CUSTOM_CA_BUNDLE_PATH"):
                self.validate(CUSTOM_CA_BUNDLE_PATH=invalid)
        with self.assertRaisesRegex(SystemExit, "Invalid PARAM_FILE"):
            self.validate(PARAM_FILE=f"{STAMP}/../configs/example.bicepparam")

    def test_apply_handoff_and_separate_oidc_identity(self):
        self.assertEqual(self.preview["environment"], "${{ inputs.environment }}")
        self.assertEqual(self.apply_job["environment"], "${{ inputs.environment }}-apply")
        self.assertEqual(self.apply_job["needs"], "preview")
        self.assertIn("inputs.apply == true && needs.preview.result == 'success'", self.apply_job["if"])
        self.assertEqual(self.apply_job["steps"][0]["with"]["ref"], "${{ needs.preview.outputs.reviewed_sha }}")
        self.assertEqual(self.preview["env"]["AZURE_CLIENT_ID"], "${{ vars.AZURE_CI_CLIENT_ID }}")
        self.assertEqual(self.apply_job["env"]["AZURE_CLIENT_ID"], "${{ vars.AZURE_CD_CLIENT_ID }}")
        for key in ("validate", "resolve", "Compile parameters and run guarded ARM what-if"):
            self.assertIs(self.step(key), self.step(key, self.apply_job))
        preview = self.validate(REQUEST_APPLY="true")
        approved = dict(VALIDATION_LEVEL="Provider", REQUEST_APPLY="true", PREVIEW_SHA=SHA,
                        PREVIEW_TARGET_HASH=preview["target_hash"], PREVIEW_IDENTITY_HASH=preview["identity_hash"])
        self.validate(**approved, AZURE_CLIENT_ID=CD_UUID)
        with self.assertRaisesRegex(SystemExit, "different CI/CD OIDC identity"):
            self.validate(**approved)
        with self.assertRaisesRegex(SystemExit, "Target differs"):
            self.validate(**approved, AZURE_CLIENT_ID=CD_UUID, RESOURCE_GROUP="rg-different")
        with self.assertRaisesRegex(SystemExit, "Target differs"):
            self.validate(**(approved | {"PREVIEW_SHA": "b" * 40}), AZURE_CLIENT_ID=CD_UUID)

    def test_digest_resolution_and_guarded_stack_operations(self):
        resolve = self.step("resolve")["run"]
        self.assertIn('if [[ "$VALIDATION_LEVEL" == Provider ]]; then mode=promote-digest IMAGE_DIGEST="$PREVIEW_IMAGE_DIGEST"; fi', resolve)
        for expected in (
            "az acr login", "docker buildx build", "containerimage.digest", "az acr build",
            '--agent-pool "$ACR_AGENT_POOL"', "sha256:[0-9a-f]{64}",
            '--image "$IMAGE_REPOSITORY@$digest"', '[[ "$actual" == "$digest" ]]',
        ):
            self.assertIn(expected, resolve)
        self.assertEqual(self.apply_job["env"]["PREVIEW_IMAGE_DIGEST"], "${{ needs.preview.outputs.resolved_image_digest }}")
        steps = self.apply_job["steps"]
        guard = self.step("Compile parameters and run guarded ARM what-if", self.apply_job)
        self.assertIn("guard_whatif.py", guard["run"])
        self.assertIn('--owned-rg-id "/subscriptions/$AZURE_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP"', guard["run"])
        self.assertIn("--fail-on-delete", guard["run"])
        self.assertIn(".github/scripts/explain_whatif.py", guard["run"])
        stack = [s for s in steps if s.get("uses", "").startswith("azure/bicep-deploy@")]
        self.assertEqual([s["with"]["operation"] for s in stack], ["whatIf", "create"])
        self.assertLess(steps.index(guard), steps.index(stack[0]))
        for step in stack:
            self.assertNotIn("continue-on-error", step)
            with_ = step["with"]
            self.assertEqual(with_["type"], "deploymentStack")
            self.assertEqual(with_["scope"], "resourceGroup")
            self.assertEqual(with_["action-on-unmanage-resources"], "detach")
            self.assertIs(with_["deny-settings-apply-to-child-scopes"], True)
            self.assertEqual(with_["deny-settings-mode"],
                             '${{ contains(fromJSON(\'["uat", "prd"]\'), inputs.environment) && \'denyWriteAndDelete\' || \'denyDelete\' }}')
        self.assertEqual(*[{k: v for k, v in s["with"].items() if k != "operation"} for s in stack])

    def test_compiled_parameter_lane_and_telemetry_contract(self):
        params = self.compile_params()
        self.assertEqual(params["imageDigest"], {"value": DIGEST})
        self.assertEqual(params["gitRevisionSha"], {"value": SHA})
        for target in ("dev", "uat", "prd"):
            self.compile_params(lane="release", environment=target, TARGET_ENV=target)
            with self.subTest(target=target), self.assertRaisesRegex(SystemExit, "release lane"):
                self.compile_params(TARGET_ENV=target)
        for capture in ("true", True, False):
            with self.subTest(capture=capture), self.assertRaisesRegex(
                SystemExit, "OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT must be false"
            ):
                self.compile_params(capture=capture)

    def test_revision_and_foundry_registration_contract(self):
        step = self.step("Capture rollback before deployment or verify the deployed revision", self.apply_job)
        python_body(step)
        steps = self.apply_job["steps"]
        create = next(s for s in steps if s.get("with", {}).get("operation") == "create")
        indexes = [i for i, candidate in enumerate(steps) if candidate is step]
        self.assertLess(indexes[0], steps.index(create))
        self.assertGreater(indexes[1], steps.index(create))
        for field in ("git_sha", "image_digest", "release_lane", "aca_revision", "previous_rollback_digest",
                      "otel_agent_id", "capture_message_content"):
            self.assertIn(field, step["run"])
        self.assertIn('"OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT": "false"', step["run"])
        register = self.step("Register the external agent in Foundry", self.apply_job)
        self.assertEqual(register["if"], "${{ inputs.register_external_agent == true }}")
        self.assertEqual(self.workflow["env"]["FOUNDRY_PROJECT_ENDPOINT"], "${{ vars.FOUNDRY_PROJECT_ENDPOINT }}")
        for text in ("python3 -m venv", "azure-ai-projects>=2.11.0", "get(agent_name=",
                     "ExternalAgentDefinition(otel_agent_id=otel_agent_id)", "ResourceNotFoundError"):
            self.assertIn(text, register["run"])
        python_body(register)

    def test_revision_requires_the_reviewed_image_sha_and_disabled_capture(self):
        self.compile_params()
        env = self.env | {"ACA_RELEASE_APP": "example-app", "PREVIOUS_ROLLBACK_DIGEST": DIGEST[:-1] + "c"}
        revision = "example-app--release"
        flags = {"OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT": "false", "APP_GIT_SHA": SHA}
        container = {"image": DIGEST, "env": [{"name": k, "value": v} for k, v in flags.items()]}
        props = {"active": True, "provisioningState": "Provisioned", "healthState": "Healthy",
                 "runningState": "Running", "template": {"containers": [container]}}
        program = python_body(self.step("Capture rollback before deployment or verify the deployed revision", self.apply_job))

        def fake_az(argv):
            self.assertEqual(argv[:2], ["az", "containerapp"])
            payload = revision if argv[2] == "show" else [{"name": revision, "properties": props}]
            return json.dumps(payload).encode()

        with patch.dict(os.environ, env, clear=True), patch.object(subprocess, "check_output", side_effect=fake_az), \
                patch.object(time, "sleep"):
            for health in ("Healthy", "None"):
                with self.subTest(healthState=health), patch.dict(props, healthState=health):
                    with self.assertRaises(SystemExit) as result:
                        exec(program, {})
                    self.assertEqual(result.exception.code, 0)
            for field, value in (("provisioningState", "Provisioning"), ("provisioningState", "Failed"),
                                 ("provisioningState", "Succeeded"), ("healthState", "Unhealthy"),
                                 ("runningState", "Degraded"), ("runningState", "Failed")):
                with self.subTest(field=field, value=value), patch.dict(props, {field: value}), \
                        self.assertRaisesRegex(SystemExit, "reviewed digest"):
                    exec(program, {})
            for index, value in ((0, "true"), (1, "b" * 40)):
                with patch.dict(container["env"][index], {"value": value}), self.assertRaisesRegex(SystemExit, "reviewed digest"):
                    exec(program, {})
        record = json.loads((self.temp / "aca-release-record.json").read_text(encoding="utf-8"))
        self.assertEqual(record["aca_revision"], revision)
        self.assertEqual(record["previous_rollback_digest"], env["PREVIOUS_ROLLBACK_DIGEST"])
        self.assertIs(record["capture_message_content"], False)

    def test_lint_step_and_client_agnostic_public_files(self):
        lint = yaml.load(LINT.read_text(encoding="utf-8"), Loader=ActionsLoader)
        step = next(s for s in lint["jobs"]["actionlint"]["steps"] if "Test Bicep CD" in s.get("name", ""))
        self.assertIn('"$python" .github/scripts/test_aca_app_release_workflow.py', step["run"])
        # Match denylisted substrings without putting the private vocabulary in public source.
        fingerprints = {
            3: {"d98d73c43889d793b62c82c3954fbda00a9c05f63677c495d5638c65a26c0d91"},
            5: {"3263dc21a4e942493e53b3766b73cf785a0fd948bede8323dc96c1af516ca866"},
            7: {"d140773f11eadf327425e01c97efd7a4d07e048da55cfdb1a68df1c578a3546f",
                "129bd026cfa96e81a6bd0b14e104c4cd8209a3b45c8898146cc5f7272dbcbc72",
                "af88a5a8806306f7f8d871154c766f03418bb9d1ca69f30b4e7d9fda4558d60b"},
            8: {"0c3d12fd939e7a923853100f68bc9f1844adaf845c88091caa157336cc7cd874",
                "f47a896b13567af817e1cba369d6cd11736fcca3f93bfdd484383ddbb490f8ec"},
            10: {"7c4868a630303d1bd933e0bd3d0ae73e70045c2798e5eaa10a4078a0e59d7d75"},
            12: {"de0332946105b6f955f9057c1808ab26df0336eb019ff98ca31d7d89fce31dfe"},
            25: {"dfbf7c6d296335a0bb650a25e0c927bd10a237fe1eb1599bb5775bc76faba32b"},
        }
        title = "Promote Plane 2 Container App releases by verified digest"
        entries = (ROOT / "DECISIONS.md").read_text(encoding="utf-8").split("\n### ")[1:]
        decisions = next((entry for entry in entries if entry.partition("\n")[0].partition(" — ")[2] == title), None)
        self.assertIsNotNone(decisions, f"Missing decision heading: {title}")
        paths = {WORKFLOW.name: self.text, LINT.name: LINT.read_text(encoding="utf-8"),
                 "DECISIONS.md (new entry)": decisions, Path(__file__).name: Path(__file__).read_text(encoding="utf-8")}
        for path, text in paths.items():
            data = text.casefold().encode()
            for size, blocked in fingerprints.items():
                found = any(hashlib.sha256(data[i:i + size]).hexdigest() in blocked for i in range(len(data) - size + 1))
                self.assertFalse(found, f"Disallowed private identifier in {path}")


if __name__ == "__main__":
    unittest.main()
