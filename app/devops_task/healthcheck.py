"""Container health check: ``python -m devops_task.healthcheck``.

Used by the Dockerfile HEALTHCHECK and docker-compose so the image needs no
curl/wget. Exits 0 when GET /health returns 200, otherwise 1.
"""

from __future__ import annotations

import os
import sys
import urllib.error
import urllib.request


def check(port: str | None = None, timeout: float = 2.0) -> int:
    port = port or os.environ.get("PORT", "8080")
    if not port.isdigit():
        sys.stderr.write(f"healthcheck failed: invalid PORT {port!r}\n")
        return 1
    url = f"http://127.0.0.1:{port}/health"  # loopback only; port validated above
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            return 0 if resp.status == 200 else 1
    except (urllib.error.URLError, OSError) as exc:
        sys.stderr.write(f"healthcheck failed: {exc}\n")
        return 1


if __name__ == "__main__":
    sys.exit(check())
