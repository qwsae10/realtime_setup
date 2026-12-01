import os
import sys
import time
import hashlib
from concurrent.futures import ThreadPoolExecutor, as_completed
from azure.storage.blob import BlobServiceClient, ContentSettings
from azure.core.exceptions import ResourceNotFoundError

# ScintPi station uploader, revised 2026-12-01 (installed at JRO as
# /home/pi/scintpi/automation.py).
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


def sync_to_azure(connection_string, container_name, source_folder):
    try:
        service = BlobServiceClient.from_connection_string(connection_string)
        container = service.get_container_client(container_name)
        if not container.exists():
            container.create_container()
    except Exception as e:
        print(f"Connection Error: {e}", flush=True)
        return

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
    print(f"Sync complete in {time.time() - t0:.0f}s: {counts}", flush=True)


if __name__ == "__main__":
    # --- CONFIGURATION ---
    # REDACTED - Rotate your keys in the Azure Portal immediately!
    AZURE_CONNECTION_STRING=""
    CONTAINER_NAME = "scintpi"   # The name of your container (folder in the cloud)
    LOCAL_FOLDER = "./RT"
    
    sync_to_azure(AZURE_CONNECTION_STRING, CONTAINER_NAME, LOCAL_FOLDER)