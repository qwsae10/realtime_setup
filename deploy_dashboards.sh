#!/usr/bin/env bash
# Deploy dashboard code to one or more stations.
#
#   ./deploy_dashboards.sh jro                # fast: copy changed .py files, restart
#   ./deploy_dashboards.sh --full utd         # rebuild Python environment (requirements changed)
#   ./deploy_dashboards.sh --all --dry-run
#
# Code-only deploys copy website_code/*.py into /home/site/wwwroot and restart
# the app; no Oryx build runs. --full uploads a ZIP and lets App Service rebuild
# the virtual environment, which takes several minutes. Neither mode changes the
# station's health settings or startup command; provision_station.sh owns those.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/station.sh"

MODE=code
DRY_RUN=false
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --full) MODE=full ;;
        --dry-run) DRY_RUN=true ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) ARGS+=("$arg") ;;
    esac
done
[[ ${#ARGS[@]} -gt 0 ]] || die "Name station IDs (e.g. jro utd) or --all."
# shellcheck disable=SC2207  # station IDs are validated [a-z0-9] tokens
STATIONS=($(resolve_station_ids "${ARGS[@]}"))  # macOS bash 3.2 has no mapfile

for f in "${DASHBOARD_FILES[@]}"; do
    [[ -f "$CODE_DIR/$f" ]] || die "Missing $CODE_DIR/$f"
done
require_az

kudu_get() {  # kudu_get APP PATH -> file contents on stdout (empty if missing)
    local token
    token="$(az account get-access-token --resource https://management.azure.com/ --query accessToken -o tsv)"
    curl -s --fail --max-time 30 -H "Authorization: Bearer $token" \
        "https://$1.scm.azurewebsites.net/api/vfs/site/wwwroot/$2" || true
}

for id in "${STATIONS[@]}"; do
    load_station "$id"
    echo "== $id → $WEBAPP_NAME ($MODE deploy)"
    az webapp show -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --query state -o tsv >/dev/null \
        || die "$WEBAPP_NAME not found; run ./provision_station.sh $id first."

    if [[ "$MODE" == code ]]; then
        startup="$(az webapp config show -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --query appCommandLine -o tsv)"
        if [[ "$startup" != "cd /home/site/wwwroot && "* ]]; then
            die "$WEBAPP_NAME startup does not cd into wwwroot, so loose files are ignored. Run ./provision_station.sh $id once, then retry (or use --full)."
        fi
        deployed_reqs="$(kudu_get "$WEBAPP_NAME" requirements.txt)"
        if [[ "$deployed_reqs" != "$(cat "$CODE_DIR/requirements.txt")" ]]; then
            die "requirements.txt differs from the deployed copy; use --full to rebuild the environment."
        fi
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo "  dry run: would deploy ${DASHBOARD_FILES[*]}"
        continue
    fi

    start=$SECONDS
    if [[ "$MODE" == code ]]; then
        for f in "${DASHBOARD_FILES[@]}"; do
            [[ "$f" == requirements.txt ]] && continue
            echo "  uploading $f"
            az webapp deploy -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --type static \
                --src-path "$CODE_DIR/$f" --target-path "/home/site/wwwroot/$f" \
                --restart false --output none
        done
        echo "  restarting"
        az webapp restart -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --output none
        sleep 45  # let the old container stop so the health poll sees the new one
    else
        # A ZIP deploy replaces wwwroot, so the environment must be rebuilt by Oryx.
        az webapp config appsettings set -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" \
            --settings SCM_DO_BUILD_DURING_DEPLOYMENT=true --output none
        tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
        (cd "$CODE_DIR" && zip -q -j "$tmp/dashboard.zip" "${DASHBOARD_FILES[@]}")
        echo "  uploading ZIP and rebuilding (several minutes)"
        az webapp deploy -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --type zip \
            --src-path "$tmp/dashboard.zip" --track-status true --timeout 1800 --output none
    fi

    if wait_for_health "$(app_url)" 900; then
        echo "  done in $((SECONDS - start)) s: $(app_url)"
    else
        echo "⚠️  $WEBAPP_NAME did not answer /health within 15 minutes; check its log stream." >&2
        exit 1
    fi
done
