"""Container health check: exit 0 if /health answers 200, otherwise exit 1.

The final image has no curl or wget, so this uses the Python already present.
"""
import os
import sys
import urllib.request

port = os.getenv("PORT", "8080")
try:
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2) as response:
        sys.exit(0 if response.status == 200 else 1)
except Exception:
    sys.exit(1)
