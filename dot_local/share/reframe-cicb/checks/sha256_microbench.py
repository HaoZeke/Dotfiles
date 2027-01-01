#!/usr/bin/env python3
"""Standalone deterministic SHA-256 microbenchmark for rg-reframe-cicb."""

import hashlib
import resource
import time


def main() -> None:
    buf = b"A" * (1024 * 1024)
    t0 = time.perf_counter()
    h = hashlib.sha256()
    for _ in range(32):
        h.update(buf)
    dt = max(time.perf_counter() - t0, 1e-6)
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    print(f"DIGEST={h.hexdigest()}")
    print(f"CICB_METRIC throughput_mb_s={32.0 / dt:.2f} MB/s")
    print(f"CICB_METRIC max_rss_kib={rss} KiB")


if __name__ == "__main__":
    main()
