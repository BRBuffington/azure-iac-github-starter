"""Focused unit tests for the advisory ARM what-if classifier."""

from __future__ import annotations

import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import explain_whatif as classifier  # noqa: E402

RID = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-owned/providers/Microsoft.Example/widgets/demo"
STAMP_A = "2026-01-02T03:04:05Z"
STAMP_B = "2026-01-03T03:04:05Z"


def payload(*changes):
    return {"status": "Succeeded", "changes": list(changes)}


def leaf(property_type, name, before=None, after=None, **extra):
    return {
        "propertyChangeType": property_type,
        "propertyName": name,
        "before": before,
        "after": after,
        **extra,
    }


class ExplainWhatIfTests(unittest.TestCase):
    def test_nested_modify_rolls_up_only_leaf_rows_and_never_hides_material_children(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                {
                    "propertyChangeType": "Modify",
                    "propertyName": "tags",
                    "delta": [leaf("Modify", "DateModified", STAMP_A, STAMP_B)],
                },
                {
                    "propertyChangeType": "Modify",
                    "propertyName": "properties",
                    "delta": [
                        leaf("Modify", "isolationScope", "None", None),
                        leaf("Modify", "zoneRedundant", None, False),
                        leaf("Modify", "setting", "old", "new"),
                    ],
                },
            ],
        }

        rows = classifier.flatten_whatif(payload(change))

        self.assertEqual([(row["property_path"], row["classification"]) for row in rows], [
            ("properties.isolationScope", "cosmetic"),
            ("properties.setting", "material"),
            ("properties.zoneRedundant", "cosmetic"),
            ("tags.DateModified", "cosmetic"),
        ])
        self.assertTrue(all(row["property_path"] != "properties" for row in rows))

    def test_empty_delta_modify_at_resource_and_property_levels_stays_material(self):
        resource_modify = {"resourceId": RID, "changeType": "Modify", "delta": []}
        nested_modify = {
            "resourceId": RID + "2",
            "changeType": "Modify",
            "delta": [leaf("Modify", "properties", delta=[])],
        }

        rows = classifier.flatten_whatif(payload(resource_modify, nested_modify))

        self.assertEqual([row["classification"] for row in rows], ["material", "material"])
        self.assertTrue(all("empty-delta" in row["reason"] for row in rows))

    def test_null_children_is_a_scalar_leaf_but_explicit_empty_delta_stays_material(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "tags.DateModified", STAMP_A, STAMP_B, children=None),
                leaf("Modify", "properties", delta=[]),
            ],
        }

        summary = classifier.summarize_whatif(payload(change))

        self.assertEqual(summary["material_count"], 1)
        self.assertEqual(summary["cosmetic_count"], 1)
        rows = {row["property_path"]: row for row in summary["changes"]}
        self.assertEqual(rows["tags.DateModified"]["classification"], "cosmetic")
        self.assertEqual(rows["properties"]["classification"], "material")
        self.assertIn("empty-delta", rows["properties"]["reason"])

    def test_non_modify_and_unknown_resource_changes_are_fail_closed_as_material(self):
        for change_type in ("Create", "Delete", "Deploy", "Unsupported", "NoEffect", "FutureType"):
            with self.subTest(change_type=change_type):
                rows = classifier.flatten_whatif(payload({"resourceId": RID, "changeType": change_type}))
                self.assertEqual(len(rows), 1)
                self.assertEqual(rows[0]["classification"], "material")

    def test_nochange_and_ignore_are_benign_without_inflating_material_count(self):
        summary = classifier.summarize_whatif(payload(
            {"resourceId": RID, "changeType": "NoChange"},
            {"resourceId": RID + "2", "changeType": "Ignore"},
            {
                "resourceId": RID + "3",
                "changeType": "Modify",
                "delta": [leaf("Modify", "tags.DateModified", STAMP_A, STAMP_B)],
            },
        ))

        self.assertEqual(summary["material_count"], 0)
        self.assertEqual(
            {row["classification"] for row in summary["changes"]},
            {"benign", "cosmetic"},
        )
        benign_rows = [row for row in summary["changes"] if row["classification"] == "benign"]
        self.assertEqual(
            {row["reason"] for row in benign_rows},
            {"Unchanged resource (NoChange)", "Ignored resource (Ignore)"},
        )

    def test_non_modify_and_unknown_property_changes_are_always_material(self):
        for property_type in ("Create", "Delete", "Deploy", "Unsupported", "NoEffect", "FutureType", None):
            with self.subTest(property_type=property_type):
                change = {
                    "resourceId": RID,
                    "changeType": "Modify",
                    "delta": [leaf(property_type, "properties.example", "before", "after")],
                }
                self.assertEqual(classifier.flatten_whatif(payload(change))[0]["classification"], "material")

    def test_only_documented_value_checked_normalizations_are_cosmetic(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "tags.DateModified", STAMP_A, STAMP_B),
                leaf("Modify", "properties.isolationScope", "None", None),
                leaf("Modify", "properties.zoneRedundant", False, None),
                leaf("Modify", "sku.capacity", None, 0),
                leaf("Modify", "sku.capacity", None, False),
                leaf("Modify", "tags.DateModified", "not-a-date", STAMP_B),
                leaf("Modify", "properties.isolationScope", "None", "none"),
            ],
        }
        classifications = [row["classification"] for row in classifier.flatten_whatif(payload(change))]
        self.assertEqual(
            classifications,
            ["cosmetic", "material", "cosmetic", "cosmetic", "material", "cosmetic", "material"],
        )

    def test_markdown_redacts_secret_paths_and_secret_object_keys(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "properties.password", "visible-secret-before", "visible-secret-after"),
                leaf("Modify", "properties.settings", {"safe": "old"}, {"clientSecret": "visible-nested-secret"}),
            ],
        }
        summary = classifier.summarize_whatif(payload(change))
        markdown = classifier.render_markdown_summary(summary)

        for secret in ("visible-secret-before", "visible-secret-after", "visible-nested-secret"):
            self.assertNotIn(secret, markdown)
        self.assertIn("[REDACTED]", markdown)
        self.assertIn("Material Changes", markdown)
        self.assertIn("Known ARM Cosmetic Noise (0)", markdown)
        self.assertIn("Advisory reviewer aid based on sanitized `what-if` data", markdown)
        self.assertIn("never auto-bypasses", markdown)

    def test_camel_case_credentials_and_secret_store_values_are_redacted_in_outputs(self):
        secret_store_rid = (
            "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-owned/"
            "providers/Microsoft.KeyVault/vaults/example/secrets/demo"
        )
        secret_paths = (
            "properties.appLogsConfiguration.logAnalyticsConfiguration.sharedKey",
            "properties.primaryKey",
            "properties.clientSecret",
        )
        changes = [
            {
                "resourceId": RID,
                "changeType": "Modify",
                "delta": [
                    *[
                        leaf("Modify", path, f"old-{index}", f"new-{index}")
                        for index, path in enumerate(secret_paths)
                    ],
                    leaf("Modify", "properties.keyVaultUri", "https://before.example", "https://after.example"),
                    leaf("Modify", "properties.sku.name", "Basic", "Standard"),
                ],
            },
            {
                "resourceId": secret_store_rid,
                "changeType": "Modify",
                "delta": [leaf("Modify", "properties.value", "old-secret-value", "new-secret-value")],
            },
        ]

        summary = classifier.summarize_whatif(payload(*changes))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)

        redacted_rows = [
            row
            for row in summary["changes"]
            if row["property_path"] in {*secret_paths, "properties.value"}
        ]
        self.assertEqual(len(redacted_rows), 4)
        self.assertTrue(
            all(row["before"] == "[REDACTED]" and row["after"] == "[REDACTED]" for row in redacted_rows)
        )
        for secret in (
            *(f"old-{index}" for index in range(3)),
            *(f"new-{index}" for index in range(3)),
            "old-secret-value",
            "new-secret-value",
        ):
            self.assertNotIn(secret, markdown)
            self.assertNotIn(secret, safe_json)
        for hidden in ("https://before.example", "https://after.example"):
            self.assertNotIn(hidden, markdown)
            self.assertNotIn(hidden, safe_json)
        for visible in ("Basic", "Standard"):
            self.assertIn(visible, markdown)
            self.assertIn(visible, safe_json)

    def test_lowercase_compound_secret_paths_match_without_redacting_key_prefixes(self):
        secret_paths = (
            "properties.sharedkey",
            "properties.primarykey",
            "properties.clientsecret",
            "properties.accesstoken",
            "properties.adminpassword",
            "properties.connectionstring",
            "properties.connstring",
        )
        for path in secret_paths:
            with self.subTest(path=path):
                rows = classifier.flatten_whatif(payload({
                    "resourceId": RID,
                    "changeType": "Modify",
                    "delta": [leaf("Modify", path, "old", "new")],
                }))
                self.assertEqual((rows[0]["before"], rows[0]["after"]), ("[REDACTED]", "[REDACTED]"))

        summary = classifier.summarize_whatif(payload({
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "properties.keyVaultUri", "old-uri", "new-uri"),
                leaf("Modify", "properties.publicNetworkAccess", "Enabled", "Disabled"),
            ],
        }))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)
        self.assertNotIn("old-uri", markdown)
        self.assertNotIn("new-uri", safe_json)
        self.assertIn("Enabled", markdown)
        self.assertIn("Disabled", safe_json)

    def test_secret_named_value_siblings_are_redacted_in_markdown_and_json_output(self):
        nested = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [{
                "propertyChangeType": "Modify",
                "propertyName": "settings",
                "children": [
                    leaf("Modify", "name", "CLIENT_SECRET", "CLIENT_SECRET"),
                    leaf("Modify", "value", "old-leaf-secret", "new-leaf-secret"),
                ],
            }],
        }
        direct = {
            "resourceId": RID + "2",
            "changeType": "Create",
            "after": {
                "items": [
                    {"key": "api-key", "value": "direct-value-secret"},
                    {"name": "safe", "secret": True, "secretValue": "flagged-secret"},
                ]
            },
        }
        summary = classifier.summarize_whatif(payload(nested, direct))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)

        for secret in ("old-leaf-secret", "new-leaf-secret", "direct-value-secret", "flagged-secret"):
            self.assertNotIn(secret, markdown)
            self.assertNotIn(secret, safe_json)
        value_rows = [row for row in summary["changes"] if row["property_path"].endswith(".value")]
        self.assertTrue(value_rows)
        self.assertTrue(all(row["before"] == "[REDACTED]" and row["after"] == "[REDACTED]" for row in value_rows))

    def test_value_only_setting_deltas_are_redacted_in_markdown_and_json(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf(
                    "Modify",
                    "properties.template.containers[0].env[0].value",
                    "old-env-secret",
                    "new-env-secret",
                ),
                leaf(
                    "Modify",
                    "properties.siteConfig.appSettings[1].value",
                    "old-app-setting-secret",
                    "new-app-setting-secret",
                ),
            ],
        }

        summary = classifier.summarize_whatif(payload(change))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)

        self.assertTrue(summary["changes"])
        self.assertTrue(all(
            row["before"] == "[REDACTED]" and row["after"] == "[REDACTED]"
            for row in summary["changes"]
        ))
        for secret in (
            "old-env-secret",
            "new-env-secret",
            "old-app-setting-secret",
            "new-app-setting-secret",
        ):
            self.assertNotIn(secret, markdown)
            self.assertNotIn(secret, safe_json)
        self.assertIn("[REDACTED]", markdown)
        self.assertIn("[REDACTED]", safe_json)

    def test_secret_containers_sas_uri_and_unlisted_strings_are_redacted_in_outputs(self):
        sas_uri = (
            "https://acct.blob.core.windows.net/c/b" + "?" + "sv="
            + "2024-01-01" + "&" + "si" + "g=secret"
        )
        protected = {"commandToExecute": "Write-Output hidden-command"}
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "properties.protectedSettings", protected, protected),
                leaf(
                    "Modify",
                    "properties.protectedSettings.commandToExecute",
                    "old-command",
                    "new-command",
                ),
                leaf("Modify", "properties.sasUri", sas_uri, sas_uri),
                leaf("Modify", "properties.customData", "hidden-custom-data", "new-custom-data"),
                leaf(
                    "Modify",
                    "properties.userData",
                    {"script": "hidden-user-data-object"},
                    ["hidden-user-data-list"],
                ),
            ],
        }

        summary = classifier.summarize_whatif(payload(change))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)

        for hidden in (
            sas_uri,
            "Write-Output hidden-command",
            "old-command",
            "new-command",
            "hidden-custom-data",
            "new-custom-data",
            "hidden-user-data-object",
            "hidden-user-data-list",
        ):
            self.assertNotIn(hidden, markdown)
            self.assertNotIn(hidden, safe_json)
        for row in json.loads(safe_json)["changes"]:
            self.assertEqual((row["before"], row["after"]), ("[REDACTED]", "[REDACTED]"))

    def test_safe_metadata_strings_are_visible_but_credential_bearing_tag_values_are_not(self):
        sas_value = "https://example.invalid/blob" + "?" + "sv=" + "1" + "&" + "si" + "g=tag-secret"
        credential_values = (
            sas_value,
            "Bea" + "rer " + "visible-tag-token",
            "ey" + "J0eXAiOiJKV1Qi",
            "SharedAccess" + "Key=placeholder",
            "-----" + "BEGIN TEST-----",
            "Secret=visible-tag-secret",
        )
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "tags.DateModified", STAMP_A, STAMP_B),
                leaf("Modify", "sku.name", "Basic", "Standard"),
                leaf("Modify", "properties.publicNetworkAccess", "Enabled", "Disabled"),
                *[
                    leaf("Modify", f"tags.Release{index}", "safe", value)
                    for index, value in enumerate(credential_values)
                ],
            ],
        }

        summary = classifier.summarize_whatif(payload(change))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)

        for visible in (STAMP_A, STAMP_B, "Basic", "Standard", "Enabled", "Disabled"):
            self.assertIn(visible, markdown)
            self.assertIn(visible, safe_json)
        for hidden in credential_values:
            self.assertNotIn(hidden, markdown)
            self.assertNotIn(hidden, safe_json)
        credential_rows = [
            row
            for row in json.loads(safe_json)["changes"]
            if row["property_path"].startswith("tags.Release")
        ]
        self.assertTrue(all(row["after"] == "[REDACTED]" for row in credential_rows))

    def test_only_exactly_allowlisted_tag_values_are_visible_in_outputs(self):
        opaque = "x9f2k8q7m4v6n2p"
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [
                leaf("Modify", "tags.CustomNote", "old-note", opaque),
                leaf("Modify", "tags.DateModified", "old-note", opaque),
                leaf("Modify", "tags.DateModified", "2026-12-09", "2026-12-10"),
            ],
        }

        summary = classifier.summarize_whatif(payload(change))
        markdown = classifier.render_markdown_summary(summary)
        safe_json = json.dumps(classifier._safe_output_summary(summary), sort_keys=True)

        self.assertNotIn(opaque, markdown)
        self.assertNotIn(opaque, safe_json)
        self.assertIn("[REDACTED]", markdown)
        self.assertIn("[REDACTED]", safe_json)
        self.assertIn("2026-12-09", markdown)
        self.assertIn("2026-12-10", safe_json)
        valid_date = next(row for row in summary["changes"] if row["after"] == "2026-12-10")
        self.assertEqual(valid_date["classification"], "cosmetic")

    def test_subscription_guid_is_masked_in_emitted_summary_outputs(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [leaf("Modify", "tags.DateModified", STAMP_A, STAMP_B)],
        }
        summary = classifier.summarize_whatif(payload(change))
        safe = classifier._safe_output_summary(summary)
        masked_id = "/subscriptions/[REDACTED]/resourceGroups/rg-owned/providers/Microsoft.Example/widgets/demo"

        self.assertEqual(safe["changes"][0]["resource_id"], masked_id)
        self.assertNotIn("00000000-0000-0000-0000-000000000001", json.dumps(safe))
        summary["changes"][0]["reason"] = f"Reference {RID}"
        markdown = classifier.render_markdown_summary(summary)
        self.assertIn(masked_id, markdown)
        self.assertNotIn("00000000-0000-0000-0000-000000000001", markdown)

    def test_status_defaults_only_when_omitted_and_children_alias_is_walked(self):
        change = {
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [{
                "propertyChangeType": "Modify",
                "propertyName": "properties",
                "children": [leaf("Modify", "setting", "old", "new")],
            }],
        }

        rows = classifier.flatten_whatif({"changes": [change]})

        self.assertEqual([row["property_path"] for row in rows], ["properties.setting"])
        with self.assertRaisesRegex(classifier.WhatIfError, "status 'Succeeded'"):
            classifier.flatten_whatif({"status": None, "changes": [change]})
        with self.assertRaisesRegex(classifier.WhatIfError, "ARM what-if error"):
            classifier.flatten_whatif({"error": {"code": "Denied"}, "changes": []})

    def test_cli_fails_closed_with_structured_error(self):
        cases = (
            ("{", "invalid_json"),
            ("[]", "invalid_payload_shape"),
            (json.dumps({"status": "Failed", "changes": []}), "whatif_not_succeeded"),
            (
                json.dumps({"status": "Succeeded", "error": {"code": "Denied"}, "changes": []}),
                "whatif_operation_error",
            ),
            (json.dumps({"status": "Succeeded", "changes": {}}), "invalid_payload_shape"),
        )
        for raw, code in cases:
            with self.subTest(code=code):
                stdin, stderr = io.StringIO(raw), io.StringIO()
                with patch.object(sys, "stdin", stdin), redirect_stderr(stderr), redirect_stdout(io.StringIO()):
                    result = classifier.main([])
                structured = json.loads(stderr.getvalue())
                self.assertNotEqual(result, 0)
                self.assertIs(structured["ok"], False)
                self.assertEqual(structured["error"], code)
                self.assertTrue(structured["detail"])

    def test_cli_supports_file_input_and_optional_appended_and_json_outputs(self):
        source = payload({
            "resourceId": RID,
            "changeType": "Modify",
            "delta": [leaf("Modify", "tags.DateModified", STAMP_A, STAMP_B)],
        })
        with TemporaryDirectory() as directory:
            directory = Path(directory)
            input_path = directory / "what-if.json"
            markdown_path = directory / "summary.md"
            json_path = directory / "summary.json"
            input_path.write_text(json.dumps(source), encoding="utf-8")
            markdown_path.write_text("existing\n", encoding="utf-8")

            result = classifier.main([
                "--input", str(input_path),
                "--markdown-output", str(markdown_path),
                "--json-output", str(json_path),
            ])

            self.assertEqual(result, 0)
            markdown = markdown_path.read_text(encoding="utf-8")
            output = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertTrue(markdown.startswith("existing\n"))
            self.assertIn("Material changes: 0 | Known ARM cosmetic noise: 1 | Total resources: 1", markdown)
            self.assertIs(output["ok"], True)
            self.assertEqual(output["changes"][0]["classification"], "cosmetic")


if __name__ == "__main__":
    unittest.main()