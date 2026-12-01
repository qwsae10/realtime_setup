import unittest

import numpy as np
import pandas as pd

from selection import FALLBACK, pick_default_satellite


class SelectionTests(unittest.TestCase):
    def frame(self, rows):
        return pd.DataFrame(rows, columns=["datetime", "system", "prn", "elev", "s4_f2", "TEC"])

    def test_prefers_high_dual_frequency_satellite_in_view(self):
        t = pd.Timestamp("2026-12-01 21:00")
        df = self.frame([
            (t - pd.Timedelta("1h"), "GPS", 3, 85, 0.1, 20),       # old: ignored
            (t, "GLONASS", 6, 8, 0.1, 20),                         # setting satellite
            (t, "GPS", 7, 60, np.nan, np.nan),                     # high but single-frequency
            (t, "Galileo", 11, 45, 0.1, 22),
            (t, "GPS", 1, 50, 0.1, 21),
        ])
        self.assertEqual(pick_default_satellite(df), ("GPS", 1))

    def test_falls_back_to_highest_when_nothing_dual_frequency(self):
        t = pd.Timestamp("2026-12-01 21:00")
        df = self.frame([(t, "GPS", 7, 60, np.nan, np.nan), (t, "BeiDou", 20, 70, np.nan, np.nan)])
        self.assertEqual(pick_default_satellite(df), ("BeiDou", 20))

    def test_empty(self):
        self.assertEqual(pick_default_satellite(pd.DataFrame()), FALLBACK)


if __name__ == "__main__":
    unittest.main()
