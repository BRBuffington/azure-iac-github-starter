#!/usr/bin/env bash
# Regenerate deterministic, secret-free Bicep snapshot baselines.
set -euo pipefail

check=false
case "${1:-}" in
  --check) check=true; shift ;;
esac
if (($# > 1)); then
  echo "Usage: $0 [--check] [<stamp-root>]" >&2
  exit 2
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if (($# == 1)); then
  stamp_roots=("$(cd "$1" && pwd)")
else
  shopt -s nullglob
  stamp_roots=(
    "$repo_root"/examples/bicep-ai-spoke-network
    "$repo_root"/examples/bicep-ai-shared-services
    "$repo_root"/examples/bicep-ai-foundry-hub
    "$repo_root"/examples/bicep-ai-workload-stamp
    "$repo_root"/examples/bicep-aca-app-release
    "$repo_root"/examples/bicep-github-runners
  )
fi

bicep="${BICEP_BIN:-}"
if [[ -z "$bicep" ]]; then
  if [[ -x "$HOME/.azure/bin/bicep" ]]; then bicep="$HOME/.azure/bin/bicep"; else bicep="$(command -v bicep || true)"; fi
fi
if [[ -z "$bicep" ]]; then
  echo "Bicep CLI not found; set BICEP_BIN or install Bicep." >&2
  exit 1
fi
if [[ "$bicep" != /* && "$bicep" != *:*\\* ]]; then bicep="$(command -v "$bicep")"; fi
[[ -x "$bicep" ]] || { echo "Bicep CLI is not executable: $bicep" >&2; exit 1; }

auto_metadata() {
  local name=$1 stamp=$2
  case "$stamp:$name" in
    bicep-ai-spoke-network:portfolio-eus-dev) echo 'eastus rg-coe-network-dev-eus 101' ;;
    bicep-ai-spoke-network:portfolio-eus-uat) echo 'eastus rg-coe-network-uat-eus 102' ;;
    bicep-ai-spoke-network:portfolio-eus-prd) echo 'eastus rg-coe-network-prd-eus 103' ;;
    bicep-ai-spoke-network:workload-ipam-eus-dev) echo 'eastus rg-coe-cred-net-dev-eus 101' ;;
    bicep-ai-shared-services:platform-eus2-prd) echo 'eastus2 rg-coe-ai-platform-prd-eus2 103' ;;
    bicep-ai-shared-services:platform-eus-dev) echo 'eastus rg-coe-ai-platform-dev-eus 101' ;;
    bicep-ai-shared-services:platform-eus2-dev) echo 'eastus2 rg-coe-ai-platform-dev-eus2 101' ;;
    bicep-ai-foundry-hub:hub01-eus2-prd) echo 'eastus2 rg-coe-ai-hub01-prd-eus2 103' ;;
    bicep-ai-foundry-hub:hub01-eus-dev) echo 'eastus rg-coe-ai-hub01-dev-eus 101' ;;
    bicep-ai-foundry-hub:hub01-eus2-dev) echo 'eastus2 rg-coe-ai-hub01-dev-eus2 101' ;;
    bicep-ai-foundry-hub:gw01-eus2-prd) echo 'eastus2 rg-coe-ai-gw01-prd-eus2 103' ;;
    bicep-ai-workload-stamp:cred-eus2-prd) echo 'eastus2 rg-coe-credentialing-prd-eus2 103' ;;
    bicep-ai-workload-stamp:cred-eus-dev) echo 'eastus rg-coe-credentialing-dev-eus 101' ;;
    bicep-ai-workload-stamp:cred-eus2-dev) echo 'eastus2 rg-coe-credentialing-dev-eus2 101' ;;
    bicep-ai-workload-stamp:msgpt-horizondb-eus-dev) echo 'eastus rg-coe-msgpt-dev-eus 101' ;;
    bicep-aca-app-release:msgpt-app-eus-dev) echo 'eastus rg-coe-msgpt-dev-eus 101' ;;
    bicep-aca-app-release:msgpt-pilot-eus-dev) echo 'eastus rg-coe-msgpt-dev-eus 101' ;;
    bicep-github-runners:runners-apn-eus-prd) echo 'eastus rg-coe-runners-prd-eus 103' ;;
    bicep-github-runners:runners-aca-eus-dev) echo 'eastus rg-coe-runners-dev-eus 101' ;;
    *) return 1 ;;
  esac
}

tmp_root="$(mktemp -d)"
trap 'rm -rf "$tmp_root"' EXIT
mkdir -p "$tmp_root/home" "$tmp_root/azure"
failed=0 count=0
for stamp in "${stamp_roots[@]}"; do
  [[ -d "$stamp/tests" ]] || { echo "Not a Bicep stamp root: $stamp" >&2; exit 2; }
  stamp_name="$(basename "$stamp")"
  for tracked in "$stamp"/tests/*.snapshot.json; do
    [[ -e "$tracked" ]] || continue
    name="$(basename "$tracked" .snapshot.json)"
    params="$stamp/configs/$name.bicepparam"
    [[ -f "$params" ]] || { echo "Missing parameters for $tracked" >&2; exit 1; }
    if ! metadata="$(auto_metadata "$name" "$stamp_name")"; then
      echo "No deterministic metadata registered for $stamp_name/$name" >&2
      exit 1
    fi
    read -r location resource_group subscription_suffix <<<"$metadata"
    work="$tmp_root/$stamp_name-$count"
    cp -R "$stamp" "$work"
    generated="$work/configs/$name.snapshot.json"
    if [[ "$check" == true ]]; then
      cp "$tracked" "$generated"
      if ! env -i \
        "PATH=$PATH" \
        "HOME=$tmp_root/home" \
        "USERPROFILE=$tmp_root/home" \
        "AZURE_CONFIG_DIR=$tmp_root/azure" \
        "$bicep" snapshot "$work/configs/$name.bicepparam" \
        --mode Validate --deployment-name "$name" \
        --subscription-id "00000000-0000-0000-0000-000000000$subscription_suffix" \
        --resource-group "$resource_group" --location "$location" \
        --tenant-id 00000000-0000-0000-0000-000000000001; then
        failed=1
      fi
    else
      env -i \
        "PATH=$PATH" \
        "HOME=$tmp_root/home" \
        "USERPROFILE=$tmp_root/home" \
        "AZURE_CONFIG_DIR=$tmp_root/azure" \
        "$bicep" snapshot "$work/configs/$name.bicepparam" \
        --mode Overwrite --deployment-name "$name" \
        --subscription-id "00000000-0000-0000-0000-000000000$subscription_suffix" \
        --resource-group "$resource_group" --location "$location" \
        --tenant-id 00000000-0000-0000-0000-000000000001
      [[ -f "$generated" ]] || { echo "Bicep did not generate $generated" >&2; exit 1; }
      cp "$generated" "$tracked"
    fi
    count=$((count + 1))
  done
done
if ((count == 0)); then
  echo 'No tracked Bicep snapshots found.' >&2
  exit 1
fi
exit "$failed"