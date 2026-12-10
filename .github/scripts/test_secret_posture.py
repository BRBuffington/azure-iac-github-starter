"""Focused tests for the live, read-only ARM secret posture auditor."""

from __future__ import annotations

import importlib.util
import io
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from urllib import error

SPEC = importlib.util.spec_from_file_location(
    "secret_posture", Path(__file__).with_name("secret-posture.py")
)
posture = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(posture)

SUB = "00000000-0000-0000-0000-000000000001"
RG = "rg-test"
RID_PREFIX = f"/subscriptions/{SUB}/resourceGroups/{RG}/providers"
SYNTHETIC_TOKEN = "synthetic-" + "token"


def resource(kind: str, name: str, properties: dict) -> dict:
    return {"id": f"{RID_PREFIX}/{kind}/{name}", "type": kind, "properties": properties}


class RecordingClient:
    def __init__(self, pages=(), apim_pages=()):
        self.pages = list(pages)
        self.apim_pages = list(apim_pages)
        self.posts = []
        self.gets = []

    def post(self, url, body):
        self.posts.append((url, body))
        return self.pages.pop(0)

    def get(self, url):
        self.gets.append(url)
        if self.apim_pages:
            return self.apim_pages.pop(0)
        return {"value": []}


class SecretPostureTests(unittest.TestCase):
    def test_supported_surfaces_compliant_and_noncompliant_fixtures(self):
        compliant = [
            resource("Microsoft.App/containerApps", "ca", {"configuration": {"secrets": [{"keyVaultUrl": "https://vault/secret"}]}}),
            resource("Microsoft.App/jobs", "job", {"configuration": {"secrets": []}}),
            resource("Microsoft.ContainerRegistry/registries", "acr", {"adminUserEnabled": False}),
            resource("Microsoft.DBforPostgreSQL/flexibleServers", "pg", {"authConfig": {"passwordAuth": "Disabled", "activeDirectoryAuth": "Enabled"}}),
            resource("Microsoft.Cache/redis", "redis", {"disableAccessKeyAuthentication": True}),
            resource("Microsoft.Cache/redisEnterprise", "redis-enterprise", {"accessKeysAuthentication": "Disabled"}),
            resource("Microsoft.CognitiveServices/accounts", "cog", {"disableLocalAuth": True}),
            resource("Microsoft.Insights/components", "ai", {"disableLocalAuth": True}),
            resource("Microsoft.Storage/storageAccounts", "storage", {"allowSharedKeyAccess": False}),
            resource("Microsoft.ApiManagement/service", "apim", {}),
        ]
        bad = [
            resource("Microsoft.App/containerApps", "ca-bad", {"configuration": {"secrets": [{}]}}),
            resource("Microsoft.App/jobs", "job-bad", {"configuration": {"secrets": [{"name": "inline"}]}}),
            resource("Microsoft.ContainerRegistry/registries", "acr-bad", {"adminUserEnabled": True}),
            resource("Microsoft.DBforPostgreSQL/flexibleServers", "pg-bad", {"authConfig": {"passwordAuth": "Enabled", "activeDirectoryAuth": "Disabled"}}),
            resource("Microsoft.Cache/redis", "redis-bad", {"disableAccessKeyAuthentication": False}),
            resource("Microsoft.Cache/redisEnterprise", "redise-bad", {"accessKeysAuthentication": "Enabled"}),
            resource("Microsoft.CognitiveServices/accounts", "cog-bad", {"disableLocalAuth": False}),
            resource("Microsoft.Insights/components", "ai-bad", {}),
            resource("Microsoft.Storage/storageAccounts", "storage-bad", {"allowSharedKeyAccess": True}),
            resource("Microsoft.ApiManagement/service", "apim-bad", {}),
        ]
        pages = [{"data": compliant + bad, "resultTruncated": "false"}]
        apim_good = {"value": [{"name": "plain", "properties": {"secret": True, "keyVault": {"secretIdentifier": "https://vault/plain"}}}]}
        apim_bad = {"value": [{"name": "inline", "properties": {"secret": True, "keyVault": {}}}]}
        client = RecordingClient(pages, [apim_good, apim_bad])

        report = posture.audit(client, SUB, RG)

        self.assertEqual(report["compliant_count"], 10)
        self.assertEqual(report["noncompliant_count"], 10)
        self.assertEqual(report["unreadable_count"], 0)
        self.assertEqual(
            {item["check"] for item in report["findings"] if item["status"] == "noncompliant"},
            {
                "inline-containerapp-secret", "acr-admin-user-enabled",
                "postgres-password-auth-enabled", "redis-access-keys-enabled",
                "local-auth-enabled", "storage-shared-key-enabled",
                "apim-inline-secret-named-value",
            },
        )
        self.assertEqual(len(client.gets), 2)

    def test_resource_graph_skip_token_pagination_and_rg_filter(self):
        client = RecordingClient([
            {"data": [], "resultTruncated": "true", "skipToken": "page-2"},
            {"data": [], "resultTruncated": "false",},
        ])

        report = posture.audit(client, SUB, RG)

        self.assertEqual(report["unreadable_count"], 0)
        self.assertEqual(len(client.posts), 2)
        self.assertNotIn("skipToken", client.posts[0][1].get("options", {}))
        self.assertEqual(client.posts[1][1]["options"]["skipToken"], "page-2")
        self.assertIn(f"resourceGroup =~ '{RG}'", client.posts[0][1]["query"])

    def test_resource_graph_truncation_without_progress_is_unreadable(self):
        client = RecordingClient([
            {"data": [], "resultTruncated": "true"},
        ])

        report = posture.audit(client, SUB)

        finding = report["findings"][0]
        self.assertEqual(finding["status"], "unreadable")
        self.assertIn(f"subscription:{SUB}", finding["resource_id"])
        self.assertIn("skipToken progress", finding["message"])

    def test_apim_next_link_pagination(self):
        apim = resource("Microsoft.ApiManagement/service", "apim", {})
        next_link = f"https://management.azure.com{apim['id']}/namedValues?api-version=2022-08-01&skip=1"
        client = RecordingClient(
            [{"data": [apim], "resultTruncated": "false"}],
            [
                {"value": [{"name": "good", "properties": {"secret": False}}], "nextLink": next_link},
                {"value": [{"name": "bad", "properties": {"secret": True}}]},
            ],
        )

        report = posture.audit(client, SUB, RG)

        self.assertEqual(report["noncompliant_count"], 1)
        self.assertEqual(client.gets[1], next_link)

    def test_http_failures_and_strict_mode_are_fail_closed(self):
        for status in (401, 403, 429, 500):
            with self.subTest(status=status):
                class FailingClient:
                    def post(self, _url, _body):
                        raise posture.AuditFailure(f"ARM request failed with HTTP {status}", status)

                with patch.object(posture, "_get_access_token", return_value=SYNTHETIC_TOKEN), patch.object(
                    posture, "ArmClient", return_value=FailingClient()
                ), patch("sys.stdout", new=io.StringIO()), patch("sys.stderr", new=io.StringIO()):
                    result = posture.main(["--subscription", SUB, "--strict"])
                self.assertEqual(result, 3)

                report = posture.audit(FailingClient(), SUB)
                self.assertEqual(report["unreadable_count"], 1)
                self.assertEqual(report["findings"][0]["http_status"], status)

    def test_arm_client_maps_http_status_without_exposing_response_body(self):
        for status in (401, 403, 429, 500):
            with self.subTest(status=status):
                def opener(req, timeout):
                    del timeout
                    raise error.HTTPError(req.full_url, status, "not safe to print", {}, io.BytesIO(b"secret-body"))

                client = posture.ArmClient(SYNTHETIC_TOKEN, opener=opener)
                with self.assertRaises(posture.AuditFailure) as caught:
                    client.get("https://management.azure.com/subscriptions/test")
                self.assertEqual(caught.exception.status, status)
                self.assertNotIn("secret-body", str(caught.exception))
                self.assertNotIn(SYNTHETIC_TOKEN, str(caught.exception))

    def test_network_timeout_is_explicitly_unreadable(self):
        class TimeoutClient:
            def post(self, _url, _body):
                raise posture.AuditFailure("ARM request failed due to network timeout or connectivity error")

        report = posture.audit(TimeoutClient(), SUB)
        self.assertEqual(report["unreadable_count"], 1)
        self.assertIsNone(report["findings"][0]["http_status"])
        self.assertIn("network timeout", report["findings"][0]["message"])

    def test_only_graph_post_and_named_value_get_urls_are_used(self):
        apim = resource("Microsoft.ApiManagement/service", "apim", {})
        client = RecordingClient(
            [{"data": [apim], "resultTruncated": "false"}],
            [{"value": [{"name": "safe", "properties": {"secret": False}}]}],
        )
        posture.audit(client, SUB, RG)

        urls = [item[0] for item in client.posts] + client.gets
        self.assertTrue(all("/listkeys" not in url.casefold() for url in urls))
        self.assertTrue(all("/listsecrets" not in url.casefold() for url in urls))
        self.assertTrue(all("/list" not in url.casefold() for url in urls))
        self.assertTrue(all(not item[0].endswith("/listKeys") for item in client.posts))
        self.assertTrue(client.posts[0][0].endswith(posture.GRAPH_PATH))
        self.assertIn("/namedValues?", client.gets[0])

    def test_report_outputs_disclaimer_and_strict_policy(self):
        bad = resource("Microsoft.Storage/storageAccounts", "storage", {"allowSharedKeyAccess": True})
        client = RecordingClient([{"data": [bad], "resultTruncated": "false"}])
        with TemporaryDirectory() as directory:
            directory = Path(directory)
            json_path, markdown_path = directory / "report.json", directory / "report.md"
            markdown_path.write_text("existing\n", encoding="utf-8")
            with patch.object(posture, "_get_access_token", return_value=SYNTHETIC_TOKEN), patch.object(
                posture, "ArmClient", return_value=client
            ), patch("sys.stdout", new=io.StringIO()):
                exit_code = posture.main([
                    "--subscription", SUB, "--strict", "--format", "both",
                    "--json-output", str(json_path), "--markdown-output", str(markdown_path),
                ])

            output = json.loads(json_path.read_text(encoding="utf-8"))
            markdown = markdown_path.read_text(encoding="utf-8")
            self.assertEqual(exit_code, 3)
            self.assertEqual(output["scope_disclaimer"], posture.DISCLAIMER)
            self.assertIn(posture.DISCLAIMER, markdown)
            self.assertTrue(markdown.startswith("existing\n### Read-only"))
            self.assertEqual(output["noncompliant_count"], 1)
            serialized = json.dumps(output)
            self.assertIn("/subscriptions/[REDACTED]", serialized)
            self.assertNotIn(f"/subscriptions/{SUB}", serialized)
            self.assertIn("/subscriptions/[REDACTED]", markdown)
            self.assertNotIn(f"/subscriptions/{SUB}", markdown)
            self.assertNotIn(SUB, serialized)
            self.assertNotIn(SYNTHETIC_TOKEN, serialized)
            self.assertEqual(client.posts[0][1]["subscriptions"], [SUB])

    def test_non_strict_findings_succeed_and_missing_auth_exits_two(self):
        client = RecordingClient([
            {"data": [resource("Microsoft.Storage/storageAccounts", "storage", {"allowSharedKeyAccess": True})], "resultTruncated": "false"}
        ])
        with patch.object(posture, "_get_access_token", return_value=SYNTHETIC_TOKEN), patch.object(
            posture, "ArmClient", return_value=client
        ), patch("sys.stdout", new=io.StringIO()):
            self.assertEqual(posture.main(["--subscription", SUB]), 0)
        with patch.object(posture, "_get_access_token", side_effect=posture.AuditFailure("login unavailable")), patch(
            "sys.stderr", new=io.StringIO()
        ) as stderr:
            self.assertEqual(posture.main(["--subscription", SUB]), 2)
            self.assertNotIn("accessToken", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
