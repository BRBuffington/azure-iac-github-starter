#!/usr/bin/env python3
"""Deterministic contract & outcome tests for `examples/bicep-ai-foundry-hub`."""

from __future__ import annotations

import json
import re
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
HUB_ROOT = REPO / "examples" / "bicep-ai-foundry-hub"
SPEC_ROOT = REPO / "features" / "bicep-ai-foundry-hub"


def _compile_resources_template() -> dict:
    import shutil
    import subprocess

    az_bin = shutil.which("az") or "az"
    out = subprocess.check_output(
        [az_bin, "bicep", "build", "--file", str(HUB_ROOT / "resources.bicep"), "--stdout"],
        text=True,
    )
    return json.loads(out)


def test_compiled_hub_template_enforces_dual_modes_and_split_rg_pes() -> None:
    tpl = _compile_resources_template()
    assert set(tpl["parameters"]["hubMode"]["allowedValues"]) == {"agentHub", "gatewayHub"}
    assert "foundryHubRefs" in tpl["outputs"]

    resources = tpl["resources"]
    if isinstance(resources, dict):
        res_items = resources
    else:
        res_items = {r["name"]: r for r in resources}

    for mod_key in ("aiSearch", "cosmosDb", "agentStorage"):
        assert mod_key in res_items, f"Missing module {mod_key}"
        assert "isAgentHub" in res_items[mod_key].get("condition", ""), mod_key

    raw_text = (HUB_ROOT / "resources.bicep").read_text(encoding="utf-8")
    assert raw_text.count("resourceGroupResourceId: resourceGroup().id") == 4
    assert "disableLocalAuth: true" in raw_text
    assert "disableLocalAuthentication: true" in raw_text
    assert "allowSharedKeyAccess: false" in raw_text
    assert "publicNetworkAccess: 'Disabled'" in raw_text


def test_bicep_best_practices_and_client_sanitization() -> None:
    bicep_files = sorted(HUB_ROOT.rglob("*.bicep"))
    bicepparam_files = sorted(HUB_ROOT.rglob("*.bicepparam"))
    assert [p.name for p in (HUB_ROOT / "modules").glob("*.bicep")] == ["spoke-subnets.bicep"]

    non_null_bang_re = re.compile(r"[A-Za-z0-9_\])]\!(?=[.\s\],)])")
    for bf in bicep_files:
        content = bf.read_text(encoding="utf-8")
        assert "// ====" not in content, f"Unnecessary ASCII banner comment in {bf.name}"
        for match in re.finditer(
            r"^module\s+\w+\s+'[^']+'\s*=\s*(?:if\s*\([^)]*\)\s*)?(?:\[\s*for[^\n]*\{\n(?P<loop_indent>[ \t]+)|\{\n(?P<direct_indent>[ \t]+))",
            content,
            re.MULTILINE,
        ):
            prop_indent = match.group("loop_indent") or match.group("direct_indent")
            tail = content[match.end() - len(prop_indent) :]
            for raw_line in tail.splitlines():
                if raw_line.startswith(prop_indent) and not raw_line[len(prop_indent) :].startswith(" "):
                    prop = raw_line.strip()
                    if prop.startswith("}"):
                        break
                    assert not prop.startswith("name:"), (
                        f"Module declaration in {bf.name} sets redundant explicit `name:`:\n{raw_line}"
                    )
                elif not raw_line.startswith(prop_indent) and raw_line.strip().startswith("}"):
                    break
        for ln in content.splitlines():
            if not ln.lstrip().startswith("//"):
                assert not non_null_bang_re.search(ln), f"Avoid `!` non-null operator in {bf.name}: {ln}"

    for pf in bicepparam_files:
        assert "// ====" not in pf.read_text(encoding="utf-8")

    tracked_files = [
        p
        for root in (HUB_ROOT, SPEC_ROOT)
        for p in sorted(root.rglob("*"))
        if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts
    ]
    lowered = "\n".join(p.read_text(encoding="utf-8") for p in tracked_files).casefold()
    for bad in ("med" + "star", "fu" + "ria", "over" + "lord", "10.116."):
        assert bad not in lowered, f"Forbidden customer identifier leaked: {bad}"

    hub_only = "\n".join(
        p.read_text(encoding="utf-8")
        for p in sorted(HUB_ROOT.rglob("*"))
        if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts
    ).casefold()
    for internal_jargon in ("terraform", "tfvars", "tfstate", "z_locals", "z_variables", "hashicorp", "click-ops"):
        assert internal_jargon not in hub_only, f"Internal comparison jargon leaked: {internal_jargon}"


def main() -> None:
    test_compiled_hub_template_enforces_dual_modes_and_split_rg_pes()
    test_bicep_best_practices_and_client_sanitization()
    print("Bicep AI Foundry hub contracts passed")


if __name__ == "__main__":
    main()
