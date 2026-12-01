#!/usr/bin/env bash
# Create or reconcile one station's Azure resources from stations/<id>.env.
# Run on the admin computer (Mac or Azure Cloud Shell), never on the Pi.
#
#   ./provision_station.sh newsite --email you@example.com    # new station
#   ./provision_station.sh jro --dry-run                       # show what differs
#   ./provision_station.sh jro --new-sas                        # reissue Pi upload file
#
# Creates if missing: resource group, storage account + container, App Service
# plan, web app, Blob mount. Sets the station's app settings and site config
# (startup command, /health probe, TLS). Applies retention only if the station
# file sets RETENTION_DAYS. Writes ~/.scintpi/<id>-uploader.env (mode 600) with
# a container SAS bound to the revocable stored access policy "pi-uploader";
# copy that file to the Pi for pi/install_pi.sh. New web apps get a full deploy.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/station.sh"

ID=""
DRY_RUN=false
YES=false
NEW_SAS=false
EMAILS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true ;;
        --yes) YES=true ;;
        --new-sas) NEW_SAS=true ;;
        --email) EMAILS+=(--email "$2"); shift ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        -*) die "Unknown option $1" ;;
        *) ID="$1" ;;
    esac
    shift
done
[[ -n "$ID" ]] || die "Usage: ./provision_station.sh <station-id> [--email ADDRESS] [--dry-run]"
load_station "$ID"
require_az

SAS_POLICY="pi-uploader"
SAS_YEARS=2
UPLOADER_ENV="$HOME/.scintpi/$ID-uploader.env"
run() { if [[ "$DRY_RUN" == true ]]; then echo "  would run: az ${*:1:4} ..."; else az "$@"; fi; }
exists() { az "$@" --output none >/dev/null 2>&1; }

echo "Subscription: $(az account show --query '[name,id]' -o tsv | tr '\n' ' ')"
echo "Station $ID: $STATION_NAME → $WEBAPP_NAME, $STORAGE_ACCOUNT/$CONTAINER_NAME ($RESOURCE_GROUP, $AZURE_LOCATION)"
if [[ "$DRY_RUN" == false && "$YES" == false ]]; then
    read -r -p "Proceed in this subscription? [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || exit 0
fi

# --- Resource group and storage -------------------------------------------------
exists group show -n "$RESOURCE_GROUP" || run group create -n "$RESOURCE_GROUP" -l "$AZURE_LOCATION" --output none
if exists storage account show -g "$RESOURCE_GROUP" -n "$STORAGE_ACCOUNT"; then
    echo "✔ storage account $STORAGE_ACCOUNT exists"
else
    [[ "$(az storage account check-name -n "$STORAGE_ACCOUNT" --query nameAvailable -o tsv)" == true ]] \
        || die "Storage name $STORAGE_ACCOUNT is taken elsewhere; pick another in stations/$ID.env."
    echo "＋ creating storage account $STORAGE_ACCOUNT"
    run storage account create -g "$RESOURCE_GROUP" -n "$STORAGE_ACCOUNT" -l "$AZURE_LOCATION" \
        --sku Standard_LRS --kind StorageV2 --https-only true --min-tls-version TLS1_2 \
        --allow-blob-public-access false --output none
fi
if [[ "$DRY_RUN" == false ]]; then
    KEY="$(az storage account keys list -g "$RESOURCE_GROUP" -n "$STORAGE_ACCOUNT" --query '[0].value' -o tsv)"
    az storage container create -n "$CONTAINER_NAME" --account-name "$STORAGE_ACCOUNT" \
        --account-key "$KEY" --output none
fi

if [[ -n "${RETENTION_DAYS:-}" ]]; then
    "$SCINTPI_ROOT/setup_storage_retention.sh" $([[ "$DRY_RUN" == true ]] && echo --dry-run) "$ID"
else
    echo "✔ no retention rule: all observations are kept; 7-day soft delete protects them"
    run storage account blob-service-properties update -g "$RESOURCE_GROUP" -n "$STORAGE_ACCOUNT" \
        --enable-delete-retention true --delete-retention-days 7 \
        --enable-container-delete-retention true --container-delete-retention-days 7 --output none
    if az storage account management-policy show -g "$RESOURCE_GROUP" --account-name "$STORAGE_ACCOUNT" --output none 2>/dev/null; then
        echo "⚠️  $STORAGE_ACCOUNT has a lifecycle policy even though stations/$ID.env keeps all data. Review it in the portal; this script does not delete policies."
    fi
fi

# --- App Service ------------------------------------------------------------------
NEW_APP=false
exists appservice plan show -g "$RESOURCE_GROUP" -n "$APP_SERVICE_PLAN" \
    || run appservice plan create -g "$RESOURCE_GROUP" -n "$APP_SERVICE_PLAN" --sku B1 --is-linux -l "$AZURE_LOCATION" --output none
if exists webapp show -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME"; then
    echo "✔ web app $WEBAPP_NAME exists"
else
    echo "＋ creating web app $WEBAPP_NAME"
    NEW_APP=true
    run webapp create -g "$RESOURCE_GROUP" -p "$APP_SERVICE_PLAN" -n "$WEBAPP_NAME" \
        --runtime "PYTHON:$PYTHON_VERSION" --https-only true --output none
fi

if [[ "$DRY_RUN" == false ]]; then
    mount_args=(-g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --custom-id "$MOUNT_NAME" --storage-type AzureBlob
        --share-name "$CONTAINER_NAME" --account-name "$STORAGE_ACCOUNT" --access-key "$KEY"
        --mount-path "$MOUNT_PATH" --output none)
    if [[ "$(az webapp config storage-account list -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --query "[?name=='$MOUNT_NAME'] | length(@)" -o tsv)" == 0 ]]; then
        az webapp config storage-account add "${mount_args[@]}"
    else
        echo "✔ Blob mount $MOUNT_NAME exists (left unchanged)"
    fi
fi

# App settings: compare first so an unchanged station is not restarted.
desired=(
    "DATA_MOUNT_PATH=$MOUNT_PATH"
    "STATION_NAME=$STATION_NAME"
    "STATION_LOCATION=$STATION_LOCATION"
    "STATION_TIMEZONE=$STATION_TIMEZONE"
    "HEALTH_WINDOW_HOURS=$HEALTH_WINDOW_HOURS"
    "HEALTH_COVERAGE_THRESHOLD=$HEALTH_COVERAGE_THRESHOLD"
    "WEBSITE_HEALTHCHECK_MAXPINGFAILURES=10"
    "WEBSITES_CONTAINER_START_TIME_LIMIT=1800"
    "WEBSITES_PORT=8000"
)
[[ "$NEW_APP" == true ]] && desired+=("SCM_DO_BUILD_DURING_DEPLOYMENT=true")
current="$(az webapp config appsettings list -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --query "[].join('=', [name, value])" -o tsv 2>/dev/null || true)"
changes=()
for kv in "${desired[@]}"; do
    grep -qxF -- "$kv" <<<"$current" || changes+=("$kv")
done
if [[ ${#changes[@]} -gt 0 ]]; then
    printf '  setting %s\n' "${changes[@]%%=*}"
    run webapp config appsettings set -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --settings "${changes[@]}" --output none
else
    echo "✔ app settings match stations/$ID.env"
fi

cfg="$(az webapp config show -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" \
    --query "[appCommandLine, healthCheckPath, to_string(alwaysOn), minTlsVersion, to_string(http20Enabled), ftpsState]" -o tsv 2>/dev/null | tr '\n' '|' || true)"
want="$STARTUP_COMMAND|/health|true|1.2|true|Disabled|"
if [[ "$cfg" != "$want" ]]; then
    echo "  updating site config (startup, /health probe, Always On, TLS 1.2, HTTP/2, FTPS off)"
    run webapp config set -g "$RESOURCE_GROUP" -n "$WEBAPP_NAME" --startup-file "$STARTUP_COMMAND" \
        --generic-configurations '{"healthCheckPath":"/health"}' --always-on true \
        --min-tls-version 1.2 --http20-enabled true --ftps-state Disabled --output none
else
    echo "✔ site config matches"
fi

# --- Pi upload credential --------------------------------------------------------
if [[ "$DRY_RUN" == false ]]; then
    if ! az storage container policy show -c "$CONTAINER_NAME" -n "$SAS_POLICY" \
            --account-name "$STORAGE_ACCOUNT" --account-key "$KEY" --output none 2>/dev/null; then
        expiry="$(python3 -c "import datetime as d; print((d.datetime.utcnow()+d.timedelta(days=365*$SAS_YEARS)).strftime('%Y-%m-%dT%H:%MZ'))")"
        echo "＋ stored access policy $SAS_POLICY (read/create/write, expires $expiry)"
        az storage container policy create -c "$CONTAINER_NAME" -n "$SAS_POLICY" --permissions rcw \
            --expiry "$expiry" --account-name "$STORAGE_ACCOUNT" --account-key "$KEY" --output none
    fi
    if [[ ! -f "$UPLOADER_ENV" || "$NEW_SAS" == true ]]; then
        sas="$(az storage container generate-sas -n "$CONTAINER_NAME" --policy-name "$SAS_POLICY" \
            --https-only --account-name "$STORAGE_ACCOUNT" --account-key "$KEY" -o tsv)"
        mkdir -p "$(dirname "$UPLOADER_ENV")"
        ( umask 077
          printf '# %s upload credential (SAS via policy %s). Keep private.\nAZURE_BLOB_CONTAINER_URL=https://%s.blob.core.windows.net/%s?%s\nLOCAL_FOLDER=/home/pi/scintpi/RT\n' \
              "$ID" "$SAS_POLICY" "$STORAGE_ACCOUNT" "$CONTAINER_NAME" "$sas" > "$UPLOADER_ENV" )
        unset sas
        echo "＋ wrote $UPLOADER_ENV (copy to the Pi; revoke by deleting policy $SAS_POLICY)"
    else
        echo "✔ $UPLOADER_ENV exists (use --new-sas to reissue)"
    fi
    unset KEY
fi

# --- Monitoring and first deploy ---------------------------------------------------
"$SCINTPI_ROOT/setup_monitoring.sh" $([[ "$DRY_RUN" == true ]] && echo --dry-run) "${EMAILS[@]+"${EMAILS[@]}"}" "$ID"
if [[ "$NEW_APP" == true && "$DRY_RUN" == false ]]; then
    "$SCINTPI_ROOT/deploy_dashboards.sh" --full "$ID"
fi
echo "Done: $(app_url)  (health: $(app_url)/health)"
