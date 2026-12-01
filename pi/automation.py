import os
import sys
import time
import hashlib
from concurrent.futures import ThreadPoolExecutor, as_completed
from azure.storage.blob import BlobServiceClient, ContainerClient, ContentSettings
from azure.core.exceptions import ResourceNotFoundError

# ScintPi station uploader, revised 2026-12-01 (installed at JRO as
# /home/pi/scintpi/automation.py).
# Credentials live in a private env file (default /home/pi/scintpi/uploader.env,
# mode 600), not in this code. Preferred: AZURE_BLOB_CONTAINER_URL, a container
# URL with a SAS tied to a revocable stored access policy (provision_station.sh
# writes it). Fallback: AZURE_CONNECTION_STRING (account key).
# - Newest files first, so the dashboard receives current minutes before the backlog.
# - Re-lists the queue after every batch so newly written minutes keep priority.
# - Parallel uploads; a file is deleted locally only after a confirmed upload
#   or a remote blob with an identical MD5.
# - Skips files modified in the last MIN_AGE_S seconds (still being written).

MIN_AGE_S = 20
BATCH = 240
WORKERS = 8


def compute_local_md5(file_path):
    hash_md5 = hashlib.md5()
    with open(file_path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            hash_md5.update(chunk)
    return hash_md5.digest()


def _ready_files(source_folder):
    now = time.time()
    out = []
    for f in os.listdir(source_folder):
        p = os.path.join(source_folder, f)
        try:
            st = os.stat(p)
        except FileNotFoundError:
            continue
        age = now - st.st_mtime
        if os.path.isfile(p) and not (0 <= age < MIN_AGE_S):  # future mtimes (clock fixes) are uploaded
            out.append(f)
    out.sort(reverse=True)  # log_wWWWW_towTTTTTTTTTT.csv: newest first
    return out


def _sync_one(container, source_folder, filename):
    local_path = os.path.join(source_folder, filename)
    try:
        local_md5 = compute_local_md5(local_path)
    except FileNotFoundError:
        return "gone"
    blob = container.get_blob_client(filename)
    try:
        remote_md5 = blob.get_blob_properties().content_settings.content_md5
        if remote_md5 is not None and bytes(remote_md5) == local_md5:
            os.remove(local_path)
            return "identical"
    except ResourceNotFoundError:
        pass
    with open(local_path, "rb") as data:
        blob.upload_blob(data, overwrite=True,
                         content_settings=ContentSettings(content_md5=local_md5))
    os.remove(local_path)
    return "uploaded"


def load_env(path):
    """Parse KEY=VALUE lines (no shell expansion). Missing file -> {}."""
    values = {}
    if not os.path.exists(path):
        return values
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip().strip('"').strip("'")
    return values


def container_from_config(cfg):
    if cfg.get("AZURE_BLOB_CONTAINER_URL"):
        return ContainerClient.from_container_url(cfg["AZURE_BLOB_CONTAINER_URL"])
    if cfg.get("AZURE_CONNECTION_STRING"):
        service = BlobServiceClient.from_connection_string(cfg["AZURE_CONNECTION_STRING"])
        container = service.get_container_client(cfg.get("CONTAINER_NAME", "scintpi"))
        if not container.exists():
            container.create_container()
        return container
    raise SystemExit("No AZURE_BLOB_CONTAINER_URL or AZURE_CONNECTION_STRING configured.")


def sync_to_azure(container, source_folder):
    counts = {"uploaded": 0, "identical": 0, "gone": 0, "failed": 0}
    t0 = time.time()
    while True:
        files = _ready_files(source_folder)
        if not files:
            break
        batch = files[:BATCH]
        failed_here = 0
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            futs = {pool.submit(_sync_one, container, source_folder, f): f for f in batch}
            for fut in as_completed(futs):
                try:
                    counts[fut.result()] += 1
                except Exception as e:
                    counts["failed"] += 1
                    failed_here += 1
                    print(f"Failed {futs[fut]}: {type(e).__name__}: {str(e)[:200]}", flush=True)
        print(f"{time.strftime('%Y-%m-%dT%H:%M:%S')} batch {batch[0]}..{batch[-1]} "
              f"remaining~{len(files) - len(batch)} {counts}", flush=True)
        if failed_here == len(batch):
            print("Every upload in the batch failed; stopping this run.", flush=True)
            break
    if counts["uploaded"] or counts["failed"]:
        print(f"Sync complete in {time.time() - t0:.0f}s: {counts}", flush=True)


if __name__ == "__main__":
    config_path = os.environ.get("SCINTPI_UPLOADER_ENV", "/home/pi/scintpi/uploader.env")
    cfg = load_env(config_path)
    try:
        container = container_from_config(cfg)
    except SystemExit:
        raise
    except Exception as e:
        print(f"Connection Error: {e}", flush=True)
        sys.exit(1)
    sync_to_azure(container, cfg.get("LOCAL_FOLDER", "/home/pi/scintpi/RT"))
