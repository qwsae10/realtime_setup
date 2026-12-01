#!/usr/bin/env bash
# Create or update a station's health alert and the shared email action group.
#
#   ./setup_monitoring.sh jro utd                      # reuse existing recipients
#   ./setup_monitoring.sh --email me@example.com --email lab@example.edu --all
#
# The alert fires when App Service's /health probe reports unhealthy (offline,
# or data coverage below the station's threshold) and emails on recovery.
# --email replaces the action group's recipient list with the addresses given.
# Health window/threshold come from stations/<id>.env via provision_station.sh;
# this script never changes them.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/station.sh"

ACTION_GROUP_NAME="scintpi-dashboard-alerts"
ACTION_GROUP_SHORT_NAME="ScintPi"
DRY_RUN=false
EMAILS=()
ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --email) EMAILS+=("$2"); shift ;;
        --dry-run) DRY_RUN=true ;;
        -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done
[[ ${#ARGS[@]} -gt 0 ]] || die "Name station IDs or --all."
# shellcheck disable=SC2207
STATIONS=($(resolve_station_ids "${ARGS[@]}"))
require_az
subscription_id="$(az account show --query id -o tsv)"

load_station "${STATIONS[0]}"
group_rg="$RESOURCE_GROUP"
action_group_id="/subscriptions/$subscription_id/resourceGroups/$group_rg/providers/Microsoft.Insights/actionGroups/$ACTION_GROUP_NAME"

if [[ ${#EMAILS[@]} -gt 0 ]]; then
    echo "Recipients: ${EMAILS[*]}"
    if [[ "$DRY_RUN" == false ]]; then
        actions=()
        n=1
        for e in "${EMAILS[@]}"; do
            actions+=(--action email "ScintPiEmail$n" "$e" usecommonalertschema)
            n=$((n + 1))
        done
        az monitor action-group create -g "$group_rg" -n "$ACTION_GROUP_NAME" \
            --short-name "$ACTION_GROUP_SHORT_NAME" "${actions[@]}" --output none
    fi
elif ! az monitor action-group show -g "$group_rg" -n "$ACTION_GROUP_NAME" --output none 2>/dev/null; then
    die "Action group $ACTION_GROUP_NAME does not exist yet; pass --email ADDRESS."
else
    echo "Recipients (unchanged): $(az monitor action-group show -g "$group_rg" -n "$ACTION_GROUP_NAME" --query 'emailReceivers[].emailAddress' -o tsv | tr '\n' ' ')"
fi

for id in "${STATIONS[@]}"; do
    load_station "$id"
    app_id="/subscriptions/$subscription_id/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.Web/sites/$WEBAPP_NAME"
    window_minutes="$(python3 -c "print(round(float('$HEALTH_WINDOW_HOURS') * 60))")"
    echo "  $id: alert scintpi-health-$WEBAPP_NAME (unhealthy = offline or coverage ≤ $HEALTH_COVERAGE_THRESHOLD over ${window_minutes} min)"
    [[ "$DRY_RUN" == true ]] && continue
    az monitor metrics alert create -g "$RESOURCE_GROUP" -n "scintpi-health-$WEBAPP_NAME" \
        --description "$STATION_NAME dashboard is offline or its observations are stale (coverage at or below $HEALTH_COVERAGE_THRESHOLD over ${window_minutes} minutes)." \
        --scopes "$app_id" --condition "avg HealthCheckStatus < 100" \
        --window-size 15m --evaluation-frequency 5m --severity 1 \
        --action "$action_group_id" --auto-mitigate true --output none
done
[[ "$DRY_RUN" == true ]] && echo "Dry run; Azure unchanged." || echo "Monitoring configured."
