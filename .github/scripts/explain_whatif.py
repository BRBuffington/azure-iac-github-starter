#!/usr/bin/env python3
"""Render a bounded, fail-closed, advisory summary of ARM what-if output.

String before/after values are redacted by default and are visible only for a
narrow allowlist of credential-free structural metadata.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime
from pathlib import Path
from typing import Any

MAX_DEPTH = 64
MAX_DISPLAY_CHARS = 600
_REDACTED = "[REDACTED]"
_SECRET_PATTERN = re.compile(
    r"secret|password|passwd|passphrase|credential|token|conn(?:ection)?.?string|api.?key|access.?key|private.?key"
    r"|(?:^|[.\[\]_\-/])key(?:s)?(?:$|[.\[\]_\-/])"
    r"|(?:^|[.\[\]_\-/])(?:shared|primary|secondary|account|master|admin|sas|auth|signing|encryption|instrumentation|query|subscription|host|function|system)keys?(?:$|[.\[\]_\-/])",
    re.I,
)
_CAMEL_CASE_SECRET_SUFFIX_PATTERN = re.compile(
    r"[a-z0-9](?:Keys?|Secrets?|Tokens?|Password|Passphrase|Credentials?|ConnectionString|ConnString)(?=$|[.\[\]_\-/])"
)
_SECRET_STORE_TYPES = {
    "microsoft.appconfiguration/configurationstores/keyvalues",
    "microsoft.keyvault/vaults/secrets",
}
_SECRET_VALUE_CONTAINERS = {
    "appsettings",
    "authsettings",
    "authsettingsv2",
    "connectionstrings",
    "customheaders",
    "dapr",
    "env",
    "environmentvariables",
    "headers",
    "keyvalues",
    "namedvalues",
    "parameters",
    "protectedsettings",
    "registries",
    "scale",
    "secrets",
    "secureenvironmentvariables",
    "settings",
    "siteconfig",
}
_SAFE_STRING_LEAF_NAMES = {
    "accesstier",
    "allowblobpublicaccess",
    "allowsharedkeyaccess",
    "apiversion",
    "bypass",
    "capacity",
    "defaultaction",
    "disablelocalauth",
    "enablerbacauthorization",
    "enablesoftdelete",
    "enablepurgeprotection",
    "etag",
    "family",
    "httpsonly",
    "kind",
    "location",
    "minimumtlsversion",
    "name",
    "networkingmode",
    "provisioningstate",
    "publicnetworkaccess",
    "redundancymode",
    "size",
    "sku",
    "tier",
    "type",
    "virtualnetworktype",
    "zoneredundant",
}
_CREDENTIAL_STRING_MARKERS = (
    "si" + "g=",
    "s" + "v=",
    "se=",
    "sp=",
    "sr=",
    "sharedaccess" + "key",
    "sharedaccesssignature",
    "accountkey=",
    "password=",
    "pwd=",
    "secret=",
    "bea" + "rer ",
    "basic ",
    "-----" + "begin",
    "ey" + "j",
)
_TAG_DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})?)?$")
_TAG_ENVIRONMENTS = {"dev", "tst", "test", "qa", "uat", "stg", "stage", "staging", "prd", "prod", "production", "nonprod", "sandbox", "shared"}
_SUBSCRIPTION_GUID_PATTERN = re.compile(r"/subscriptions/[0-9a-f-]{36}", re.I)


class WhatIfError(ValueError):
    """An input that cannot be safely summarized."""

    def __init__(self, code: str, detail: str):
        super().__init__(detail)
        self.code = code
        self.detail = detail


def _require_dict(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise WhatIfError("invalid_payload_shape", f"{label} must be a JSON object.")
    return value


def _has_secret_marker(value: str) -> bool:
    return bool(_SECRET_PATTERN.search(value) or _CAMEL_CASE_SECRET_SUFFIX_PATTERN.search(value))


def _resource_type(resource_id: str) -> str:
    segments = [part for part in resource_id.split("/") if part]
    lowered = [part.casefold() for part in segments]
    if "providers" not in lowered:
        return ""
    provider_index = len(lowered) - 1 - lowered[::-1].index("providers")
    provider_tail = segments[provider_index + 1 :]
    if len(provider_tail) < 3:
        return ""
    return f"{provider_tail[0]}/{'/'.join(provider_tail[1::2])}".casefold()


def _is_secret_path(path: str, resource_id: str = "") -> bool:
    if _has_secret_marker(path):
        return True
    path_segments = re.findall(r"[A-Za-z0-9_$-]+", path)
    folded_segments = [segment.casefold() for segment in path_segments]
    if _SECRET_VALUE_CONTAINERS.intersection(folded_segments):
        return True
    leaf_name = folded_segments[-1] if folded_segments else ""
    if leaf_name not in {"value", "secretvalue"}:
        return False
    if _resource_type(resource_id) in _SECRET_STORE_TYPES:
        return True
    return bool(
        _SECRET_VALUE_CONTAINERS.intersection(folded_segments[:-1])
    )


def _is_safe_string_path(path: str, value: str | None = None) -> bool:
    """Return whether a path and optional tag value are explicitly safe."""
    segments = [segment.casefold() for segment in re.findall(r"[A-Za-z0-9_$-]+", path)]
    if len(segments) == 2 and segments[0] == "tags":
        if value is None:
            return False
        if segments[1] in {"datemodified", "datecreated"}:
            return _is_tag_date(value)
        return segments[1] == "environment" and value.casefold() in _TAG_ENVIRONMENTS
    if segments and segments[-1] not in _SAFE_STRING_LEAF_NAMES:
        return False
    if len(segments) == 1:
        return True
    if segments[0] == "properties":
        return True
    return segments in (
        ["sku", "name"],
        ["sku", "tier"],
        ["sku", "family"],
        ["sku", "size"],
        ["identity", "type"],
    )


def _is_safe_container_path(path: str) -> bool:
    segments = [segment.casefold() for segment in re.findall(r"[A-Za-z0-9_$-]+", path)]
    return segments in (
        ["tags"],
        ["properties", "tags"],
        ["identity"],
        ["properties", "identity"],
    ) or _is_safe_string_path(path)


def _is_credential_free_string(value: str) -> bool:
    if len(value) > 128 or "\n" in value or "\r" in value or "?" in value:
        return False
    folded = value.casefold()
    return not any(marker in folded for marker in _CREDENTIAL_STRING_MARKERS)


def _is_tag_date(value: Any) -> bool:
    if not isinstance(value, str) or not _TAG_DATE_PATTERN.fullmatch(value):
        return False
    try:
        datetime.fromisoformat(value.removesuffix("Z") + ("+00:00" if value.endswith("Z") else ""))
    except ValueError:
        return False
    return True


def _cosmetic_reason(path: str, before: Any, after: Any) -> str | None:
    """Return a reason only for narrow, value-checked ARM readback no-ops."""
    normalized = path.casefold()
    if (
        normalized == "tags.datemodified"
        and _is_tag_date(before)
        and _is_tag_date(after)
        and before != after
    ):
        return "provenance timestamp-only tag update (ISO-8601 value checked)"
    if normalized == "properties.isolationscope" and ((before == "None" and after is None) or (before is None and after == "None")):
        return "known ARM isolationScope None/null readback normalization"
    if normalized == "properties.zoneredundant" and ((before is False and after is None) or (before is None and after is False)):
        return "known ARM zoneRedundant false/null unset readback normalization"
    # This exact path is deliberately documented here because null-to-zero is
    # not generally a no-op. Treat it only as the documented ARM SKU capacity
    # readback shape, with both values explicitly value-checked.
    if normalized == "sku.capacity" and ((before is None and type(after) is int and after == 0) or (after is None and type(before) is int and before == 0)):
        return "documented ARM sku.capacity null/0 unset readback normalization"
    return None


def _row(
    resource_id: str,
    change_type: Any,
    property_path: str,
    before: Any,
    after: Any,
    classification: str,
    reason: str,
) -> dict[str, Any]:
    return {
        "resource_id": resource_id,
        "change_type": str(change_type or "Unknown"),
        "property_path": property_path,
        "before": before,
        "after": after,
        "classification": classification,
        "reason": reason,
    }


def _join_path(parent: str, property_name: Any) -> str:
    name = str(property_name or "").strip()
    return ".".join(part for part in (parent, name) if part)


def _object_has_secret_marker(value: Any) -> bool:
    if not isinstance(value, dict):
        return False
    if value.get("secret") is True:
        return True
    return any(
        isinstance(value.get(field), str) and _has_secret_marker(value[field])
        for field in ("name", "key")
    )


def _delta_has_secret_marker(deltas: list[Any]) -> bool:
    for raw_delta in deltas:
        if not isinstance(raw_delta, dict):
            continue
        name = str(raw_delta.get("propertyName", raw_delta.get("path", ""))).casefold()
        if name not in {"name", "key"}:
            continue
        if any(
            isinstance(raw_delta.get(side), str) and _has_secret_marker(raw_delta[side])
            for side in ("before", "after")
        ):
            return True
    return False


def _flatten_delta(
    resource_id: str,
    deltas: list[Any],
    parent_path: str,
    depth: int,
    secret_context: bool = False,
) -> list[dict[str, Any]]:
    if depth > MAX_DEPTH:
        raise WhatIfError("excessive_nesting", f"ARM delta nesting exceeds {MAX_DEPTH} levels.")
    rows: list[dict[str, Any]] = []
    parent_is_secret = secret_context or _delta_has_secret_marker(deltas)
    for index, raw_delta in enumerate(deltas):
        delta = _require_dict(raw_delta, f"delta[{index}]")
        property_path = _join_path(parent_path, delta.get("propertyName", delta.get("path", "")))
        property_type = delta.get("propertyChangeType")
        for child_key in ("delta", "children"):
            if child_key in delta and delta[child_key] is not None and not isinstance(delta[child_key], list):
                raise WhatIfError("invalid_delta", f"delta at {property_path or '<root>'} must be a list.")
        child_lists = [
            delta[key]
            for key in ("delta", "children")
            if isinstance(delta.get(key), list)
        ]
        children = child_lists[0] if child_lists else None

        child_secret_context = (
            parent_is_secret
            or _object_has_secret_marker(delta.get("before"))
            or _object_has_secret_marker(delta.get("after"))
        )
        if property_type == "Modify" and children:
            rows.extend(
                _flatten_delta(resource_id, children, property_path, depth + 1, child_secret_context)
            )
            continue
        before, after = delta.get("before"), delta.get("after")
        leaf_name = str(delta.get("propertyName", delta.get("path", ""))).casefold()
        if (
            (child_secret_context and leaf_name in {"value", "secretvalue"})
            or _is_secret_path(property_path, resource_id)
        ):
            before = after = _REDACTED
        if property_type == "Modify" and not children:
            if children == []:
                rows.append(
                    _row(
                        resource_id,
                        property_type,
                        property_path,
                        before,
                        after,
                        "material",
                        "empty-delta Modify is unexpanded and may hide material drift",
                    )
                )
                continue
            reason = _cosmetic_reason(property_path, before, after)
            if reason:
                rows.append(_row(resource_id, property_type, property_path, before, after, "cosmetic", reason))
            else:
                rows.append(_row(resource_id, property_type, property_path, before, after, "material", "Modify leaf is not a narrowly verified cosmetic normalization"))
            continue

        label = str(property_type or "Unknown")
        rows.append(
            _row(
                resource_id,
                property_type,
                property_path,
                before,
                after,
                "material",
                f"{label} delta is always treated as material",
            )
        )
    return rows


def flatten_whatif(payload: Any) -> list[dict[str, Any]]:
    """Flatten a successful ARM what-if payload into deterministic leaf rows."""
    envelope = _require_dict(payload, "what-if payload")
    status = envelope.get("status", "Succeeded")
    if status != "Succeeded":
        raise WhatIfError("whatif_not_succeeded", f"Expected status 'Succeeded', got {status!r}.")
    if envelope.get("error"):
        raise WhatIfError("whatif_operation_error", "Top-level ARM what-if error is present.")
    changes = envelope.get("changes")
    if not isinstance(changes, list):
        raise WhatIfError("invalid_payload_shape", "Top-level changes must be a JSON list.")

    rows: list[dict[str, Any]] = []
    for index, raw_change in enumerate(changes):
        change = _require_dict(raw_change, f"changes[{index}]")
        resource_id = change.get("resourceId")
        change_type = change.get("changeType")
        if not isinstance(resource_id, str) or not resource_id.startswith("/"):
            raise WhatIfError("invalid_change", f"changes[{index}] has an invalid resourceId.")
        if not isinstance(change_type, str) or not change_type:
            raise WhatIfError("invalid_change", f"changes[{index}] has an invalid changeType.")
        deltas = change.get("delta")
        if deltas is not None and not isinstance(deltas, list):
            raise WhatIfError("invalid_delta", f"changes[{index}].delta must be a list.")

        if change_type == "Modify" and deltas:
            rows.extend(_flatten_delta(resource_id, deltas, "", 1))
        elif change_type == "Modify":
            rows.append(
                _row(
                    resource_id,
                    change_type,
                    "",
                    change.get("before"),
                    change.get("after"),
                    "material",
                    "empty-delta Modify is unexpanded and may hide material drift",
                )
            )
        else:
            normalized_change_type = change_type.casefold()
            benign_reasons = {
                "nochange": "Unchanged resource (NoChange)",
                "ignore": "Ignored resource (Ignore)",
            }
            reason = benign_reasons.get(normalized_change_type)
            rows.append(
                _row(
                    resource_id,
                    change_type,
                    "",
                    change.get("before"),
                    change.get("after"),
                    "benign" if reason else "material",
                    reason or f"{change_type} resource change is always treated as material",
                )
            )

    return sorted(rows, key=lambda item: (item["resource_id"].casefold(), item["property_path"].casefold(), item["change_type"]))


def summarize_whatif(payload: Any) -> dict[str, Any]:
    """Build the JSON-serializable summary contract."""
    rows = flatten_whatif(payload)
    return {
        "ok": True,
        "material_count": sum(row["classification"] == "material" for row in rows),
        "cosmetic_count": sum(row["classification"] == "cosmetic" for row in rows),
        "total_resources": len({row["resource_id"].casefold() for row in rows}),
        "changes": rows,
    }


def _mask_subscription_id(value: str) -> str:
    return _SUBSCRIPTION_GUID_PATTERN.sub("/subscriptions/[REDACTED]", value)


def _resource_label(resource_id: str) -> tuple[str, str]:
    match = re.fullmatch(r"/subscriptions/[^/]+/resourceGroups/([^/]+)", resource_id, re.I)
    if match:
        return "Microsoft.Resources/resourceGroups", match.group(1)
    segments = [part for part in resource_id.split("/") if part]
    lowered = [part.casefold() for part in segments]
    if "providers" in lowered:
        start = len(lowered) - 1 - lowered[::-1].index("providers") + 1
        tail = segments[start:]
        if len(tail) >= 3:
            return f"{tail[0]}/{'/'.join(tail[1::2])}", tail[-1]
    return "Unknown", segments[-1] if segments else resource_id


def _redact_value(
    value: Any, path: str = "", depth: int = 0, resource_id: str = ""
) -> Any:
    if _is_secret_path(path, resource_id):
        return _REDACTED
    if depth > MAX_DEPTH:
        return "[VALUE TOO DEEPLY NESTED]"
    if isinstance(value, dict):
        if value and not _is_safe_container_path(path):
            return _REDACTED
        secret_object = _object_has_secret_marker(value)
        return {
            str(key): (
                _REDACTED
                if secret_object and str(key).casefold() in {"value", "secretvalue"}
                else _redact_value(item, _join_path(path, key), depth + 1, resource_id)
            )
            for key, item in value.items()
        }
    if isinstance(value, list):
        if value and not _is_safe_container_path(path):
            return _REDACTED
        return [
            _redact_value(item, f"{path}[{index}]", depth + 1, resource_id)
            for index, item in enumerate(value)
        ]
    if isinstance(value, str):
        if _is_safe_string_path(path, value) and _is_credential_free_string(value):
            return value
        return _REDACTED
    # JSON primitives are non-secret by type and remain visible unless the path
    # crossed a secret-name or secret-container boundary above.
    return value


def _safe_row_value(value: Any, property_path: str, resource_id: str = "") -> Any:
    # Resource-level rows contain unbounded FullResourcePayloads. Retain the
    # change classification, but never publish those raw resource objects.
    if not property_path:
        return _REDACTED
    return _redact_value(value, property_path, resource_id=resource_id)


def _display(value: Any) -> str:
    text = json.dumps(value, ensure_ascii=True, sort_keys=True) if not isinstance(value, str) else value
    if len(text) > MAX_DISPLAY_CHARS:
        text = text[: MAX_DISPLAY_CHARS - 16] + "…[truncated]"
    return text.replace("\r", " ").replace("\n", "<br>").replace("|", "\\|").replace("`", "&#96;")


def _table(rows: list[dict[str, Any]]) -> list[str]:
    lines = [
        "| Resource type / name | Change type | Leaf path | Sanitized before → after | Classification reason |",
        "|---|---|---|---|---|",
    ]
    for row in rows:
        resource_type, name = _resource_label(row["resource_id"])
        before = _display(
            _safe_row_value(row["before"], row["property_path"], row["resource_id"])
        )
        after = _display(
            _safe_row_value(row["after"], row["property_path"], row["resource_id"])
        )
        resource = _display(f"{resource_type} / {name}")
        lines.append(
            f"| {resource} | {_display(row['change_type'])} | {_display(row['property_path'] or '<resource>')} | "
            f"{before} → {after} | {_display(row['reason'])} |"
        )
    if len(rows) == 0:
        lines.append("| — | — | — | — | None |")
    return lines


def render_markdown_summary(summary: dict[str, Any]) -> str:
    """Render sanitized GitHub Markdown without exposing raw secret values."""
    rows = summary["changes"]
    material = [row for row in rows if row["classification"] == "material"]
    cosmetic = [row for row in rows if row["classification"] == "cosmetic"]
    lines = [
        "### Advisory ARM what-if classification",
        "",
        "> **Advisory reviewer aid based on sanitized `what-if` data.** This summary never auto-bypasses any `<env>-apply` human Environment approval gate; `guard_whatif.py` remains the authoritative fail-closed blocker.",
        "",
        f"**Material changes: {summary['material_count']} | Known ARM cosmetic noise: {summary['cosmetic_count']} | Total resources: {summary['total_resources']}**",
        "",
        "#### Material Changes",
        "",
        *_table(material),
        "",
        "<details>",
        f"<summary>Known ARM Cosmetic Noise ({summary['cosmetic_count']})</summary>",
        "",
        *_table(cosmetic),
        "",
        "</details>",
        "",
    ]
    return _mask_subscription_id("\n".join(lines))


def _safe_output_summary(summary: dict[str, Any]) -> dict[str, Any]:
    changes = []
    for row in summary["changes"]:
        safe = dict(row)
        safe["resource_id"] = _mask_subscription_id(row["resource_id"])
        safe["before"] = _safe_row_value(
            row["before"], row["property_path"], row["resource_id"]
        )
        safe["after"] = _safe_row_value(
            row["after"], row["property_path"], row["resource_id"]
        )
        changes.append(safe)
    return summary | {"changes": changes}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", help="ARM what-if JSON path (defaults to stdin).")
    parser.add_argument("--markdown-output", type=Path, help="Append Markdown to this file.")
    parser.add_argument("--json-output", type=Path, help="Write classified JSON to this file.")
    args = parser.parse_args(argv)

    try:
        raw = Path(args.input).read_text(encoding="utf-8-sig") if args.input else sys.stdin.read()
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise WhatIfError("invalid_json", f"Invalid JSON at line {exc.lineno}, column {exc.colno}: {exc.msg}.") from exc
        summary = summarize_whatif(payload)
        markdown = render_markdown_summary(summary)
        if args.markdown_output:
            with args.markdown_output.open("a", encoding="utf-8") as output:
                output.write(markdown)
                if not markdown.endswith("\n"):
                    output.write("\n")
        else:
            print(markdown, end="")
        if args.json_output:
            args.json_output.write_text(
                json.dumps(_safe_output_summary(summary), indent=2, ensure_ascii=True) + "\n",
                encoding="utf-8",
            )
    except (OSError, WhatIfError) as exc:
        code = exc.code if isinstance(exc, WhatIfError) else "io_error"
        detail = exc.detail if isinstance(exc, WhatIfError) else str(exc)
        print(json.dumps({"ok": False, "error": code, "detail": detail}), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())