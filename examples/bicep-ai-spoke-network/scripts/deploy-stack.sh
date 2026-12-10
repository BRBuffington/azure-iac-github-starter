#!/usr/bin/env bash
# Dry-run by default. Use --apply only in an approved deployment job.
set -euo pipefail

scope=rg subscription= resource_group= location=eastus stack= parameters=
deny_mode= unmanage=detachAll apply=false allow_delete=false skip_branch_guard=false
principal_list=() action_list=() guard=(--allow-vnet-create)

usage() {
  echo "Usage: $0 --subscription ID --stack-name NAME --parameters FILE [--scope rg|sub] [--resource-group RG] [--location REGION] [--reserved-cidrs-file FILE] [--approved-supernet CIDR] [--apply]" >&2
  exit 2
}

while (($#)); do
  case "$1" in
    --apply) apply=true; shift; continue ;;
    --skip-branch-guard) skip_branch_guard=true; shift; continue ;;
    --allow-delete) allow_delete=true; shift; continue ;;
    --help) usage ;;
  esac
  [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || usage
  case "$1" in
    --scope) scope=$2 ;;
    --subscription) subscription=$2 ;;
    --resource-group) resource_group=$2 ;;
    --location) location=$2 ;;
    --stack-name) stack=$2 ;;
    --parameters) parameters=$2 ;;
    --deny-mode) deny_mode=$2 ;;
    --action-on-unmanage) unmanage=$2 ;;
    --deny-settings-excluded-principals|--excluded-principals) IFS=, read -r -a principal_list <<<"$2" ;;
    --deny-settings-excluded-actions|--excluded-actions) IFS=, read -r -a action_list <<<"$2" ;;
    --approved-supernet|--reserved-cidrs-file) guard+=("$1" "$2") ;;
    *) usage ;;
  esac
  shift 2
done

[[ -n "$subscription" && -n "$stack" && -f "$parameters" ]] || usage
[[ -z "$deny_mode" || "$deny_mode" == none || "$deny_mode" == denyDelete || "$deny_mode" == denyWriteAndDelete ]] || usage
[[ "$apply" != true || -n "$deny_mode" ]] || { echo '--apply requires an explicit --deny-mode (none, denyDelete, or denyWriteAndDelete).' >&2; exit 2; }
[[ "$unmanage" == detachAll || "$unmanage" == deleteResources || "$unmanage" == deleteAll ]] || usage
[[ "$unmanage" == detachAll || "$allow_delete" == true ]] || { echo 'Unmanage deletes require --allow-delete and separate stack review.' >&2; exit 2; }
(( ${#principal_list[@]} <= 5 && ${#action_list[@]} <= 200 )) || { echo 'Too many deny exclusions; consolidate principals into Entra groups.' >&2; exit 2; }
[[ "$allow_delete" == true ]] || guard+=(--fail-on-delete)
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "$scope" in
  rg) [[ -n "$resource_group" ]] || usage; deploy_scope=group; target=(--resource-group "$resource_group"); template=resources ;;
  sub) deploy_scope=sub; target=(--location "$location"); template=main; guard+=(--allow-rg-create) ;;
  *) usage ;;
esac

if [[ "$apply" == true && "$skip_branch_guard" != true ]]; then
  "${PYTHON_BIN:-python3}" "$(cd "$root/../.." && pwd)/.github/scripts/_guard_branch.py" \
    --entrypoint "$root/$template.bicep" --parameters "$parameters" --apply
fi

if [[ -n "${BICEP_BIN:-}" ]]; then
  "$BICEP_BIN" lint "$root/$template.bicep"
  "$BICEP_BIN" build-params "$parameters" --stdout >/dev/null
else
  az bicep lint --file "$root/$template.bicep"
  az bicep build-params --file "$parameters" --stdout >/dev/null
fi
python_bin="${PYTHON_BIN:-$(command -v python3 || command -v python)}"
args=(--subscription "$subscription" "${target[@]}" --template-file "$root/$template.bicep" --parameters "$parameters")
az deployment "$deploy_scope" what-if "${args[@]}" --result-format FullResourcePayloads --no-pretty-print --output json |
  "$python_bin" "$root/scripts/guard_whatif.py" "${guard[@]}"

if [[ "$apply" != true ]]; then
  echo 'Dry run complete; no Azure resources changed.'
  exit 0
fi
extra=()
if [[ "$deny_mode" != none ]]; then
  extra+=(--deny-settings-apply-to-child-scopes)
  if ((${#principal_list[@]})); then extra+=(--deny-settings-excluded-principals "${principal_list[@]}"); fi
  if ((${#action_list[@]})); then extra+=(--deny-settings-excluded-actions "${action_list[@]}"); fi
fi
az stack "$deploy_scope" create "${args[@]}" --name "$stack" --deny-settings-mode "$deny_mode" \
  --action-on-unmanage "$unmanage" --yes "${extra[@]}"
