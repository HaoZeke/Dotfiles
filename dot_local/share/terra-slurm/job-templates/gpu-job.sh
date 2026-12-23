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
# All jobs share about 26 GB, so memory runs out long before cores do.
# rg-job-peak ends with the --mem to ask for next time.
set -euo pipefail
echo "host=$(hostname) job=$SLURM_JOB_ID gres=${CUDA_VISIBLE_DEVICES:-unset}"
command -v nvidia-smi >/dev/null && nvidia-smi -L || true
# insert GPU workload; take parallelism from the job: -j "$SLURM_CPUS_PER_TASK"
rg-job-peak sleep 1
