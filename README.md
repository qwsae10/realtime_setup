# ScintPi realtime dashboards

Raspberry Pi GNSS scintillation stations that upload one-minute S4/TEC files to
Azure, and a station-configurable Dash dashboard per station with satellite sky
maps, S4 time series and satellite profiles (S4, TEC, elevation, azimuth).

| Station | Dashboard | Health |
| --- | --- | --- |
| Jicamarca (`jro`) | https://scintpi-dash-jro.azurewebsites.net | [/health](https://scintpi-dash-jro.azurewebsites.net/health) |
| UT Dallas (`utd`) | https://scintpi-dash-utd.azurewebsites.net | [/health](https://scintpi-dash-utd.azurewebsites.net/health) |

QR codes for posters and slides: [`docs/qr/`](docs/qr/).

## Layout

| Path | Purpose |
| --- | --- |
| `stations/<id>.env` | One file per station: names, Azure resource names, health and retention settings (no secrets) |
| `provision_station.sh` | Admin computer: create/reconcile a station's Azure resources, alert and Pi upload credential |
| `deploy_dashboards.sh` | Admin computer: fast code deploy (`--full` when dependencies change) |
| `setup_monitoring.sh`, `setup_storage_retention.sh` | Alerts and opt-in Blob retention, per station |
| `pi/install_pi.sh`, `pi/automation.py` | On the Pi: collector service, newest-first uploader, clock |
| `website_code/` | Dashboard (`finazure.py`), replay and recent-file selection |
| `pi/legacy/` | Older collectors kept for reference |

- [Add a station / set up a new Pi](SETUP.md)
- [Deploy dashboard changes, alerts, retention, replay](DASHBOARD_DEPLOYMENT.md)

## Preview local observations

```bash
./run_local_historic.sh /path/to/realtime/csv/directory
```

Creates a local Python environment and opens the dashboard at
`http://127.0.0.1:8050`. Stop it with Control-C.

## Checks

```bash
PYTHONPATH=website_code python -m unittest discover -s tests -v
./deploy_dashboards.sh --all --dry-run
```

GitHub Actions runs the tests and shell syntax checks on every push. Publishing
to GitHub does not deploy Azure.
