#!/usr/bin/env bash
# Dry-run by default; apply only from an approved deployment job.
set -euo pipefail
scope=rg subscription='' resource_group='' location=eastus stack='' parameters=''
deny_mode='' apply=false allow_owned_vnet=false skip_branch_guard=false allow_offline_no_origin=false validation=ProviderNoRbac
guard=() extra=() branch_guard=()
usage() {
  echo "Usage: $0 --subscription ID --resource-group RUNNER_RG --stack-name NAME --parameters FILE [--scope rg|sub] [--location REGION] [--allow-owned-vnet] [--approved-supernet CIDR] [--reserved-cidrs-file FILE] [--apply --deny-mode MODE]" >&2
  exit 2
}
while (($#)); do
  case "$1" in
    --apply) apply=true; shift; continue ;;
    --allow-owned-vnet) allow_owned_vnet=true; shift; continue ;;
    --skip-branch-guard) skip_branch_guard=true; shift; continue ;;
    --allow-offline-no-origin) allow_offline_no_origin=true; shift; continue ;;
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
    --approved-supernet|--reserved-cidrs-file) guard+=("$1" "$2") ;;
    *) usage ;;
  esac
  shift 2
done
[[ -n "$subscription" && -n "$resource_group" && -n "$stack" && -f "$parameters" ]] || usage
[[ "$apply" != true || -n "$deny_mode" ]] || { echo '--apply requires an explicit --deny-mode.' >&2; exit 2; }
case "$deny_mode" in ''|none|denyDelete|denyWriteAndDelete) ;; *) usage ;; esac
case "$scope" in
  rg) deploy_scope=group; target=(--resource-group "$resource_group"); template=resources ;;
  sub) deploy_scope=sub; target=(--location "$location"); template=main ;;
  *) usage ;;
esac
if [[ "$scope" == sub || "$allow_owned_vnet" == true ]]; then
  guard+=(--owned-rg-id "/subscriptions/$subscription/resourceGroups/$resource_group")
fi
[[ "$allow_owned_vnet" != true ]] || guard+=(--allow-owned-vnet)
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "$allow_offline_no_origin" != true ]] || branch_guard+=(--allow-offline-no-origin)
if [[ "$apply" == true && "$skip_branch_guard" != true ]]; then
  "${PYTHON_BIN:-python3}" "$(cd "$root/../.." && pwd)/.github/scripts/_guard_branch.py" \
    --entrypoint "$root/$template.bicep" --parameters "$parameters" --apply ${branch_guard[@]+"${branch_guard[@]}"}
fi
bicep="${BICEP_BIN:-$HOME/.azure/bin/bicep}"
"$bicep" lint "$root/$template.bicep"
"$bicep" build-params "$parameters" --stdout >/dev/null
args=(--subscription "$subscription" "${target[@]}" --template-file "$root/$template.bicep" --parameters "$parameters")
[[ "$apply" != true ]] || validation=Provider
# Preserve ARM IDs when Git Bash invokes a native Windows Python.
az deployment "$deploy_scope" what-if "${args[@]}" --validation-level "$validation" --result-format FullResourcePayloads --no-pretty-print --output json |
  MSYS2_ARG_CONV_EXCL="${MSYS2_ARG_CONV_EXCL:+$MSYS2_ARG_CONV_EXCL;}/subscriptions/" \
    "${PYTHON_BIN:-python3}" "$root/scripts/guard_whatif.py" ${guard[@]+"${guard[@]}"}
if [[ "$apply" != true ]]; then
  echo 'Dry run complete; no Azure resources changed.'
  exit 0
fi
[[ "$deny_mode" == none ]] || extra+=(--deny-settings-apply-to-child-scopes)
az stack "$deploy_scope" create "${args[@]}" --name "$stack" --deny-settings-mode "$deny_mode" \
  --action-on-unmanage detachAll --yes ${extra[@]+"${extra[@]}"}
