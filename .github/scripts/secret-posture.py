#!/usr/bin/env python3
"""Audit live ARM control-plane secret posture without reading secret values."""

from __future__ import annotations

import argparse
import json
import re
import socket
import subprocess
import sys
from pathlib import Path
from typing import Any
from urllib import error, parse, request

ARM_ORIGIN = "https://management.azure.com"
GRAPH_PATH = "/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01"
MAX_PAGES = 100
GUID_PATTERN = re.compile(
    r"(?i)\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b"
)
SUPPORTED_TYPES = (
    "microsoft.app/containerapps",
    "microsoft.app/jobs",
    "microsoft.containerregistry/registries",
    "microsoft.dbforpostgresql/flexibleservers",
    "microsoft.cache/redis",
    "microsoft.cache/redisenterprise",
    "microsoft.cache/redisenterprise/databases",
    "microsoft.cognitiveservices/accounts",
    "microsoft.insights/components",
    "microsoft.storage/storageaccounts",
    "microsoft.apimanagement/service",
)
DISCLAIMER = (
    "Audits live ARM control-plane local-auth and inline-secret configuration across "
    f"the {len(SUPPORTED_TYPES)} supported resource types; does not inspect secret values, "
    "application code, container images, or external SaaS credentials."
)


class AuditFailure(Exception):
    """A bounded audit operation failed and must be represented safely."""

    def __init__(self, message: str, status: int | None = None):
        super().__init__(message)
        self.message = message
        self.status = status


class ArmClient:
    """Small ARM JSON client which only performs control-plane reads and ARG queries."""

    def __init__(self, token: str, opener: Any | None = None, timeout: int = 30):
        self.token = token
        self.opener = opener or request.urlopen
        self.timeout = timeout

    @staticmethod
    def _decode(raw: bytes) -> dict[str, Any]:
        try:
            payload = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise AuditFailure("response was not valid JSON") from exc
        if not isinstance(payload, dict):
            raise AuditFailure("response JSON was not an object")
        return payload

    def call(self, method: str, url: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
        parsed = parse.urlsplit(url)
        if parsed.scheme != "https" or parsed.netloc.casefold() != "management.azure.com":
            raise AuditFailure("refused non-ARM pagination URL")
        data = None if body is None else json.dumps(body).encode("utf-8")
        req = request.Request(
            url,
            data=data,
            method=method,
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
        )
        try:
            with self.opener(req, timeout=self.timeout) as response:
                return self._decode(response.read())
        except error.HTTPError as exc:
            raise AuditFailure(f"ARM request failed with HTTP {exc.code}", exc.code) from exc
        except (error.URLError, TimeoutError, socket.timeout) as exc:
            raise AuditFailure("ARM request failed due to network timeout or connectivity error") from exc

    def post(self, url: str, body: dict[str, Any]) -> dict[str, Any]:
        return self.call("POST", url, body)

    def get(self, url: str) -> dict[str, Any]:
        return self.call("GET", url)


def _get_access_token(subscription: str) -> str:
    result = subprocess.run(
        [
            "az", "account", "get-access-token", "--resource", f"{ARM_ORIGIN}/",
            "--subscription", subscription, "--query", "accessToken", "--output", "tsv",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=30,
        check=False,
    )
    token = result.stdout.strip() if result.returncode == 0 else ""
    if not token:
        raise AuditFailure("Azure authentication is unavailable; run az login for the requested subscription.")
    return token


def _unreadable(scope: str, exc: AuditFailure, check: str = "readability") -> dict[str, Any]:
    return {
        "status": "unreadable",
        "resource_id": scope,
        "resource_type": "scope",
        "check": check,
        "http_status": exc.status,
        "message": exc.message,
    }


def _finding(resource_id: str, resource_type: str, check: str, status: str, message: str) -> dict[str, Any]:
    return {
        "status": status,
        "resource_id": resource_id,
        "resource_type": resource_type,
        "check": check,
        "http_status": None,
        "message": message,
    }


def _graph_query(resource_group: str | None) -> str:
    clauses = [f"type =~ '{item}'" for item in SUPPORTED_TYPES]
    rg = ""
    if resource_group:
        rg_literal = resource_group.replace("\\", "\\\\").replace("'", "\\'")
        rg = f"| where resourceGroup =~ '{rg_literal}'"
    return (
        "Resources\n"
        "| where " + " or ".join(clauses) + "\n"
        f"{rg}\n"
        "| project id, type, properties, resourceGroup\n"
        "| order by id asc"
    )


def _query_resources(client: ArmClient, subscription: str, resource_group: str | None) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    scope = f"subscription:{subscription}" + (f"/resourceGroup:{resource_group}" if resource_group else "")
    findings: list[dict[str, Any]] = []
    resources: list[dict[str, Any]] = []
    skip_token: str | None = None
    seen: set[str] = set()
    pages = 0
    while True:
        pages += 1
        if pages > MAX_PAGES:
            findings.append(_unreadable(scope, AuditFailure("Resource Graph pagination exceeded the bounded page limit")))
            return resources, findings
        body: dict[str, Any] = {
            "subscriptions": [subscription],
            "query": _graph_query(resource_group),
            "options": {"$top": 1000, "resultFormat": "objectArray"},
        }
        if skip_token:
            body["options"]["$skipToken"] = skip_token
        try:
            page = client.post(ARM_ORIGIN + GRAPH_PATH, body)
        except AuditFailure as exc:
            findings.append(_unreadable(scope, exc))
            return resources, findings
        page_data = page.get("data")
        if not isinstance(page_data, list) or any(not isinstance(item, dict) for item in page_data):
            findings.append(_unreadable(scope, AuditFailure("Resource Graph returned an invalid data shape")))
            return resources, findings
        resources.extend(page_data)
        next_token = page.get("$skipToken")
        truncated = str(page.get("resultTruncated", "false")).casefold() == "true"
        if not next_token and not truncated:
            break
        if not isinstance(next_token, str) or not next_token or next_token in seen:
            findings.append(_unreadable(scope, AuditFailure("Resource Graph truncation made no skipToken progress")))
            return resources, findings
        seen.add(next_token)
        skip_token = next_token
    return resources, findings


def _properties(resource: dict[str, Any]) -> dict[str, Any] | None:
    value = resource.get("properties")
    return value if isinstance(value, dict) else None


def _arm_get_collection(
    client: ArmClient, url: str, collection_name: str
) -> tuple[list[dict[str, Any]], AuditFailure | None]:
    """Read every page of a bounded ARM collection without returning partial data as valid."""
    values: list[dict[str, Any]] = []
    seen: set[str] = set()
    pages = 0
    while True:
        pages += 1
        if pages > MAX_PAGES:
            return values, AuditFailure(f"{collection_name} pagination exceeded the bounded page limit")
        try:
            page = client.get(url)
        except AuditFailure as exc:
            return values, exc
        page_values = page.get("value")
        if not isinstance(page_values, list) or any(not isinstance(item, dict) for item in page_values):
            return values, AuditFailure(f"{collection_name} response was not a list")
        values.extend(page_values)
        next_link = page.get("nextLink")
        if not next_link:
            break
        if not isinstance(next_link, str) or next_link in seen:
            return values, AuditFailure(f"{collection_name} nextLink made no progress")
        seen.add(next_link)
        url = next_link
    return values, None


def _apim_named_values(client: ArmClient, resource: dict[str, Any]) -> tuple[list[dict[str, Any]], AuditFailure | None]:
    resource_id = resource["id"]
    return _arm_get_collection(
        client,
        ARM_ORIGIN + resource_id + "/namedValues?api-version=2022-08-01",
        "APIM namedValues",
    )


def _redis_database_finding(database: dict[str, Any]) -> dict[str, Any]:
    database_id = database.get("id")
    database_type = database.get("type")
    if (
        not isinstance(database_id, str)
        or not database_id.startswith("/")
        or not isinstance(database_type, str)
        or database_type.casefold() != "microsoft.cache/redisenterprise/databases"
    ):
        return _unreadable(
            "Redis Enterprise database result",
            AuditFailure("Redis Enterprise database response had an invalid id or type"),
            "redis-access-keys-readability",
        )
    properties = _properties(database)
    if properties is None:
        return _unreadable(
            database_id,
            AuditFailure("Redis Enterprise database properties were unreadable"),
            "redis-access-keys-readability",
        )
    disabled = properties.get("accessKeysAuthentication") == "Disabled"
    return _finding(
        database_id,
        database_type,
        "redis-access-keys-enabled",
        "compliant" if disabled else "noncompliant",
        "configuration is compliant" if disabled else "Redis local access key authentication is enabled",
    )


def _inspect_resource(
    client: ArmClient,
    resource: dict[str, Any],
    known_redis_database_ids: set[str] | None = None,
) -> list[dict[str, Any]]:
    resource_id = resource.get("id")
    raw_type = resource.get("type")
    resource_type = raw_type.casefold() if isinstance(raw_type, str) else ""
    if not isinstance(resource_id, str) or not resource_id.startswith("/") or resource_type not in SUPPORTED_TYPES:
        return [_unreadable("Resource Graph result", AuditFailure("Resource Graph result had an invalid id or type"))]

    if resource_type == "microsoft.cache/redisenterprise":
        databases, failure = _arm_get_collection(
            client,
            ARM_ORIGIN + resource_id + "/databases?api-version=2024-10-01",
            "Redis Enterprise databases",
        )
        if failure:
            return [_unreadable(resource_id, failure, "redis-enterprise-databases-readability")]
        if not databases:
            return [_finding(
                resource_id,
                raw_type,
                "redis-access-keys-enabled",
                "compliant",
                "0 databases (no access-key database surface)",
            )]
        seen_database_ids = set(known_redis_database_ids or ())
        unseen_databases: list[dict[str, Any]] = []
        for database in databases:
            database_id = database.get("id")
            if isinstance(database_id, str):
                database_key = database_id.casefold()
                if database_key in seen_database_ids:
                    continue
                seen_database_ids.add(database_key)
            unseen_databases.append(database)
        return [_redis_database_finding(database) for database in unseen_databases]

    if resource_type == "microsoft.cache/redisenterprise/databases":
        return [_redis_database_finding(resource)]

    properties = _properties(resource)
    if properties is None:
        return [_unreadable(resource_id, AuditFailure("resource properties were unreadable"))]

    checks: list[tuple[str, bool, str]] = []
    if resource_type in {"microsoft.app/containerapps", "microsoft.app/jobs"}:
        configuration = properties.get("configuration")
        if configuration is None:
            configuration = {}
        elif not isinstance(configuration, dict):
            return [_unreadable(resource_id, AuditFailure("container workload configuration metadata was unreadable"))]
        secrets = configuration.get("secrets")
        if secrets is None:
            secrets = []
        elif not isinstance(secrets, list) or any(not isinstance(item, dict) for item in secrets):
            return [_unreadable(resource_id, AuditFailure("container workload secrets metadata was unreadable"))]
        checks.append((
            "inline-containerapp-secret",
            any(not item.get("keyVaultUrl") for item in secrets),
            "container workload secret lacks keyVaultUrl",
        ))
    elif resource_type == "microsoft.containerregistry/registries":
        checks.append((
            "acr-admin-user-enabled",
            properties.get("adminUserEnabled") is True,
            "ACR admin user is enabled",
        ))
    elif resource_type == "microsoft.dbforpostgresql/flexibleservers":
        auth = properties.get("authConfig")
        bad = not isinstance(auth, dict) or auth.get("passwordAuth") != "Disabled" or auth.get("activeDirectoryAuth") != "Enabled"
        checks.append(("postgres-password-auth-enabled", bad, "password authentication is not disabled or Entra authentication is not enabled"))
    elif resource_type == "microsoft.cache/redis":
        checks.append((
            "redis-access-keys-enabled",
            properties.get("disableAccessKeyAuthentication") is not True,
            "Redis local access key authentication is enabled",
        ))
    elif resource_type == "microsoft.cognitiveservices/accounts":
        checks.append(("local-auth-enabled", properties.get("disableLocalAuth") is not True, "local authentication is enabled"))
    elif resource_type == "microsoft.insights/components":
        disable_local_auth = (
            properties.get("DisableLocalAuth")
            if "DisableLocalAuth" in properties
            else properties.get("disableLocalAuth")
        )
        compliant = disable_local_auth is True
        return [_finding(
            resource_id,
            raw_type,
            "local-auth-enabled",
            "compliant" if compliant else "noncompliant",
            "DisableLocalAuth=True" if compliant else "DisableLocalAuth is not True",
        )]
    elif resource_type == "microsoft.storage/storageaccounts":
        checks.append(("storage-shared-key-enabled", properties.get("allowSharedKeyAccess") is not False, "storage shared key access is enabled"))
    elif resource_type == "microsoft.apimanagement/service":
        values, failure = _apim_named_values(client, resource)
        if failure:
            return [_unreadable(resource_id, failure, "apim-named-values-readability")]
        inline = []
        for item in values:
            value_properties = item.get("properties")
            if not isinstance(value_properties, dict):
                return [_unreadable(resource_id, AuditFailure("APIM namedValue properties were unreadable"), "apim-named-values-readability")]
            if value_properties.get("secret") is True:
                key_vault = value_properties.get("keyVault")
                if not isinstance(key_vault, dict) or not key_vault.get("secretIdentifier"):
                    inline.append(item.get("name", "<unnamed>"))
        if inline:
            return [
                _finding(resource_id, raw_type, "apim-inline-secret-named-value", "noncompliant", f"APIM named value {name!r} is an inline secret")
                for name in inline
            ]
        checks.append(("apim-inline-secret-named-value", False, ""))

    check, failed, message = checks[0]
    status = "noncompliant" if failed else "compliant"
    return [_finding(resource_id, raw_type, check, status, message if failed else "configuration is compliant")]


def audit(client: ArmClient, subscription: str, resource_group: str | None = None) -> dict[str, Any]:
    """Audit the configured ARM resource surfaces and return a deterministic report."""
    resources, failures = _query_resources(client, subscription, resource_group)
    findings = list(failures)
    unique_resources: list[dict[str, Any]] = []
    seen_resources: set[str] = set()
    for resource in resources:
        resource_id = resource.get("id")
        key = resource_id.casefold() if isinstance(resource_id, str) else ""
        if key and key in seen_resources:
            continue
        if key:
            seen_resources.add(key)
        unique_resources.append(resource)
    redis_database_ids = {
        resource["id"].casefold()
        for resource in unique_resources
        if isinstance(resource.get("id"), str)
        and isinstance(resource.get("type"), str)
        and resource["type"].casefold() == "microsoft.cache/redisenterprise/databases"
    }
    ordered_resources = sorted(
        unique_resources,
        key=lambda item: not (
            isinstance(item.get("type"), str)
            and item["type"].casefold() == "microsoft.cache/redisenterprise/databases"
        ),
    )
    for resource in ordered_resources:
        try:
            findings.extend(_inspect_resource(client, resource, redis_database_ids))
        except (TypeError, KeyError, AttributeError, ValueError):
            resource_id = resource.get("id")
            scope = resource_id if isinstance(resource_id, str) and resource_id.startswith("/") else "Resource Graph result"
            findings.append(_unreadable(scope, AuditFailure("resource payload could not be evaluated")))
    findings.sort(key=lambda item: (item["resource_id"].casefold(), item["check"], item["status"]))
    return {
        "scope_disclaimer": DISCLAIMER,
        "subscription": subscription,
        "resource_group": resource_group,
        "compliant_count": sum(item["status"] == "compliant" for item in findings),
        "noncompliant_count": sum(item["status"] == "noncompliant" for item in findings),
        "unreadable_count": sum(item["status"] == "unreadable" for item in findings),
        "findings": findings,
    }


def _redact_emitted_value(value: Any) -> Any:
    """Return an output-safe copy with Azure GUIDs removed from emitted text."""
    if isinstance(value, str):
        return GUID_PATTERN.sub("[REDACTED]", value)
    if isinstance(value, dict):
        return {key: _redact_emitted_value(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_redact_emitted_value(item) for item in value]
    if isinstance(value, tuple):
        return tuple(_redact_emitted_value(item) for item in value)
    return value


def render_markdown(report: dict[str, Any]) -> str:
    """Render a GitHub-safe posture summary without secret-bearing values."""
    report = _redact_emitted_value(report)
    def escape(text: Any) -> str:
        return str(text).replace("|", "\\|").replace("\n", " ")
    lines = [
        "### Read-only secret posture audit",
        "",
        f"> {DISCLAIMER}",
        "",
        f"**Compliant: {report['compliant_count']} | Noncompliant: {report['noncompliant_count']} | Unreadable: {report['unreadable_count']}**",
        "",
        "| Status | Resource | Check | HTTP | Detail |",
        "|---|---|---|---|---|",
    ]
    for item in report["findings"]:
        lines.append(
            f"| {escape(item['status'])} | `{escape(item['resource_id'])}` | `{escape(item['check'])}` | "
            f"{escape(item['http_status'] or '—')} | {escape(item['message'])} |"
        )
    if not report["findings"]:
        lines.append("| compliant | — | scope scan | — | No supported resources found |")
    lines.append("")
    return "\n".join(lines)


def _write_outputs(report: dict[str, Any], args: argparse.Namespace) -> None:
    emitted_report = _redact_emitted_value(report)
    serialized = json.dumps(emitted_report, indent=2, ensure_ascii=True) + "\n"
    markdown = render_markdown(emitted_report)
    if args.json_output:
        args.json_output.write_text(serialized, encoding="utf-8")
    if args.markdown_output:
        with args.markdown_output.open("a", encoding="utf-8") as output:
            output.write(markdown)
    if args.format in {"json", "both"} and not args.json_output:
        print(serialized, end="")
    if args.format in {"markdown", "both"} and not args.markdown_output:
        print(markdown, end="")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--subscription", required=True, help="Azure subscription ID.")
    parser.add_argument("--resource-group", help="Optional resource group scope filter.")
    parser.add_argument("--strict", action="store_true", help="Fail on noncompliant or unreadable findings.")
    parser.add_argument("--format", choices=("json", "markdown", "both"), default="json")
    parser.add_argument("--markdown-output", type=Path, help="Append the Markdown report to this path.")
    parser.add_argument("--json-output", type=Path, help="Write the JSON report to this path.")
    args = parser.parse_args(argv)
    try:
        token = _get_access_token(args.subscription)
        report = audit(ArmClient(token), args.subscription, args.resource_group)
        _write_outputs(report, args)
    except (AuditFailure, OSError, subprocess.SubprocessError) as exc:
        message = _redact_emitted_value(str(exc))
        print(json.dumps({"error": "authentication_or_output_error", "message": message}, ensure_ascii=True), file=sys.stderr)
        return 2
    return 3 if args.strict and (report["noncompliant_count"] or report["unreadable_count"]) else 0


if __name__ == "__main__":
    raise SystemExit(main())
