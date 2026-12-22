# shellcheck shell=sh
# Optimal defaults for Terra / rgam5terra (9950X 16c/32t, ASRock B650I, RTX 5070).
export SCCACHE_DIR="${SCCACHE_DIR:-/var/cache/sccache}"
export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-50G}"
export SCCACHE_IDLE_TIMEOUT="${SCCACHE_IDLE_TIMEOUT:-0}"
export SCCACHE_MAX_FRAME_LENGTH="${SCCACHE_MAX_FRAME_LENGTH:-200000000}"
export RUSTC_WRAPPER="${RUSTC_WRAPPER:-sccache}"
# No CARGO_BUILD_JOBS or CMAKE_BUILD_PARALLEL_LEVEL here. A job inherits them
# from the login shell that submits it, and cargo, ninja and nproc see by
# themselves how many cores the job holds.
