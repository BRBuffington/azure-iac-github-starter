#!/usr/bin/env bash
# Preview an app release or guard an existing what-if result. Never applies.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
guard=("${PYTHON_BIN:-python3}" "$root/scripts/guard_whatif.py")
subscription= rg= parameters= input=

usage() {
  echo "Usage: $0 [--input WHATIF_JSON | --subscription ID --resource-group RG --parameters FILE] [--fail-on-drift]" >&2
  exit "${1:-2}"
}

while (($#)); do
  case "$1" in
    -h|--help) usage 0 ;;
    --fail-on-delete|--fail-on-drift) guard+=("$1"); shift; continue ;;
  esac
  [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || usage
  case "$1" in
    --input) input=$2 ;;
    --subscription) subscription=$2 ;;
    --resource-group) rg=$2 ;;
    --parameters) parameters=$2 ;;
    *) usage ;;
  esac
  shift 2
done

if [[ -z "$subscription$rg$parameters" ]]; then
  if [[ -n "$input" ]]; then guard+=(--input "$input"); fi
  exec "${guard[@]}"
fi

[[ -z "$input" && -n "$subscription" && -n "$rg" && -f "$parameters" ]] || usage
# Git Bash must pass the ARM ID to Python without converting it to a Windows path.
az deployment group what-if --subscription "$subscription" --resource-group "$rg" \
  --parameters "$parameters" --result-format FullResourcePayloads --no-pretty-print --output json |
  MSYS2_ARG_CONV_EXCL=/subscriptions/ "${guard[@]}" --owned-rg-id "/subscriptions/${subscription}/resourceGroups/${rg}"
