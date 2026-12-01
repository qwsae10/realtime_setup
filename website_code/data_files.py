"""Find recent ScintPi minute files without walking the whole archive.

Receivers name each minute file from GPS week and minute-aligned time of week:
log_w<WWWW>_tow<TTTTTTTTTT>.csv. Instead of listing every blob in the mounted
container (slow, and slower every day when no retention policy exists), the
dashboard checks the names expected for the last day. A full scan is kept as a
fallback for stale stations, so their last recorded day still displays.
"""
import os
from concurrent.futures import ThreadPoolExecutor

import pandas as pd

GPS_EPOCH = pd.Timestamp("1980-01-06")
GPS_MINUS_UTC = pd.Timedelta(seconds=18)
MAX_FILES = 1500
RECENT_HOURS = 25
FRESH_ENOUGH = pd.Timedelta(hours=2)


def minute_filename(gps_time):
    """File name for the GPS minute containing gps_time (naive, GPS time scale)."""
    delta = pd.Timestamp(gps_time) - GPS_EPOCH
    week = delta.days // 7
    seconds_of_week = int((delta - pd.Timedelta(days=7 * week)).total_seconds())
    return f"log_w{week:04d}_tow{seconds_of_week // 60 * 60:010d}.csv"


def expected_filenames(now_utc, hours=RECENT_HOURS, ahead_minutes=5):
    """Names for every minute from `hours` ago to a few minutes ahead, newest first."""
    end = (pd.Timestamp(now_utc) + GPS_MINUS_UTC).floor("min") + pd.Timedelta(minutes=ahead_minutes)
    count = int(hours * 60) + ahead_minutes + 1
    return [minute_filename(end - pd.Timedelta(minutes=i)) for i in range(count)]


def scan_csv_files(target_dir):
    """Every CSV under target_dir (the original, slow method)."""
    found = []
    for root, _dirs, files in os.walk(target_dir):
        found.extend(os.path.join(root, f) for f in files if f.lower().endswith(".csv"))
    return sorted(found)


def select_files(target_dir, now_utc=None, max_files=MAX_FILES, workers=16):
    """Return (paths, method): the newest minute files to load and how they were found."""
    now_utc = pd.Timestamp.now(tz="UTC").tz_localize(None) if now_utc is None else pd.Timestamp(now_utc)
    names = expected_filenames(now_utc)
    paths = [os.path.join(target_dir, name) for name in names]
    with ThreadPoolExecutor(max_workers=workers) as pool:
        exists = list(pool.map(os.path.isfile, paths))
    recent = [path for path, ok in zip(paths, exists) if ok]  # newest first
    if recent:
        newest_index = paths.index(recent[0])
        if pd.Timedelta(minutes=newest_index) <= FRESH_ENOUGH:
            return sorted(recent)[-max_files:], "recent names"
    return scan_csv_files(target_dir)[-max_files:], "full scan"
