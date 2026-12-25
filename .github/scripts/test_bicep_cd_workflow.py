"""Offline contract for the reusable and operator Bicep promotion paths."""

import json
import os
import re
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/bicep-cd.yml"
WORKFLOW_LINT = ROOT / ".github/workflows/workflow-lint.yml"
ROOTS = {
    "examples/bicep-ai-spoke-network",
    "examples/bicep-ai-shared-services",
    "examples/bicep-ai-foundry-hub",
    "examples/bicep-ai-workload-stamp",
    "examples/bicep-github-runners",
}
PINS = {
    "actions/checkout": ("11d5960a326750d5838078e36cf38b85af677262", "v4"),
    "azure/login": ("a641126d1b8aa4d1fa005f4f92df94a3a4c4c906", "v3.1.0"),
    "azure/bicep-deploy": ("c66bb161da87636b24a64aa8e0a427645d846c57", "v2"),
    "actions/upload-artifact": ("ea165f8d65b6e75b540449e92b4886f43607fa02", "v4"),
}
SUBSCRIPTION = "00000000-0000-0000-0000-000000000001"
OWNED_RG = f"/subscriptions/{SUBSCRIPTION}/resourceGroups/rg-owned"
SHA = "a" * 40


class ActionsLoader(yaml.SafeLoader):
    """Treat `on` and `off` as strings (GitHub uses YAML 1.2 booleans)."""


ActionsLoader.yaml_implicit_resolvers = {
    key: [(tag, regex) for tag, regex in values if tag != "tag:yaml.org,2002:bool"]
    for key, values in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
ActionsLoader.add_implicit_resolver(
    "tag:yaml.org,2002:bool", re.compile(r"^(?:true|false)$", re.IGNORECASE), list("tTfF")
)


def python_body(step):
    header, footer = "python3 - <<'PY'", "\nPY\n"
    body = step["run"]
    assert body.startswith(header + "\n") and body.endswith(footer)
    return compile(body[len(header) + 1 : -len(footer)], step["name"], "exec")


class BicepCdContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = WORKFLOW.read_text(encoding="utf-8")
        cls.workflow = yaml.load(cls.text, Loader=ActionsLoader)
        cls.jobs = cls.workflow["jobs"]
        cls.preview = cls.jobs["preview"]
        cls.apply_job = cls.jobs["apply"]

    def test_dispatch_and_reusable_inputs_match(self):
        triggers = self.workflow["on"]
        self.assertEqual(set(triggers), {"workflow_dispatch", "workflow_call"})
        dispatch = triggers["workflow_dispatch"]["inputs"]
        reusable = triggers["workflow_call"]["inputs"]
        required = {"stack_root", "parameters_file", "stack_name", "resource_group_name"}
        defaults = {
            "environment": "dev", "scope": "resourceGroup", "location": "eastus",
            "apply": False, "deny_settings_mode": "denyDelete", "deny_settings_excluded_actions": "",
        }
        self.assertLessEqual(len(dispatch), 10)
        self.assertEqual(set(dispatch), required | defaults.keys())
        self.assertEqual(set(reusable) - set(dispatch), {"approved_supernet", "reserved_cidrs_file"})
        self.assertEqual(set(dispatch["stack_root"]["options"]), ROOTS)
        self.assertEqual(dispatch["stack_root"]["type"], "choice")
        for name in required:
            self.assertIs(dispatch[name]["required"], True)
            self.assertIs(reusable[name]["required"], True)
        for name, value in defaults.items():
            with self.subTest(input=name):
                self.assertEqual(dispatch[name]["default"], value)
                self.assertEqual(reusable[name]["default"], value)
                self.assertEqual(reusable[name]["type"], "boolean" if name == "apply" else "string")
        self.assertIs(dispatch["apply"]["default"], False)
        self.assertIs(reusable["apply"]["default"], False)
        self.assertEqual(dispatch["apply"]["type"], "boolean")

    def test_actions_use_only_approved_pins(self):
        used = set()
        for job in self.jobs.values():
            self.assertNotIn("uses", job)
            for step in job["steps"]:
                if "uses" not in step:
                    continue
                action, pin = step["uses"].split("@")
                self.assertRegex(pin, r"^[0-9a-f]{40}$")
                sha, version = PINS[action]
                self.assertEqual(pin, sha)
                self.assertIn(f"uses: {action}@{sha} # {version}", self.text)
                if action == "actions/checkout":
                    self.assertIs(step["with"]["persist-credentials"], False)
                used.add(action)
        self.assertEqual(used, set(PINS))

    def test_permissions_and_no_direct_input_interpolation(self):
        self.assertEqual(self.workflow["permissions"], {})
        self.assertEqual(set(self.jobs), {"preview", "apply"})
        for job in self.jobs.values():
            self.assertEqual(job["permissions"], {"contents": "read", "id-token": "write"})
            for step in job["steps"]:
                self.assertNotRegex(step.get("run", ""), r"\$\{\{[^}]*\binputs\b")
        concurrency = self.workflow["concurrency"]
        self.assertIs(concurrency["cancel-in-progress"], False)
        self.assertIn("inputs.environment", concurrency["group"])
        self.assertIn("inputs.stack_name", concurrency["group"])

    def test_apply_gate_and_reviewed_checkout(self):
        self.assertEqual(self.apply_job["needs"], "preview")
        gate = " ".join(self.apply_job["if"].split())
        self.assertEqual(
            gate,
            "${{ (github.event_name == 'workflow_dispatch' || github.event_name == 'workflow_call') "
            "&& inputs.apply == true && needs.preview.result == 'success' }}",
        )
        self.assertEqual(self.preview["outputs"]["reviewed_sha"], "${{ steps.validate.outputs.reviewed_sha }}")
        self.assertEqual(self.apply_job["steps"][0]["with"]["ref"], "${{ needs.preview.outputs.reviewed_sha }}")
        self.assertEqual(self.preview["steps"][0]["with"]["ref"], "${{ github.sha }}")

    def test_runs_on_uses_repository_labels_for_the_requested_tier(self):
        routes = []
        for tier in ("prd", "uat", "dev"):
            var = f"vars.RUNNER_LABELS_{tier.upper()}"
            routes.append(f"inputs.environment == '{tier}' && {var} && fromJSON({var})")
        routes += ["vars.RUNNER_LABELS && fromJSON(vars.RUNNER_LABELS)", "'ubuntu-latest'"]
        for job in ("preview", "apply"):
            with self.subTest(job=job):
                self.assertEqual(
                    " ".join(self.jobs[job]["runs-on"].split()),
                    "${{ " + " || ".join(routes) + " }}",
                )

    def test_oidc_identities_are_separated_by_environment(self):
        for job, tier, client_var, level in (
            (self.preview, "", "CI", "ProviderNoRbac"),
            (self.apply_job, "-apply", "CD", "Provider"),
        ):
            self.assertEqual(job["environment"], "${{ inputs.environment }}" + tier)
            self.assertEqual(job["env"]["VALIDATION_LEVEL"], level)
            login_name = "Azure login (read-only OIDC)" if not tier else "Azure login (deployment OIDC)"
            login = next(s for s in job["steps"] if s.get("name") == login_name)
            self.assertEqual(login["with"], {
                "client-id": "${{ vars.AZURE_" + client_var + "_CLIENT_ID }}",
                "tenant-id": "${{ vars.AZURE_TENANT_ID }}",
                "subscription-id": "${{ vars.AZURE_SUBSCRIPTION_ID }}",
            })
            self.assertLess(job["steps"].index(login), job["steps"].index(self.guard_step(job)))
    def test_guard_and_stack_what_if_precede_detach_only_create(self):
        def operations(job):
            return [step for step in job["steps"] if step.get("uses", "").startswith("azure/bicep-deploy@")]

        self.assertEqual(operations(self.preview), [])
        stack_steps = operations(self.apply_job)
        self.assertEqual([step["with"]["operation"] for step in stack_steps], ["whatIf", "create"])
        self.assertLess(self.apply_job["steps"].index(self.guard_step(self.apply_job)),
                        self.apply_job["steps"].index(stack_steps[0]))
        for step in stack_steps:
            self.assertEqual(step["with"]["type"], "deploymentStack")
            self.assertEqual(step["with"]["bicep-version"], "0.49.2")
            for key in ("action-on-unmanage-resources", "action-on-unmanage-resourcegroups"):
                self.assertEqual(step["with"][key], "detach")
            for bypass in ("if", "continue-on-error"):
                self.assertNotIn(bypass, step)
        self.assertEqual(
            {k: v for k, v in stack_steps[0]["with"].items() if k != "operation"},
            {k: v for k, v in stack_steps[1]["with"].items() if k != "operation"},
        )
        artifact = next(s for s in self.preview["steps"] if s.get("uses", "").startswith("actions/upload-artifact@"))
        self.assertEqual(
            artifact["with"]["path"].splitlines(),
            ["${{ runner.temp }}/bicep-cd-preview.json", "${{ runner.temp }}/bicep-cd-whatif-summary.json"],
        )
        self.assertEqual(artifact["with"]["retention-days"], 5)

    def test_advisory_classifier_keeps_raw_payload_local_and_uploads_only_sanitized_files(self):
        summary_step = next(
            step for step in self.preview["steps"] if step.get("name") == "Render advisory ARM what-if summary"
        )
        guard = self.guard_step(self.preview)
        upload = next(
            step for step in self.preview["steps"] if step.get("name") == "Upload preview artifacts"
        )
        self.assertEqual(self.preview["steps"].index(summary_step), self.preview["steps"].index(guard) + 1)
        self.assertLess(self.preview["steps"].index(summary_step), self.preview["steps"].index(upload))
        self.assertNotIn("continue-on-error", summary_step)
        self.assertIn(".github/scripts/explain_whatif.py", summary_step["run"])
        self.assertIn("--input \"$RUNNER_TEMP/bicep-cd-whatif.json\"", summary_step["run"])
        self.assertIn("--markdown-output \"$GITHUB_STEP_SUMMARY\"", summary_step["run"])
        self.assertIn("--json-output \"$RUNNER_TEMP/bicep-cd-whatif-summary.json\"", summary_step["run"])
        uploaded_paths = upload["with"]["path"].splitlines()
        self.assertNotIn("${{ runner.temp }}/bicep-cd-whatif.json", uploaded_paths)
        self.assertIn("${{ runner.temp }}/bicep-cd-whatif-summary.json", uploaded_paths)
        self.assertIn("advisory", self.text.lower())
        self.assertIn("never bypasses", self.text.lower())
        self.assertIn("guard_whatif.py remains", self.text)
        self.assertIn("bicep-cd-whatif.json", self.guard_step(self.preview)["run"])

    def test_optional_post_apply_posture_audit_is_read_only_and_strict(self):
        steps = self.apply_job["steps"]
        create = next(s for s in steps if s.get("with", {}).get("operation") == "create")
        login = next(s for s in steps if s.get("name") == "Azure login (read-only post-apply posture OIDC)")
        audit = next(s for s in steps if s.get("name") == "Verify post-apply secret posture")
        audit_if = "${{ vars.BICEP_POST_DEPLOY_POSTURE_AUDIT == 'true' }}"
        login_if = "${{ vars.BICEP_POST_DEPLOY_POSTURE_AUDIT == 'true' && vars.AZURE_POSTURE_CLIENT_ID != '' }}"
        self.assertLess(steps.index(create), steps.index(login))
        self.assertEqual(create["with"]["deny-settings-excluded-actions"], "${{ env.DENY_EXCLUSIONS }}")
        prune = steps[steps.index(create) + 1]
        self.assertEqual(steps.index(prune) + 1, steps.index(login))
        self.assertIn("env.RUNNER_PLAN_SUBJECTS != ''", prune["if"])
        self.assertIn('re.fullmatch(r"gh-[a-z0-9]{13}", name)', prune["run"])
        lint = next(s for s in steps if s.get("name") == "Lint template and compile parameters")
        env = dict(self.preview["env"], STACK_ROOT="examples/bicep-github-runners", TEMPLATE_FILE="", PARAM_FILE="")
        with patch.dict(os.environ, env), patch("subprocess.run"), patch("subprocess.check_output") as az:
            for flag in (True, False):
                az.return_value = json.dumps({"parameters": {"workflowOidc": {"value": {"createApplyManagedIdentity": flag}}}})
                with self.assertRaisesRegex(SystemExit, "required reviewers" if flag else "^0$"):
                    exec(python_body(lint), {})
        self.assertLess(steps.index(login), steps.index(audit))
        self.assertEqual(login["if"], login_if)
        self.assertEqual(audit["if"], audit_if)
        self.assertEqual(login["with"]["client-id"], "${{ vars.AZURE_POSTURE_CLIENT_ID }}")
        run = audit["run"]
        for required in (
            ".github/scripts/secret-posture.py",
            '--subscription "$AZURE_SUBSCRIPTION"',
            "rg_args=()",
            'if [[ -n "${RESOURCE_GROUP:-}" ]]; then',
            'rg_args=(--resource-group "$RESOURCE_GROUP")',
            '"${rg_args[@]}"',
            "--strict",
            'cat "$report" >> "$GITHUB_STEP_SUMMARY"',
        ):
            self.assertIn(required, run)
        self.assertNotIn('--resource-group ""', run)
        self.assertNotIn("AZURE_CD_CLIENT_ID", run)
        self.assertNotIn("AZURE_CI_CLIENT_ID", self.text[self.text.index(login["name"]):])
        self.assertLessEqual(len(self.workflow["on"]["workflow_dispatch"]["inputs"]), 10)

    def test_workflow_lint_covers_classifier_and_guard_contracts(self):
        text = WORKFLOW_LINT.read_text(encoding="utf-8")
        lint = yaml.load(text, Loader=ActionsLoader)
        expected = {
            ".github/workflows/**",
            ".github/scripts/test_bicep_cd_workflow.py",
            ".github/scripts/test_aca_app_release_workflow.py",
            ".github/scripts/secret-posture.py",
            ".github/scripts/test_secret_posture.py",
            ".github/scripts/explain_whatif.py",
            ".github/scripts/test_explain_whatif.py",
            "examples/*/scripts/guard_whatif.py",
            ".github/scripts/test_aca_promotion.py",
            "examples/bicep-aca-promotion/**",
        }
        self.assertEqual(set(lint["on"]["pull_request"]["paths"]), expected)
        step = next(s for s in lint["jobs"]["actionlint"]["steps"] if "Test Bicep CD" in s.get("name", ""))
        self.assertIn(".github/scripts/test_bicep_cd_workflow.py", step["run"])
        self.assertIn(".github/scripts/test_aca_promotion.py", step["run"])
        self.assertIn(".github/scripts/test_explain_whatif.py", step["run"])
        self.assertIn(".github/scripts/test_secret_posture.py", step["run"])

    def test_input_validation_rejects_unsafe_paths_scopes_and_protected_branch_applies(self):
        step = next(s for s in self.preview["steps"] if s.get("id") == "validate")
        self.assertIn(step, self.apply_job["steps"])
        self.assertEqual(step["env"]["RELEASE_BRANCH"], "${{ vars.RELEASE_BRANCH || 'main' }}")
        code = python_body(step)
        with TemporaryDirectory() as directory:
            cwd = Path(directory).resolve()
            stack_root = "examples/bicep-ai-shared-services"
            stack = cwd / stack_root
            (stack / "configs").mkdir(parents=True)
            (stack / "scripts").mkdir()
            for path in ("resources.bicep", "main.bicep", "scripts/guard_whatif.py"):
                (stack / path).touch()
            (stack / "configs/example.bicepparam").write_text("using '../resources.bicep'\n", encoding="utf-8")
            env = {
                "STACK_ROOT": stack_root, "PARAM_FILE": f"{stack_root}/configs/example.bicepparam",
                "TARGET_ENV": "prd", "SCOPE": "resourceGroup", "STACK_NAME": "example-stack",
                "RESOURCE_GROUP": "rg-owned", "REQUEST_APPLY": "false", "DENY_MODE": "denyDelete",
                "DENY_EXCLUSIONS": "", "LOCATION": "eastus", "VALIDATION_LEVEL": "ProviderNoRbac",
                "GITHUB_REF": "refs/heads/feature", "GITHUB_SHA": SHA,
                "RESERVED_CIDRS_FILE": "", "APPROVED_SUPERNET": "", "RUNNER_TEMP": str(cwd),
                "GITHUB_OUTPUT": str(cwd / "output"), "GITHUB_ENV": str(cwd / "env"),
            }
            with patch.object(Path, "cwd", return_value=cwd), patch.object(
                subprocess, "check_output", return_value=SHA + "\n"
            ):
                with patch.dict(os.environ, env, clear=True):
                    exec(code, {})
                self.assertIn(f"reviewed_sha={SHA}\n", (cwd / "output").read_text(encoding="utf-8"))
                for overrides, message in (
                    ({"VALIDATION_LEVEL": "Provider"}, "Apply was not requested"),
                    ({"PARAM_FILE": f"{stack_root}/../example.bicepparam"}, "Invalid parameters_file"),
                    ({"PARAM_FILE": f"{stack_root}/configs/absent.bicepparam"}, "must be a regular file"),
                    ({"SCOPE": "subscription"}, "must use the stack root's main.bicep"),
                ):
                    with self.subTest(overrides=overrides), patch.dict(os.environ, env | overrides, clear=True):
                        with self.assertRaisesRegex(SystemExit, message):
                            exec(code, {})

                for target_env in ("uat", "prd"):
                    apply_env = env | {"REQUEST_APPLY": "true", "TARGET_ENV": target_env}
                    for branch_var, ref, error in (
                        (None, "refs/heads/main", None),
                        ("", "refs/heads/main", None),
                        (None, "refs/heads/feature/test", "UAT and PRD apply require refs/heads/main."),
                        ("master", "refs/heads/master", None),
                        ("master", "refs/heads/main", "UAT and PRD apply require refs/heads/master."),
                        ("master", "refs/heads/feature/test", "UAT and PRD apply require refs/heads/master."),
                        ("release/stable", "refs/heads/release/stable", None),
                        ("../bad", "refs/heads/../bad", "Invalid release branch."),
                        ("/leading", "refs/heads//leading", "Invalid release branch."),
                    ):
                        branch_env = apply_env | {"GITHUB_REF": ref}
                        if branch_var is not None:
                            branch_env["RELEASE_BRANCH"] = branch_var
                        with self.subTest(target_env=target_env, release_branch=branch_var, ref=ref), patch.dict(
                            os.environ, branch_env, clear=True
                        ):
                            if error is None:
                                exec(code, {})
                            else:
                                with self.assertRaisesRegex(SystemExit, f"^{re.escape(error)}$"):
                                    exec(code, {})

    def test_apply_identity_and_target_must_match_the_preview_contract(self):
        step = next(s for s in self.preview["steps"] if s.get("id") == "check_identity")
        self.assertIn(step, self.apply_job["steps"])
        code = python_body(step)
        with TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            env = {
                "VALIDATION_LEVEL": "ProviderNoRbac", "GITHUB_OUTPUT": str(output),
                "CI_CLIENT_ID": SUBSCRIPTION, "AZURE_TENANT": SUBSCRIPTION,
                "AZURE_SUBSCRIPTION": SUBSCRIPTION, "APPROVED_SUPERNET": "", "RESERVED_CIDRS_FILE": "",
            }
            with patch.dict(os.environ, env):
                exec(code, {})
            values = dict(line.split("=", 1) for line in output.read_text(encoding="utf-8").splitlines())
            apply_env = env | {
                "VALIDATION_LEVEL": "Provider", "CD_CLIENT_ID": "00000000-0000-0000-0000-000000000002",
                "PREVIEW_TARGET_HASH": values["target_hash"], "PREVIEW_IDENTITY_HASH": values["identity_hash"],
            }
            with patch.dict(os.environ, apply_env):
                exec(code, {})
            for overrides, message in (
                ({"CD_CLIENT_ID": SUBSCRIPTION}, "different Azure identity"),
                ({"AZURE_SUBSCRIPTION": apply_env["CD_CLIENT_ID"]}, "differs from preview"),
                ({"APPROVED_SUPERNET": "192.0.2.0/24"}, "CIDR policy differs from preview"),
            ):
                with self.subTest(overrides=overrides), patch.dict(os.environ, apply_env | overrides):
                    with self.assertRaisesRegex(SystemExit, message):
                        exec(code, {})

    @staticmethod
    def guard_step(job):
        return next(s for s in job["steps"] if s.get("name") == "Run guarded ARM what-if")

    def run_guard(self, directory, stack_root, change):
        payload = json.dumps({"status": "Succeeded", "changes": [change]}).encode()
        directory = Path(directory)
        env = {
            "AZURE_SUBSCRIPTION": SUBSCRIPTION, "RESOURCE_GROUP": "rg-owned", "SCOPE": "subscription",
            "LOCATION": "eastus", "STACK_ROOT": stack_root, "TEMPLATE_FILE": "main.bicep",
            "PARAM_FILE": "configs/sub.bicepparam", "VALIDATION_LEVEL": "ProviderNoRbac",
            "APPROVED_SUPERNET": "", "RESERVED_CIDRS_FILE": "", "GITHUB_SHA": SHA,
            "RUNNER_TEMP": str(directory), "GITHUB_STEP_SUMMARY": str(directory / "summary"),
        }
        run = subprocess.run

        def fake_az(argv, **kwargs):
            if argv[0] == "az":
                self.assertEqual(argv[:4], ["az", "deployment", "sub", "what-if"])
                self.assertIn("FullResourcePayloads", argv)
                self.assertIn("ProviderNoRbac", argv)
                return subprocess.CompletedProcess(argv, 0, payload)
            # Execute the real guard locally, not Azure CLI; verify its stdin.
            self.assertEqual(argv[0], sys.executable)
            self.assertEqual(kwargs["input"], payload)
            return run(argv, cwd=ROOT, **kwargs)

        with patch.dict(os.environ, env), patch.object(subprocess, "run", side_effect=fake_az):
            exec(python_body(self.guard_step(self.preview)), {})

    def test_all_five_subscription_guards_receive_supported_ownership_options(self):
        for stack in sorted(ROOTS):
            with self.subTest(stack=stack), TemporaryDirectory() as directory:
                self.run_guard(directory, stack, {
                    "resourceId": OWNED_RG, "changeType": "Create", "after": {"sample": "do-not-publish"},
                })
                summary = (Path(directory) / "bicep-cd-preview.json").read_text(encoding="utf-8")
                self.assertEqual(json.loads(summary)["change_counts"]["Create"], 1)
                self.assertNotIn(OWNED_RG, summary)
                self.assertNotIn("do-not-publish", summary)
                markdown = (Path(directory) / "summary").read_text(encoding="utf-8")
                self.assertIn(SHA, markdown)
                self.assertNotIn("do-not-publish", markdown)
                raw_path = Path(directory) / "bicep-cd-whatif.json"
                raw = raw_path.read_bytes()
                self.assertIn(b"do-not-publish", raw)
                self.assertEqual(json.loads(raw)["changes"][0]["resourceId"], OWNED_RG)

                sanitized_path = Path(directory) / "bicep-cd-whatif-summary.json"
                subprocess.run([
                    sys.executable,
                    str(ROOT / ".github/scripts/explain_whatif.py"),
                    "--input", str(raw_path),
                    "--markdown-output", str(Path(directory) / "classifier-summary.md"),
                    "--json-output", str(sanitized_path),
                ], check=True, cwd=ROOT, capture_output=True)
                artifact_paths = (
                    Path(directory) / "bicep-cd-preview.json",
                    sanitized_path,
                )
                for artifact_path in artifact_paths:
                    self.assertTrue(artifact_path.is_file())
                    self.assertNotIn("do-not-publish", artifact_path.read_text(encoding="utf-8"))

    def test_subscription_scope_ignores_read_only_foreign_change_types(self):
        foreign_child = (
            f"/subscriptions/{SUBSCRIPTION}/resourceGroups/rg-foreign/providers/"
            "Microsoft.Example/widgets/reference"
        )
        for change_type in ("Ignore", "NoChange"):
            with self.subTest(change_type=change_type), TemporaryDirectory() as directory:
                self.run_guard(directory, "examples/bicep-ai-shared-services", {
                    "resourceId": foreign_child, "changeType": change_type,
                })
                self.assertTrue((Path(directory) / "bicep-cd-preview.json").is_file())

    def test_unowned_resource_groups_and_deletes_block_promotion(self):
        foreign_child = (
            f"/subscriptions/{SUBSCRIPTION}/resourceGroups/rg-foreign/providers/"
            "Microsoft.Example/widgets/unowned"
        )
        cases = (
            (OWNED_RG + "-other", "Create", "outside the resource group"),
            (foreign_child, "Modify", "outside the resource group"),
            (foreign_child, "Delete", "outside the resource group"),
            (OWNED_RG, "Delete", "deletion"),
        )
        for rid, change, message in cases:
            with self.subTest(change=change), TemporaryDirectory() as directory:
                with self.assertRaisesRegex(SystemExit, message):
                    self.run_guard(directory, "examples/bicep-ai-shared-services", {
                        "resourceId": rid, "changeType": change,
                    })
                self.assertFalse((Path(directory) / "bicep-cd-preview.json").exists())


if __name__ == "__main__":
    unittest.main()
