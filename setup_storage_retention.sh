#!/usr/bin/env bash
# Apply a station's Blob lifecycle (deletion) rule from stations/<id>.env.
#
#   ./setup_storage_retention.sh [--dry-run] utd
#
# Stations with RETENTION_DAYS empty (e.g. jro, the research archive) are
# refused, and there is no "all accounts" default: deletion is always explicit.
# The rule permanently deletes block blobs in the station container after
# RETENTION_DAYS days since last modification, and disables soft delete and
# versioning so expired data does not keep accumulating invisibly.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/station.sh"

DRY_RUN=false
IDS=()
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
        -*) die "Unknown option $arg" ;;
        *) IDS+=("$arg") ;;
    esac
done
[[ ${#IDS[@]} -gt 0 ]] || die "Name one or more station IDs."
command -v python3 >/dev/null || die "python3 is required."
require_az

TARGETS=()
DAYS=()
for id in "${IDS[@]}"; do
    load_station "$id"
    [[ -n "${RETENTION_DAYS:-}" ]] || die "stations/$id.env keeps all data (RETENTION_DAYS empty); refusing to add a deletion rule."
    TARGETS+=("$RESOURCE_GROUP/$STORAGE_ACCOUNT")
    DAYS+=("$RETENTION_DAYS")
    echo "  $id: delete $STORAGE_ACCOUNT/$CONTAINER_NAME blobs older than $RETENTION_DAYS days"
done
CONTAINER_PREFIX="$CONTAINER_NAME/"

if [[ "$DRY_RUN" == true ]]; then
    echo "Dry run complete; Azure was not changed."
    exit 0
fi

temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/scintpi-retention.XXXXXX")"
trap 'rm -rf "$temp_dir"' EXIT

for index in "${!TARGETS[@]}"; do
    target="${TARGETS[$index]}"
    RETENTION_DAYS="${DAYS[$index]}"
    if [[ "$RETENTION_DAYS" == 3 ]]; then RULE_NAME="delete-scintpi-data-after-72-hours"; else RULE_NAME="delete-scintpi-data-after-${RETENTION_DAYS}-days"; fi
    resource_group="${target%%/*}"
    account_name="${target#*/}"
    current_policy="$temp_dir/${account_name}-current.json"
    updated_policy="$temp_dir/${account_name}-updated.json"

    az storage account show \
        --resource-group "$resource_group" \
        --name "$account_name" \
        --output none

    if ! az storage account management-policy show \
        --resource-group "$resource_group" \
        --account-name "$account_name" \
        --query policy \
        --output json >"$current_policy" 2>/dev/null; then
        printf '{"rules":[]}\n' >"$current_policy"
    fi

    python3 - \
        "$current_policy" \
        "$updated_policy" \
        "$RULE_NAME" \
        "$RETENTION_DAYS" \
        "$CONTAINER_PREFIX" <<'PY'
import json
import pathlib
import sys

source_path = pathlib.Path(sys.argv[1])
output_path = pathlib.Path(sys.argv[2])
rule_name = sys.argv[3]
retention_days = int(sys.argv[4])
container_prefix = sys.argv[5]

policy = json.loads(source_path.read_text())
rules = [
    rule
    for rule in policy.get("rules", [])
    if rule.get("name") != rule_name
]
rules.append(
    {
        "enabled": True,
        "name": rule_name,
        "type": "Lifecycle",
        "definition": {
            "actions": {
                "baseBlob": {
                    "delete": {
                        "daysAfterModificationGreaterThan": retention_days
                    }
                }
            },
            "filters": {
                "blobTypes": ["blockBlob"],
                "prefixMatch": [container_prefix],
            },
        },
    }
)
output_path.write_text(json.dumps({"rules": rules}, indent=2) + "\n")
PY

    echo "Configuring ${RETENTION_DAYS}-day retention for $account_name..."
    az storage account blob-service-properties update \
        --resource-group "$resource_group" \
        --account-name "$account_name" \
        --enable-delete-retention false \
        --enable-versioning false \
        --output none

    az storage account management-policy create \
        --resource-group "$resource_group" \
        --account-name "$account_name" \
        --policy "@$updated_policy" \
        --output none
done

echo "Storage retention is configured."
echo "Azure applies lifecycle rules asynchronously; the first cleanup may take up to 24 hours to begin."
