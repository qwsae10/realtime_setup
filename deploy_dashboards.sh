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

kudu_token() { az account get-access-token --resource https://management.azure.com/ --query accessToken -o tsv; }
kudu_get() {  # kudu_get APP PATH -> file contents on stdout (empty if missing)
    curl -s --fail --max-time 30 -H "Authorization: Bearer $(kudu_token)" \
        "https://$1.scm.azurewebsites.net/api/vfs/site/wwwroot/$2" || true
}
# kudu_put APP LOCAL_FILE NAME: write one file into wwwroot. Unlike
# `az webapp deploy --type static`, this never restarts the site.
kudu_put() {
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 120 -X PUT \
        -H "Authorization: Bearer $(kudu_token)" -H "If-Match: *" \
        --data-binary @"$2" "https://$1.scm.azurewebsites.net/api/vfs/site/wwwroot/$3")"
    [[ "$code" == 201 || "$code" == 204 ]] || die "Upload of $3 to $1 failed (HTTP $code)."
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
    deploy_id="$(date -u +%Y%m%dT%H%M%SZ)-$(git -C "$SCINTPI_ROOT" rev-parse --short HEAD 2>/dev/null || echo local)"
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    printf '%s\n' "$deploy_id" > "$tmp/deploy_id.txt"
    if [[ "$MODE" == code ]]; then
        # Helpers first and finazure.py last, so no restart can see a
        # finazure.py whose imports are missing.
        for f in "${DASHBOARD_FILES[@]}"; do
            [[ "$f" == requirements.txt || "$f" == finazure.py ]] && continue
            echo "  uploading $f"; kudu_put "$WEBAPP_NAME" "$CODE_DIR/$f" "$f"
        done
        echo "  uploading finazure.py"; kudu_put "$WEBAPP_NAME" "$CODE_DIR/finazure.py" finazure.py
        kudu_put "$WEBAPP_NAME" "$tmp/deploy_id.txt" deploy_id.txt
        echo "  restarting ($deploy_id)"
        az webapp restart -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --output none
    else
        # A ZIP deploy replaces wwwroot, so the environment must be rebuilt by Oryx.
        az webapp config appsettings set -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" \
            --settings SCM_DO_BUILD_DURING_DEPLOYMENT=true --output none
        (cd "$CODE_DIR" && zip -q -j "$tmp/dashboard.zip" "${DASHBOARD_FILES[@]}")
        zip -q -j "$tmp/dashboard.zip" "$tmp/deploy_id.txt"
        echo "  uploading ZIP and rebuilding (several minutes)"
        az webapp deploy -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --type zip \
            --src-path "$tmp/dashboard.zip" --track-status true --timeout 1800 --output none
    fi

    if wait_for_deploy "$(app_url)" "$deploy_id" 900; then
        echo "  done in $((SECONDS - start)) s: $(app_url)"
    else
        echo "⚠️  $WEBAPP_NAME is not serving $deploy_id after 15 minutes; check its log stream." >&2
        exit 1
    fi
done
