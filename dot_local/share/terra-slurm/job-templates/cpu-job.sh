#!/usr/bin/env bash
#SBATCH --job-name=terra-cpu
#SBATCH --partition=cpu
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=4
#SBATCH --mem=4G
#SBATCH --time=00:30:00
#SBATCH --output=%x-%j.out
# All jobs share about 22 GB, so memory runs out long before cores do.
# rg-job-peak ends with the --mem to ask for next time.
set -euo pipefail
echo "host=$(hostname) job=$SLURM_JOB_ID cpus=$SLURM_CPUS_PER_TASK"
# insert workload; take parallelism from the job: -j "$SLURM_CPUS_PER_TASK"
rg-job-peak sleep 1
