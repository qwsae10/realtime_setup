import importlib.util
import os
import sys
import tempfile
import time
import types
import unittest

# Stub the Azure SDK so the queue logic can be tested without it installed.
for name in ("azure", "azure.storage", "azure.storage.blob", "azure.core", "azure.core.exceptions"):
    sys.modules.setdefault(name, types.ModuleType(name))
sys.modules["azure.storage.blob"].BlobServiceClient = object
sys.modules["azure.storage.blob"].ContentSettings = object
sys.modules["azure.core.exceptions"].ResourceNotFoundError = type("ResourceNotFoundError", (Exception,), {})

_path = os.path.join(os.path.dirname(__file__), "..", "data_log", "automation.py")
_spec = importlib.util.spec_from_file_location("station_uploader", _path)
uploader = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(uploader)


class UploaderQueueTests(unittest.TestCase):
    def test_newest_first_skips_file_being_written_keeps_future_mtimes(self):
        with tempfile.TemporaryDirectory() as d:
            now = time.time()
            stamps = {
                "log_w2446_tow0000600000.csv": now - 86400,
                "log_w2447_tow0000248640.csv": now - 120,
                "log_w2447_tow0000248700.csv": now - 2,          # still being written
                "log_w2447_tow0000100000.csv": now + 6 * 3600,   # written before a clock correction
            }
            for name, mtime in stamps.items():
                path = os.path.join(d, name)
                open(path, "w").close()
                os.utime(path, (mtime, mtime))
            self.assertEqual(uploader._ready_files(d), [
                "log_w2447_tow0000248640.csv",
                "log_w2447_tow0000100000.csv",
                "log_w2446_tow0000600000.csv",
            ])


if __name__ == "__main__":
    unittest.main()
