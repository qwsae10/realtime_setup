# Updating ScintPi dashboards

Dashboard source: `website_code/` (`finazure.py`, `replay_display.py`,
`data_files.py`, `requirements.txt`). Station settings: `stations/<id>.env`.

## Fast code deploy (normal case)

```bash
PYTHONPATH=website_code python -m unittest discover -s tests   # or let CI run it
./deploy_dashboards.sh jro            # one station
./deploy_dashboards.sh --all          # every station file
./deploy_dashboards.sh --all --dry-run
```

The script copies the `.py` files into `/home/site/wwwroot` and restarts the
app: no ZIP upload and no server-side `pip install`. It refuses (and says why)
when `requirements.txt` differs from the deployed copy or when the app's
startup command does not `cd /home/site/wwwroot`; run `provision_station.sh`
once for an older app to fix the latter. The restart itself still takes a
couple of minutes while the container unpacks its Python environment and the
dashboard loads the last day of observations.

## Full deploy (dependencies changed, or a new app)

```bash
./deploy_dashboards.sh --full utd
```

Uploads a ZIP and lets App Service rebuild the virtual environment (about
5–10 minutes). This is the only mode that changes an app setting
(`SCM_DO_BUILD_DURING_DEPLOYMENT=true`, required for the rebuild).

Neither mode touches health settings, the startup command, storage mounts or
the Pis. Those come from `stations/<id>.env` through:

```bash
./provision_station.sh <id> --dry-run   # shows what differs from the station file
./provision_station.sh <id>
```

## Health alerts

`/health` returns 503 when the app has no real observation coverage above the
station threshold in its window (JRO: any minute in 15 minutes; UTD: >90% of
24 hours). App Service probes it, and the alert `scintpi-health-<app>` emails
the action group `scintpi-dashboard-alerts` when the probe fails and again on
recovery.

```bash
./setup_monitoring.sh --all                                   # (re)create alerts
./setup_monitoring.sh --email a@x.edu --email b@gmail.com --all   # set recipients
```

## Storage retention

Only stations whose file sets `RETENTION_DAYS` get a deletion rule; the script
refuses others and has no "all accounts" default.

```bash
./setup_storage_retention.sh --dry-run utd
```

## Optional display replay

Replay is disabled by default. Set `DASHBOARD_REPLAY_ENABLED=true` only for a
station that needs a temporary display of its last recorded 24 hours, and set
`DASHBOARD_REPLAY_UNTIL_UTC` to an ISO time no more than 24 hours ahead (for
example `2026-12-02T21:00:00Z`). Replay stays off when the deadline is missing,
invalid or past. The status identifies the archive date. Original measurements
and timestamps remain intact, and `/health` continues to evaluate real
observations. Data less than 15 minutes old automatically bypass replay. Set the
option back to `false` after recovery.

An optional `website_code/replay_archive.csv.gz` startup cache can contain
processed observations with their original timestamps. It is not in the
repository or the deployment.

## Local checks

```bash
PYTHONPATH=website_code python -m unittest discover -s tests -v
for f in *.sh lib/*.sh pi/*.sh; do bash -n "$f"; done
./run_local_historic.sh /path/to/csv/directory     # dashboard at http://127.0.0.1:8050
```
