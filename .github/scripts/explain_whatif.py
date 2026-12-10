#!/usr/bin/env python3
"""Render a bounded, fail-closed, advisory summary of ARM what-if output."""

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
_SECRET_PATTERN = re.compile(r"secret|password|passwd|token|connection.?string|api.?key|access.?key|(^|[.\[\]_-])key(s)?($|[.\[\]_-])|private.?key", re.I)
_UTC_TIMESTAMP = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$")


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


def _is_utc_timestamp(value: Any) -> bool:
    if not isinstance(value, str) or not _UTC_TIMESTAMP.fullmatch(value):
        return False
    try:
        datetime.fromisoformat(value.removesuffix("Z") + "+00:00")
    except ValueError:
        return False
    return True


def _cosmetic_reason(path: str, before: Any, after: Any) -> str | None:
    """Return a reason only for narrow, value-checked ARM readback no-ops."""
    normalized = path.casefold()
    if (
        normalized == "tags.datemodified"
        and _is_utc_timestamp(before)
        and _is_utc_timestamp(after)
        and before != after
    ):
        return "provenance timestamp-only tag update (UTC value checked)"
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


def _flatten_delta(
    resource_id: str,
    deltas: list[Any],
    parent_path: str,
    depth: int,
) -> list[dict[str, Any]]:
    if depth > MAX_DEPTH:
        raise WhatIfError("excessive_nesting", f"ARM delta nesting exceeds {MAX_DEPTH} levels.")
    rows: list[dict[str, Any]] = []
    for index, raw_delta in enumerate(deltas):
        delta = _require_dict(raw_delta, f"delta[{index}]")
        property_path = _join_path(parent_path, delta.get("propertyName", delta.get("path", "")))
        property_type = delta.get("propertyChangeType")
        children = delta.get("delta")
        if children is not None and not isinstance(children, list):
            raise WhatIfError("invalid_delta", f"delta at {property_path or '<root>'} must be a list.")

        if property_type == "Modify" and children:
            rows.extend(_flatten_delta(resource_id, children, property_path, depth + 1))
            continue
        before, after = delta.get("before"), delta.get("after")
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
    if envelope.get("status") != "Succeeded":
        raise WhatIfError("whatif_not_succeeded", f"Expected status 'Succeeded', got {envelope.get('status')!r}.")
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
            rows.append(
                _row(
                    resource_id,
                    change_type,
                    "",
                    change.get("before"),
                    change.get("after"),
                    "material",
                    f"{change_type} resource change is always treated as material",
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


def _redact_value(value: Any, path: str = "", depth: int = 0) -> Any:
    if _SECRET_PATTERN.search(path):
        return _REDACTED
    if depth > MAX_DEPTH:
        return "[VALUE TOO DEEPLY NESTED]"
    if isinstance(value, dict):
        return {str(key): _redact_value(item, _join_path(path, key), depth + 1) for key, item in value.items()}
    if isinstance(value, list):
        return [_redact_value(item, f"{path}[{index}]", depth + 1) for index, item in enumerate(value)]
    return value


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
        before = _display(_redact_value(row["before"], row["property_path"]))
        after = _display(_redact_value(row["after"], row["property_path"]))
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
        "> **Advisory reviewer aid alongside the full `what-if` artifact.** This summary never auto-bypasses any `<env>-apply` human Environment approval gate; `guard_whatif.py` remains the authoritative fail-closed blocker.",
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
    return "\n".join(lines)


def _safe_output_summary(summary: dict[str, Any]) -> dict[str, Any]:
    changes = []
    for row in summary["changes"]:
        safe = dict(row)
        safe["before"] = _redact_value(row["before"], row["property_path"])
        safe["after"] = _redact_value(row["after"], row["property_path"])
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