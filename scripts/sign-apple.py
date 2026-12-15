"""Retry transient Apple timestamp failures without modifying the original on failure."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def sign(command, source, attempts=20):
    with tempfile.TemporaryDirectory(dir=source.parent) as tmp:
        output = Path(tmp) / source.name
        for attempt in range(1, attempts + 1):
            output.unlink(missing_ok=True)
            try:
                result = subprocess.run(
                    [*command, str(source), str(output)], stderr=subprocess.PIPE,
                    timeout=12, text=True, errors="replace",
                )
            except subprocess.TimeoutExpired:
                reason = "signer timeout"
            else:
                if result.returncode == 0:
                    if output.stat().st_size == 0:
                        raise SystemExit("Empty signed output")
                    output.chmod(source.stat().st_mode & 0o777)
                    os.replace(output, source)
                    return
                if "Time-Stamp Protocol error: HTTP error" not in result.stderr:
                    raise SystemExit(result.stderr)
                reason = "timestamp HTTP error"
            print(f"{source.name}: {reason} ({attempt}/{attempts})", file=sys.stderr)
            if attempt < attempts:
                time.sleep(1)
        raise SystemExit(f"Apple signing failed: {source.name}")


if __name__ == "__main__":
    sign(sys.argv[1:-1], Path(sys.argv[-1]))
