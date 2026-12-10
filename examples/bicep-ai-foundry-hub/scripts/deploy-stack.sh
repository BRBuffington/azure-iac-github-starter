#!/usr/bin/env bash
# deploy-stack.sh - Safe Bicep Deployment Stack Runner for Functional Foundry Hub (Dry-Run by Default)
# Standard gated workflow for RG-scoped or subscription-scoped Bicep platform stamps:
#   1. Mandatory `--subscription` pin (never relies on ambient `az account show`).
#   2. `az bicep lint` + `az bicep build-params` compile check.
#   3. Live `what-if` piped through `guard_whatif.py` (aborts on unauthorized
#      RG/VNet lifecycle or parent-VNet mutations and unexpected deletes).
#   4. Native `az stack group|sub create` when `--apply` is explicitly passed.
# Do not exclude Microsoft.App/containerApps/write on UAT/PRD denyWriteAndDelete
# infrastructure stacks: it permits ingress, identity, secrets, and registry drift.
# Use a separate digest-only release stack or enforce compensating Azure Policy
# for the allowed private ACR, internal ingress, and required UAMI.
# Deploying OIDC identities need ABAC-constrained Microsoft.Authorization/roleAssignments/write
# for approved non-admin runtime/data roles, including any RBAC-only Key Vault grants.
set -euo pipefail

SCOPE=""
SUBSCRIPTION=""
RESOURCE_GROUP=""
LOCATION="eastus2"
STACK_NAME=""
PARAM_FILE=""
DENY_MODE=""
ACTION_ON_UNMANAGE=""
EXCLUDED_PRINCIPALS=""
EXCLUDED_ACTIONS=""
ALLOW_DELETE="false"
APPLY="false"
SKIP_BRANCH_GUARD="false"
GUARD_FLAGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scope) SCOPE="$2"; shift 2 ;;
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    --stack-name) STACK_NAME="$2"; shift 2 ;;
    --parameters) PARAM_FILE="$2"; shift 2 ;;
    --deny-mode) DENY_MODE="$2"; shift 2 ;;
    --action-on-unmanage) ACTION_ON_UNMANAGE="$2"; shift 2 ;;
    --deny-settings-excluded-principals|--excluded-principals) EXCLUDED_PRINCIPALS="$2"; shift 2 ;;
    --deny-settings-excluded-actions|--excluded-actions) EXCLUDED_ACTIONS="$2"; shift 2 ;;
    --approved-supernet|--reserved-cidrs-file)
      if [[ $# -lt 2 || "$2" == --* ]]; then echo "$1 requires a value" >&2; exit 2; fi
      GUARD_FLAGS+=("$1" "$2"); shift 2 ;;
    --allow-delete) ALLOW_DELETE="true"; shift ;;
    --apply) APPLY="true"; shift ;;
    --skip-branch-guard) SKIP_BRANCH_GUARD="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$SUBSCRIPTION" || -z "$PARAM_FILE" || -z "$STACK_NAME" || -z "$SCOPE" || -z "$DENY_MODE" || -z "$ACTION_ON_UNMANAGE" ]]; then
  echo "Usage: $0 --subscription <sub-id> --stack-name <name> --parameters <file.bicepparam> --scope rg|sub --deny-mode none|denyDelete|denyWriteAndDelete --action-on-unmanage detachAll|deleteResources|deleteAll [--resource-group <rg>] [--deny-settings-excluded-principals <group-oid1,group-oid2>] [--deny-settings-excluded-actions <action1,action2>] [--allow-delete] [--approved-supernet <CIDR>] [--reserved-cidrs-file <file>] [--apply]" >&2
  exit 2
fi

if [[ "$DENY_MODE" != "none" && "$DENY_MODE" != "denyDelete" && "$DENY_MODE" != "denyWriteAndDelete" ]]; then
  echo "--deny-mode must be 'none', 'denyDelete', or 'denyWriteAndDelete' (got: ${DENY_MODE})" >&2
  exit 2
fi

PRINCIPAL_LIST=()
if [[ -n "$EXCLUDED_PRINCIPALS" ]]; then
  IFS=',' read -r -a PRINCIPAL_LIST <<<"$EXCLUDED_PRINCIPALS"
  if (( ${#PRINCIPAL_LIST[@]} > 5 )); then
    echo "Azure Deployment Stacks silently ignore entries beyond 5 excluded principals (got ${#PRINCIPAL_LIST[@]}); consolidate identities into Microsoft Entra security groups; excluded principals must be group object IDs." >&2
    exit 2
  fi
fi

ACTION_LIST=()
if [[ -n "$EXCLUDED_ACTIONS" ]]; then
  IFS=',' read -r -a ACTION_LIST <<<"$EXCLUDED_ACTIONS"
  if (( ${#ACTION_LIST[@]} > 200 )); then
    echo "Azure Deployment Stacks allow at most 200 excluded actions (got ${#ACTION_LIST[@]})." >&2
    exit 2
  fi
fi

if [[ "$SCOPE" != "rg" && "$SCOPE" != "sub" ]]; then
  echo "--scope must be 'rg' or 'sub' (got: ${SCOPE})" >&2
  exit 2
fi

if [[ "$ACTION_ON_UNMANAGE" != "detachAll" && "$ACTION_ON_UNMANAGE" != "deleteResources" && "$ACTION_ON_UNMANAGE" != "deleteAll" ]]; then
  echo "--action-on-unmanage must be 'detachAll', 'deleteResources', or 'deleteAll' (got: ${ACTION_ON_UNMANAGE})" >&2
  exit 2
fi

if [[ "$SCOPE" == "rg" && -z "$RESOURCE_GROUP" ]]; then
  echo "--resource-group is required when --scope=rg" >&2
  exit 2
fi

if [[ "$ACTION_ON_UNMANAGE" != "detachAll" && "$ALLOW_DELETE" != "true" ]]; then
  echo "--allow-delete is required when --action-on-unmanage=${ACTION_ON_UNMANAGE} (ARM deployment what-if does not preview Deployment Stack unmanage deletions)" >&2
  exit 2
fi

PYTHON_BIN="$(command -v python3 || command -v python)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMPLATE_FILE="${ROOT_DIR}/resources.bicep"

if [[ "$SCOPE" == "sub" ]]; then
  TEMPLATE_FILE="${ROOT_DIR}/main.bicep"
  GUARD_FLAGS+=("--allow-rg-create")
fi
if [[ "$ALLOW_DELETE" != "true" ]]; then
  GUARD_FLAGS+=("--fail-on-delete")
fi

if [[ "$APPLY" == "true" && "$SKIP_BRANCH_GUARD" != "true" ]]; then
  "$PYTHON_BIN" "$(cd "$ROOT_DIR/../.." && pwd)/.github/scripts/_guard_branch.py" \
    --entrypoint "$TEMPLATE_FILE" --parameters "$PARAM_FILE" --apply
fi

echo "==> [1/4] Compiling & linting Bicep (${TEMPLATE_FILE} + ${PARAM_FILE})"
az bicep lint --file "$TEMPLATE_FILE"
az bicep build-params --file "$PARAM_FILE" --stdout >/dev/null

echo "==> [2/4] Running ARM what-if preview against subscription ${SUBSCRIPTION}"
if [[ "$SCOPE" == "rg" ]]; then
  az deployment group what-if \
    --subscription "$SUBSCRIPTION" \
    --resource-group "$RESOURCE_GROUP" \
    --template-file "$TEMPLATE_FILE" \
    --parameters "$PARAM_FILE" \
    --no-pretty-print | "$PYTHON_BIN" "${SCRIPT_DIR}/guard_whatif.py" "${GUARD_FLAGS[@]}"
else
  az deployment sub what-if \
    --subscription "$SUBSCRIPTION" \
    --location "$LOCATION" \
    --template-file "$TEMPLATE_FILE" \
    --parameters "$PARAM_FILE" \
    --no-pretty-print | "$PYTHON_BIN" "${SCRIPT_DIR}/guard_whatif.py" "${GUARD_FLAGS[@]}"
fi

echo "==> [3/4] Fail-closed boundary & delete guards passed"

if [[ "$APPLY" != "true" ]]; then
  echo "==> [4/4] Dry-run complete (--apply not set; zero Azure mutations performed)."
  exit 0
fi

echo "==> [4/4] Applying Azure Deployment Stack '${STACK_NAME}' (scope=${SCOPE}, deny=${DENY_MODE}, unmanage=${ACTION_ON_UNMANAGE})"
EXTRA_STACK_ARGS=()
if [[ "$DENY_MODE" != "none" ]]; then
  EXTRA_STACK_ARGS+=("--deny-settings-apply-to-child-scopes")
  if (( ${#PRINCIPAL_LIST[@]} > 0 )); then
    EXTRA_STACK_ARGS+=("--deny-settings-excluded-principals" "${PRINCIPAL_LIST[@]}")
  fi
  if (( ${#ACTION_LIST[@]} > 0 )); then
    EXTRA_STACK_ARGS+=("--deny-settings-excluded-actions" "${ACTION_LIST[@]}")
  fi
fi

if [[ "$SCOPE" == "rg" ]]; then
  az stack group create \
    --subscription "$SUBSCRIPTION" \
    --resource-group "$RESOURCE_GROUP" \
    --name "$STACK_NAME" \
    --template-file "$TEMPLATE_FILE" \
    --parameters "$PARAM_FILE" \
    --action-on-unmanage "$ACTION_ON_UNMANAGE" \
    --deny-settings-mode "$DENY_MODE" \
    --yes \
    "${EXTRA_STACK_ARGS[@]}"
else
  az stack sub create \
    --subscription "$SUBSCRIPTION" \
    --location "$LOCATION" \
    --name "$STACK_NAME" \
    --template-file "$TEMPLATE_FILE" \
    --parameters "$PARAM_FILE" \
    --action-on-unmanage "$ACTION_ON_UNMANAGE" \
    --deny-settings-mode "$DENY_MODE" \
    --yes \
    "${EXTRA_STACK_ARGS[@]}"
fi
