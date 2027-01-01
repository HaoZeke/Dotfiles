"""Portable ReFrame v4 deterministic CPU/hash microbenchmark for CI/CB ledgers."""

import reframe as rfm
import reframe.utility.sanity as sn
from reframe.core.builtins import performance_function, sanity_function


@rfm.simple_test
class SlurmSha256Microbench(rfm.RunOnlyRegressionTest):
    descr = 'Deterministic SHA-256 throughput & memory microbenchmark for CI/CB'
    valid_systems = ['*']
    valid_prog_environs = ['builtin']
    executable = 'python3'
    executable_opts = [
        '-c',
        (
            'import hashlib, resource, time; '
            'buf = b"A" * (1024 * 1024); '
            't0 = time.perf_counter(); '
            'h = hashlib.sha256(); '
            '[h.update(buf) for _ in range(32)]; '
            'dt = max(time.perf_counter() - t0, 1e-6); '
            'rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss; '
            'print(f"DIGEST={h.hexdigest()}"); '
            'print(f"THROUGHPUT_MB_S={32.0 / dt:.2f}"); '
            'print(f"MAX_RSS_KIB={rss}")'
        ),
    ]
    reference = {
        '*': {
            'throughput_mb_s': (100.0, -0.95, None, 'MB/s'),
            'max_rss_kib': (65536.0, None, 4.0, 'KiB'),
        }
    }

    @sanity_function
    def assert_digest_printed(self):
        return sn.assert_found(r'^DIGEST=[0-9a-f]{64}$', self.stdout)

    @performance_function('MB/s')
    def throughput_mb_s(self):
        return sn.extractsingle(r'^THROUGHPUT_MB_S=([0-9.]+)$', self.stdout, 1, float)

    @performance_function('KiB')
    def max_rss_kib(self):
        return sn.extractsingle(r'^MAX_RSS_KIB=(\d+)$', self.stdout, 1, float)
