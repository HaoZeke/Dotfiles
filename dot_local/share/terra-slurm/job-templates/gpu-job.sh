#!/usr/bin/env bash
#SBATCH --job-name=terra-gpu
#SBATCH --partition=gpu
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=4
#SBATCH --mem=8G
#SBATCH --gres=gpu:1
#SBATCH --time=02:00:00
#SBATCH --output=%x-%j.out
# All jobs share about 34 GB, so memory runs out long before cores do.
# rg-job-log wraps the workload in `bless` (.log.gz + binary Cap'n Proto
# RunReceipt) and records it in a `rfc9162-sidecar` Merkle log; rg-job-peak
# ends with the --mem to ask for next time.
set -euo pipefail
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
echo "host=$(hostname) job=$SLURM_JOB_ID gres=${CUDA_VISIBLE_DEVICES:-unset}"
command -v nvidia-smi >/dev/null && nvidia-smi -L || true
# insert GPU workload; take parallelism from the job: -j "$SLURM_CPUS_PER_TASK"
rg-job-log --label "${SLURM_JOB_NAME:-terra-gpu}" -- rg-job-peak sleep 1
