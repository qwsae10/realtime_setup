# Shared helpers for ScintPi admin scripts. Source this file; do not run it.
# shellcheck shell=bash

SCINTPI_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
STATIONS_DIR="$SCINTPI_ROOT/stations"
CODE_DIR="$SCINTPI_ROOT/website_code"

MOUNT_NAME="ScintPiDataMount"
MOUNT_PATH="/mounts/scintpidata"
# The leading cd makes gunicorn import the loose files in wwwroot, so a
# code-only deploy takes effect without rebuilding the Python environment.
STARTUP_COMMAND="cd /home/site/wwwroot && gunicorn --bind=0.0.0.0:8000 --timeout 1800 --access-logfile - --error-logfile - finazure:server"
# Files shipped by every deploy. Keep in sync with website_code imports.
DASHBOARD_FILES=(finazure.py replay_display.py data_files.py selection.py requirements.txt)

die() { echo "❌ $*" >&2; exit 1; }

list_station_ids() {
    local f
    for f in "$STATIONS_DIR"/*.env; do
        f="$(basename "$f" .env)"
        [[ "$f" == TEMPLATE ]] || printf '%s\n' "$f"
    done
}

# load_station ID: source stations/ID.env into the current shell and validate it.
load_station() {
    local id="$1" file="$STATIONS_DIR/$1.env" var
    [[ "$id" =~ ^[a-z0-9]{3,12}$ ]] || die "Station ID '$id' must be 3-12 lowercase letters or digits."
    [[ -f "$file" ]] || die "No station file $file. Copy stations/TEMPLATE.env to create it."
    unset STATION_ID STATION_NAME STATION_LOCATION STATION_TIMEZONE RESOURCE_GROUP \
        AZURE_LOCATION APP_SERVICE_PLAN WEBAPP_NAME STORAGE_ACCOUNT CONTAINER_NAME \
        PYTHON_VERSION HEALTH_WINDOW_HOURS HEALTH_COVERAGE_THRESHOLD RETENTION_DAYS
    # shellcheck source=/dev/null
    source "$file"
    for var in STATION_ID STATION_NAME STATION_LOCATION STATION_TIMEZONE RESOURCE_GROUP \
        AZURE_LOCATION APP_SERVICE_PLAN WEBAPP_NAME STORAGE_ACCOUNT CONTAINER_NAME \
        PYTHON_VERSION HEALTH_WINDOW_HOURS HEALTH_COVERAGE_THRESHOLD; do
        [[ -n "${!var:-}" ]] || die "$file is missing $var."
    done
    [[ "$STATION_ID" == "$id" ]] || die "$file sets STATION_ID=$STATION_ID; expected $id."
    [[ "$STORAGE_ACCOUNT" =~ ^[a-z0-9]{3,24}$ ]] || die "STORAGE_ACCOUNT must be 3-24 lowercase letters/digits."
    [[ -z "${RETENTION_DAYS:-}" || "$RETENTION_DAYS" =~ ^[1-9][0-9]*$ ]] \
        || die "RETENTION_DAYS must be empty or a positive whole number."
}

require_az() {
    command -v az >/dev/null 2>&1 || die "Azure CLI (az) is required."
    az account show --output none 2>/dev/null || die "Azure login required. Run: az login"
}

# Resolve script arguments into station IDs: explicit IDs, or --all.
resolve_station_ids() {
    if [[ "$#" -eq 1 && "$1" == "--all" ]]; then
        list_station_ids
    else
        printf '%s\n' "$@"
    fi
}

app_url() { printf 'https://%s.azurewebsites.net' "$WEBAPP_NAME"; }

# wait_for_deploy URL DEPLOY_ID SECONDS: poll /health until the new container
# reports DEPLOY_ID (the old one keeps answering while the new one starts).
wait_for_deploy() {
    local url="$1/health" id="$2" limit="$3" start=$SECONDS body
    while (( SECONDS - start < limit )); do
        body="$(curl -s --max-time 20 "$url" || true)"
        if [[ "$body" == *"\"deploy_id\":\"$id\""* ]]; then
            echo "  new code serving after $((SECONDS - start)) s: $body"
            return 0
        fi
        sleep 10
    done
    return 1
}

# wait_for_health URL SECONDS: poll /health until it answers with JSON.
# Returns 0 when the app is serving (healthy or not), 1 on timeout.
wait_for_health() {
    local url="$1/health" limit="$2" start=$SECONDS body
    while (( SECONDS - start < limit )); do
        body="$(curl -s --max-time 20 "$url" || true)"
        if [[ "$body" == *'"status"'* ]]; then
            echo "  /health answered after $((SECONDS - start)) s: $body"
            return 0
        fi
        sleep 10
    done
    return 1
}
