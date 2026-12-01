# Adding a ScintPi station

Each station is one Raspberry Pi with a GNSS receiver, one Azure storage
account and one dashboard web app. All stations share the resource group
`scintpi-rg` and the B1 App Service plan `scintpi-app-plan` (Central US), so
a new station adds a storage account (pennies per month) and nothing else that
is billed per hour until the plan runs out of memory (roughly 4–6 dashboards).

```text
Receiver (USB, /dev/ttyACM0)
    ↓ RT_V7, systemd service scintpi-collector
~/scintpi/RT/log_w<week>_tow<tow>.csv   one file per GPS minute
    ↓ automation.py every minute (newest first, 8 parallel uploads)
Azure Blob  <storage account>/scintpi   (SAS via policy "pi-uploader")
    ↓ read-only Blob mount /mounts/scintpidata
Dash web app  https://scintpi-dash-<id>.azurewebsites.net  (+ /health, email alert)
```

Two computers are involved. **Admin computer** (Isaac's Mac, or Azure Cloud
Shell): holds the Azure login and runs `provision_station.sh`. **Pi**: runs
`pi/install_pi.sh` and never holds Azure owner credentials, only an upload SAS
limited to its own container.

## 1. Describe the station (admin computer)

```bash
cp stations/TEMPLATE.env stations/<id>.env
```

Edit the copy. `<id>` is 3–12 lowercase letters/digits (`jro`, `utd`, `piura`).
Pick a storage account name `scintpistorg<id>` (must be globally unique).
Leave `RETENTION_DAYS` empty to keep every observation, or set a number of days
for a rolling buffer. Commit the file; it contains no secrets.

## 2. Create the Azure side (admin computer)

```bash
az login                      # once
./provision_station.sh <id> --dry-run
./provision_station.sh <id> --email you@example.com
```

This creates the storage account and container, web app and Blob mount, sets
the dashboard settings from the station file, adds the email alert, deploys the
dashboard (first deploy builds Python packages, ~10 minutes), and writes the
Pi's upload credential to `~/.scintpi/<id>-uploader.env` (mode 600). Rerunning
is safe: existing resources are reused, unchanged settings are not rewritten.

## 3. Prepare the Pi

Use Raspberry Pi OS **64-bit** (Bookworm or later) and a strong password.

1. Remote access (recommended): install ZeroTier and join the station network.
   Authorize the new member in ZeroTier Central and note its managed IP.
   ```bash
   curl -s https://install.zerotier.com | sudo bash
   sudo zerotier-cli join <network-id>
   sudo systemctl enable zerotier-one
   ```
2. SSH key login from the admin computer, then disable password SSH if desired:
   ```bash
   ssh-copy-id -i ~/.ssh/<key>.pub pi@<pi-address>
   ```
3. Get the code and the credential onto the Pi:
   ```bash
   # on the Pi
   git clone https://github.com/qwsae10/realtime_setup.git ~/realtime_setup
   # on the admin computer
   scp ~/.scintpi/<id>-uploader.env pi@<pi-address>:~/
   ```
4. Collector binary: until `pi/collector/RT_V7.c` is committed, copy the
   working binary from an existing station (it is ARM64 and self-contained):
   ```bash
   scp pi@<jro-address>:scintpi/RT_V7 pi@<pi-address>:scintpi/RT_V7
   ```

## 4. Install on the Pi

```bash
cd ~/realtime_setup
./pi/install_pi.sh ~/<id>-uploader.env
rm ~/<id>-uploader.env        # the installer keeps a private copy
```

The installer sets the clock to UTC with NTP, creates a Python venv with
`azure-storage-blob`, installs the uploader with a one-minute `flock` cron job
(`~/scintpi/upload_rt.log`, rotated weekly), and runs the collector as the
`scintpi-collector` systemd service. It backs up any existing uploader and
crontab first and does not overwrite an existing `RT_V7` unless asked with
`--rebuild-collector`.

## 5. Verify end to end

```bash
ls -lt ~/scintpi/RT | head -3          # a new file each minute
tail -3 ~/scintpi/upload_rt.log         # "uploaded" counts, no "Failed"
curl -s https://scintpi-dash-<id>.azurewebsites.net/health
```

`/health` should report `"status":"healthy"` and a `latest_data_utc` within a
few minutes of now. Observation times come from the receiver (GPS week/TOW),
not the Pi clock; the dashboard subtracts 18 s for UTC.

## Updating

- Dashboard code: `./deploy_dashboards.sh <id>` (see DASHBOARD_DEPLOYMENT.md).
- Uploader on a Pi: `git pull` in `~/realtime_setup`, rerun `./pi/install_pi.sh`
  with the env file (`~/scintpi/uploader.env` works).
- Reissue a Pi credential: `./provision_station.sh <id> --new-sas`. To revoke all
  outstanding credentials for a station, delete the container's `pi-uploader`
  stored access policy in the portal and rerun provisioning.

## Existing stations

`stations/jro.env` and `stations/utd.env` mirror the live settings verified on
2026-12-01. The JRO Pi predates this installer: it runs `RT_V7` from an
`@reboot` cron entry and `automation.py` with an embedded connection string.
Its uploader logic matches `pi/automation.py`; migrating it to the SAS file and
systemd service is optional. Older collectors (`RT_V5.c`, `RT_V6.c`, the
`realtime_2026` binary) are kept in `pi/legacy/` for reference only.
