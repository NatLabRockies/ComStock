#!/bin/bash
# Submits a postprocessing driver (a copy of one of the postprocessing/*.py.template files) as a Slurm job
# on Kestrel. First it checks on the login node that the job can run: the driver is in this checkout's
# postprocessing/ folder and parses, the env matches the checkout, and the AWS keys work. A driver whose
# KESTREL_JOB setting is filled in runs this script itself when it is started on a login node.
#
#   bash postprocessing/hpc/submit_driver.sh compare_upgrades.py
#   bash postprocessing/hpc/submit_driver.sh --time 4:00:00 --partition bigmem compare_runs_mixed.py
#   bash postprocessing/hpc/submit_driver.sh --partition shared --mem 32G --cpus 4 compare_upgrades.py
#
# Options, with their defaults:
#   --account eusscom      the HPC project the job is charged to
#   --partition standard   standard: a whole node. bigmem: more memory than a standard node has. shared: part
#                          of a node, for a small job such as a rerun from caches; it needs --mem
#   --time 12:00:00        time limit
#   --mem 0                memory; 0 is the whole node. On the shared partition give it, for example 32G
#   --cpus N               cores (default: the whole node on standard, 1 on shared)
#   --qos QOS              for example high, for projects that have it
#   --mail ADDRESS         email ADDRESS when the job ends or fails
#   --env DIR              the env (default: the one named in constraints.txt; see setup_kestrel_env.sh)
#   --job-name cspp_<driver name>
#   --array SPEC           a job array, for example 1-4: one job per task, each on its own node. The driver
#                          reads its task number from SLURM_ARRAY_TASK_ID
#   --aws-keys KEYS        machine: the buildstock machine keys (CSPP_MACHINE_AWS_KEYS in common.sh), which do
#                          not expire; or the path of a file that exports keys. Default: your own keys in
#                          ~/.aws/credentials
#   --no-aws               no AWS check and no keys, for a driver that needs no AWS access
#   --dry-run              check, then print the sbatch command instead of submitting it
#   -- ARGS                everything after -- goes to sbatch as it is
# The job's log is postprocessing/logs/<job name>_<job id>.out; in a job array, <job name>_<job id>_<task>.out.
# A job reads the driver only when it starts, so it gets the driver's SHA-256 (CSPP_DRIVER_SHA256) and stops if
# the file changed in the meantime (run_driver.sbatch): edits for a next submission never reach a queued job.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

ACCOUNT=eusscom
PARTITION=standard
TIME=12:00:00
MEM=0
CPUS=
QOS=
MAIL=
JOB_NAME=
ARRAY=
AWS_KEYS=${CSPP_AWS_KEYS:-}
USE_AWS=1
DRY_RUN=0
DRIVER=
SBATCH_EXTRA=()
while [ $# -gt 0 ]; do
    case $1 in
        --account) ACCOUNT=$2; shift 2 ;;
        --partition) PARTITION=$2; shift 2 ;;
        --time) TIME=$2; shift 2 ;;
        --mem) MEM=$2; shift 2 ;;
        --cpus) CPUS=$2; shift 2 ;;
        --qos) QOS=$2; shift 2 ;;
        --mail) MAIL=$2; shift 2 ;;
        --env) CSPP_ENV=$(readlink -m "$2"); export CSPP_ENV; shift 2 ;;
        --job-name) JOB_NAME=$2; shift 2 ;;
        --array) ARRAY=$2; shift 2 ;;
        --aws-keys) AWS_KEYS=$2; shift 2 ;;
        --no-aws) USE_AWS=0; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) cspp_usage "$0"; exit 0 ;;
        --) shift; SBATCH_EXTRA=("$@"); break ;;
        -*) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
        *)
            if [ -n "$DRIVER" ]; then
                echo "one driver per job: $DRIVER and $1" >&2
                exit 2
            fi
            DRIVER=$1; shift ;;
    esac
done
if [ -z "$DRIVER" ]; then
    cspp_usage "$0"
    exit 2
fi
case $PARTITION in
    shared|sharedl)
        if [ "$MEM" = 0 ]; then
            echo "ERROR: a job on the $PARTITION partition states its memory: add --mem, for example --mem 32G" \
                 "(in KESTREL_JOB: mem='32G')" >&2
            exit 2
        fi ;;
esac

# The driver must be in this checkout's postprocessing/ folder, so that the job imports this checkout's code.
if [ -f "$DRIVER" ]; then
    DRIVER=$(readlink -f "$DRIVER")
elif [ -f "$CSPP_PP_DIR/$DRIVER" ]; then
    DRIVER=$CSPP_PP_DIR/$DRIVER
else
    echo "ERROR: there is no driver $DRIVER, here or in $CSPP_PP_DIR" >&2
    exit 2
fi
if [ "$(dirname "$DRIVER")" != "$CSPP_PP_DIR" ]; then
    echo "ERROR: $DRIVER is not in $CSPP_PP_DIR. Drivers run from the postprocessing/ folder of the" \
         "checkout whose code they use; put the driver there, or use that checkout's submit_driver.sh." >&2
    exit 2
fi
JOB_NAME=${JOB_NAME:-cspp_$(basename "$DRIVER" .py)}
case $AWS_KEYS in
    ''|profile|machine) ;;
    *) AWS_KEYS=$(readlink -m "$AWS_KEYS") ;;  # the job may start in another folder
esac
export CSPP_AWS_KEYS=$AWS_KEYS

echo "== checks before submitting"
cspp_activate_env
python -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$DRIVER"
python "$CSPP_HPC_DIR/check_env.py" --no-export --quiet
if [ "$USE_AWS" = 1 ]; then
    bash "$CSPP_HPC_DIR/check_aws.sh" --quiet
fi

if [ -n "$ARRAY" ]; then LOG_PATTERN=%x_%A_%a.out; else LOG_PATTERN=%x_%j.out; fi
DRIVER_SHA256=$(sha256sum "$DRIVER" | cut -d ' ' -f 1)  # the driver as submitted; the job checks it when it starts
EXPORTS="ALL,CSPP_ENV=$CSPP_ENV,CSPP_NO_AWS=$((1 - USE_AWS)),CSPP_AWS_KEYS=$AWS_KEYS,CSPP_DRIVER_SHA256=$DRIVER_SHA256"
SBATCH_ARGS=(--parsable --account="$ACCOUNT" --partition="$PARTITION" --time="$TIME" --nodes=1 --mem="$MEM"
             --job-name="$JOB_NAME" --output="$CSPP_PP_DIR/logs/$LOG_PATTERN" --export="$EXPORTS")
if [ -n "$ARRAY" ]; then SBATCH_ARGS+=(--array="$ARRAY"); fi
if [ -n "$CPUS" ]; then SBATCH_ARGS+=(--cpus-per-task="$CPUS"); fi
if [ -n "$QOS" ]; then SBATCH_ARGS+=(--qos="$QOS"); fi
if [ -n "$MAIL" ]; then SBATCH_ARGS+=(--mail-type=END,FAIL --mail-user="$MAIL"); fi
SBATCH_ARGS+=("${SBATCH_EXTRA[@]}")
if [ "$MEM" = 0 ]; then MEM_TEXT="the whole node's memory"; else MEM_TEXT="memory $MEM"; fi
RESOURCES="account $ACCOUNT, partition $PARTITION, time $TIME, $MEM_TEXT${CPUS:+, $CPUS cores}${QOS:+, qos $QOS}"
RESOURCES+="${ARRAY:+, array $ARRAY (each task its own job)}"

if [ "$DRY_RUN" = 1 ]; then
    echo "== dry run: the checks passed; this would submit ($RESOURCES):"
    printf '%q ' sbatch "${SBATCH_ARGS[@]}" "$CSPP_HPC_DIR/run_driver.sbatch" "$DRIVER"
    echo
    exit 0
fi
mkdir -p "$CSPP_PP_DIR/logs"
JOB_ID=$(sbatch "${SBATCH_ARGS[@]}" "$CSPP_HPC_DIR/run_driver.sbatch" "$DRIVER")
JOB_ID=${JOB_ID%%;*}
if [ -z "$JOB_ID" ]; then
    # sbatch succeeded without a job id: an extra option such as --test-only kept it from queuing one
    echo "== sbatch gave no job id, so nothing was queued ($RESOURCES)"
    exit 0
fi
if [ -n "$ARRAY" ]; then
    LOG="$CSPP_PP_DIR/logs/${JOB_NAME}_${JOB_ID}_<task>.out   (one per task of $ARRAY)"
    TAIL=$CSPP_PP_DIR/logs/${JOB_NAME}_${JOB_ID}_${ARRAY%%[-,:%]*}.out  # the first task's
else
    LOG=$CSPP_PP_DIR/logs/${JOB_NAME}_$JOB_ID.out
    TAIL=$LOG
fi

echo "== submitted job $JOB_ID ($JOB_NAME)"
echo "driver   $DRIVER"
echo "job      $RESOURCES"
echo "env      $CSPP_ENV"
echo "log      $LOG"
if [ -n "$ARRAY" ]; then UNTIL='every task has'; ONE='a task'; else UNTIL='the job has'; ONE='a job'; fi
echo "note     leave $(basename "$DRIVER") as it is until $UNTIL started: $ONE whose driver changed stops at its start"
echo "Follow it:"
echo "  squeue -j $JOB_ID              (queued or running; squeue --start -j $JOB_ID estimates the start)"
echo "  tail -f $TAIL"
echo "  sacct -j $JOB_ID -o JobID,State,Elapsed,MaxRSS    (after it ends)"
echo "  scancel $JOB_ID                (to stop it)"
if [ -n "$MAIL" ]; then
    echo "An email goes to $MAIL when the job ends or fails."
fi
if [ "$USE_AWS" = 1 ] && [ -z "$(cspp_aws_keys_file)" ]; then
    echo "The job reads the AWS keys when it starts. If it waits in the queue until they expire, it stops" \
         "at the start; then paste fresh keys and submit again."
elif [ "$USE_AWS" = 1 ]; then
    echo "The job uses the AWS keys in $(cspp_aws_keys_file)."
fi
