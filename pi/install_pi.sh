#!/usr/bin/env bash
# Install or update the ScintPi collector and uploader on a Raspberry Pi.
#
#   ./pi/install_pi.sh ~/jro-uploader.env          # first install or update
#   ./pi/install_pi.sh ~/jro-uploader.env --rebuild-collector
#
# Run as the 'pi' user from a checkout of this repository on the Pi.
# The env file comes from ./provision_station.sh (run on the admin computer)
# and holds the station's revocable upload SAS; it is installed with mode 600.
#
# What it does (each step is idempotent):
#   1. installs packages and a private Python venv with azure-storage-blob
#   2. puts the system clock on UTC with NTP (restarts ZeroTier if the clock jumps)
#   3. installs the uploader + env file, a 1-minute cron job and log rotation
#   4. builds RT_V7 from pi/collector/RT_V7.c if no collector binary exists
#   5. runs the collector as a systemd service that restarts on failure
set -Eeuo pipefail
trap 'echo "❌ Stopped on line $LINENO: $BASH_COMMAND" >&2' ERR

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCINTPI_DIR="${SCINTPI_DIR:-$HOME/scintpi}"
ENV_SRC="${1:-}"
REBUILD=false
[[ "${2:-}" == "--rebuild-collector" ]] && REBUILD=true
[[ -f "$ENV_SRC" ]] || { sed -n '2,16p' "$0"; exit 2; }
[[ "$(uname -m)" == aarch64 ]] || { echo "❌ Expected a 64-bit Raspberry Pi OS (aarch64)." >&2; exit 1; }
[[ "$(id -u)" -ne 0 ]] || { echo "❌ Run as the pi user, not root; sudo is used where needed." >&2; exit 1; }
grep -q '^AZURE_BLOB_CONTAINER_URL=https://' "$ENV_SRC" || grep -q '^AZURE_CONNECTION_STRING=' "$ENV_SRC" \
    || { echo "❌ $ENV_SRC has no AZURE_BLOB_CONTAINER_URL." >&2; exit 1; }

echo "📦 1/5 Packages and Python environment"
sudo apt-get update -qq
sudo apt-get install -y -qq build-essential python3-venv cron logrotate systemd-timesyncd >/dev/null
mkdir -p "$SCINTPI_DIR/RT"
[[ -x "$SCINTPI_DIR/venv/bin/python" ]] || python3 -m venv "$SCINTPI_DIR/venv"
"$SCINTPI_DIR/venv/bin/pip" install -q --upgrade "azure-storage-blob>=12.19,<13"
sudo usermod -aG dialout "$USER"

echo "🕐 2/5 Clock: UTC + NTP"
before=$(date +%s)
sudo timedatectl set-timezone UTC
sudo timedatectl set-ntp true
for _ in $(seq 1 30); do
    [[ "$(timedatectl show -p NTPSynchronized --value)" == yes ]] && break
    sleep 2
done
jump=$(( $(date +%s) - before ))
if (( jump > 600 || jump < -600 )) && systemctl is-active -q zerotier-one 2>/dev/null; then
    # ZeroTier keeps wall-clock timestamps; a large step stalls its keepalives.
    echo "   clock moved ${jump}s; restarting ZeroTier"
    sudo systemctl restart zerotier-one
fi
sudo systemctl restart cron
timedatectl | sed -n '1,6p'

echo "⬆️  3/5 Uploader"
if [[ -f "$SCINTPI_DIR/automation.py" ]] && ! cmp -s "$REPO_DIR/pi/automation.py" "$SCINTPI_DIR/automation.py"; then
    cp -p "$SCINTPI_DIR/automation.py" "$SCINTPI_DIR/automation.py.bak-$(date +%Y%m%d%H%M)"
    chmod 600 "$SCINTPI_DIR"/automation.py.bak-*
fi
install -m 644 "$REPO_DIR/pi/automation.py" "$SCINTPI_DIR/automation.py"
install -m 600 "$ENV_SRC" "$SCINTPI_DIR/uploader.env"
upload_line="* * * * * /usr/bin/flock -n /tmp/scintpi_upload.lock $SCINTPI_DIR/venv/bin/python $SCINTPI_DIR/automation.py >> $SCINTPI_DIR/upload_rt.log 2>&1"
crontab -l 2>/dev/null > "$SCINTPI_DIR/crontab.bak-$(date +%Y%m%d%H%M)" || true
{ crontab -l 2>/dev/null | grep -v -E 'automation\.py|RT_V[0-9]|realtime_2026' || true; echo "$upload_line"; } | crontab -
printf '%s {\n    weekly\n    rotate 8\n    compress\n    missingok\n    notifempty\n    copytruncate\n    su %s %s\n}\n' \
    "$SCINTPI_DIR/upload_rt.log" "$USER" "$(id -gn)" | sudo tee /etc/logrotate.d/scintpi-upload >/dev/null

echo "📡 4/5 Collector"
if [[ ! -x "$SCINTPI_DIR/RT_V7" || "$REBUILD" == true ]]; then
    if [[ -f "$REPO_DIR/pi/collector/RT_V7.c" ]]; then
        [[ -x "$SCINTPI_DIR/RT_V7" ]] && cp -p "$SCINTPI_DIR/RT_V7" "$SCINTPI_DIR/RT_V7.bak-$(date +%Y%m%d%H%M)"
        gcc -O2 -o "$SCINTPI_DIR/RT_V7" "$REPO_DIR/pi/collector/RT_V7.c" -lm
    else
        echo "❌ No collector binary at $SCINTPI_DIR/RT_V7 and no pi/collector/RT_V7.c in the repo." >&2
        echo "   Copy RT_V7 from a working station (scp pi@<station>:scintpi/RT_V7 $SCINTPI_DIR/) and rerun." >&2
        exit 1
    fi
fi
sudo tee /etc/systemd/system/scintpi-collector.service >/dev/null <<EOF
[Unit]
Description=ScintPi RT collector (writes minute CSVs to $SCINTPI_DIR/RT)
After=time-sync.target
Wants=time-sync.target

[Service]
User=$USER
WorkingDirectory=$SCINTPI_DIR
ExecStartPre=/bin/sh -c 'until [ -e /dev/ttyACM0 ]; do sleep 5; done'
ExecStart=$SCINTPI_DIR/RT_V7
Restart=always
RestartSec=30
StandardOutput=append:$SCINTPI_DIR/collector.log
StandardError=append:$SCINTPI_DIR/collector.log

[Install]
WantedBy=multi-user.target
EOF
pkill -x RT_V7 2>/dev/null || true
sudo systemctl daemon-reload
sudo systemctl enable --now scintpi-collector.service

echo "🔎 5/5 Check"
sleep 5
systemctl --no-pager --lines=3 status scintpi-collector.service | sed -n '1,4p'
echo "Minute files appear in $SCINTPI_DIR/RT about 60 s after the receiver locks."
echo "Upload log: tail -f $SCINTPI_DIR/upload_rt.log   (first cron run within a minute)"
echo "✅ Install complete."
