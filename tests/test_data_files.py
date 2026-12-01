import os
import tempfile
import unittest

import pandas as pd

from data_files import expected_filenames, minute_filename, select_files


class DataFileTests(unittest.TestCase):
    def test_minute_filename_matches_receiver_names(self):
        # Observed at JRO: tow 248700 of week 2447 is 2026-12-01 21:05:00 GPS (21:04:42 UTC).
        self.assertEqual(minute_filename(pd.Timestamp("2026-12-01 21:05:59")), "log_w2447_tow0000248700.csv")
        self.assertEqual(minute_filename(pd.Timestamp("2026-11-29 00:00:00")), "log_w2447_tow0000000000.csv")

    def test_expected_names_cover_last_day_newest_first(self):
        names = expected_filenames(pd.Timestamp("2026-12-01 21:06:30"))
        self.assertIn("log_w2447_tow0000248700.csv", names)
        self.assertEqual(names, sorted(names, reverse=True))
        self.assertGreaterEqual(len(names), 25 * 60)
        # Crosses the GPS week boundary without gaps.
        names = expected_filenames(pd.Timestamp("2026-11-29 03:00:00"))
        self.assertIn("log_w2446_tow0000604740.csv", names)
        self.assertIn("log_w2447_tow0000000000.csv", names)

    def _touch(self, d, names):
        for name in names:
            open(os.path.join(d, name), "w").close()

    def test_recent_names_used_when_live(self):
        now = pd.Timestamp("2026-12-01 21:06:30")
        with tempfile.TemporaryDirectory() as d:
            self._touch(d, ["log_w2447_tow0000248700.csv", "log_w2447_tow0000248640.csv",
                            "log_w2440_tow0000000000.csv"])
            files, method = select_files(d, now)
            self.assertEqual(method, "recent names")
            self.assertEqual([os.path.basename(f) for f in files],
                             ["log_w2447_tow0000248640.csv", "log_w2447_tow0000248700.csv"])

    def test_full_scan_when_station_is_stale(self):
        now = pd.Timestamp("2026-12-01 21:06:30")
        with tempfile.TemporaryDirectory() as d:
            self._touch(d, ["log_w2445_tow0000100000.csv", "log_w2445_tow0000100060.csv"])
            files, method = select_files(d, now)
            self.assertEqual(method, "full scan")
            self.assertEqual(len(files), 2)


if __name__ == "__main__":
    unittest.main()
