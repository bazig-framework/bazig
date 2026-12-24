from pathlib import Path
import subprocess
import sys
import tempfile


with tempfile.TemporaryDirectory() as directory:
    path = str(Path(directory) / "queue.sqlite")
    crashed = subprocess.run([sys.argv[1], path, "crash"], timeout=15)
    if crashed.returncode != 73:
        raise RuntimeError(f"expected interrupted job, got {crashed.returncode}")
    subprocess.run([sys.argv[1], path, "recover"], timeout=15, check=True)
