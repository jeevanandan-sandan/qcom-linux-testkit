#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"

while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="nvme_read_write_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DEFAULT_ITERATIONS=10
DEFAULT_SIZE_MB=1024
DEFAULT_IO_TIMEOUT=300
ITERATIONS=$DEFAULT_ITERATIONS
SIZE_MB=$DEFAULT_SIZE_MB
IO_TIMEOUT=$DEFAULT_IO_TIMEOUT
WORK_DIR=""

# usage
# Print the supported options and their defaults to stderr.
usage() {
    echo "Usage: $0 [--iterations N] [--size-mb MB] [--io-timeout SEC] [--work-dir DIR]" >&2
    echo " --iterations N      Write and read back the file N times, every iteration must pass (default: $DEFAULT_ITERATIONS)" >&2
    echo " --size-mb MB        Size of the file written and read in each iteration (default: $DEFAULT_SIZE_MB)" >&2
    echo " --io-timeout SEC    Time allowed for each write and each read (default: $DEFAULT_IO_TIMEOUT)" >&2
    echo " --work-dir DIR      Directory on an NVMe file system for the scratch file (default: current directory)" >&2
}

# check_uint <option> <value> <min> <max>
# Fail the run unless the value is a decimal integer within the range.
check_uint() {
    if ! is_decimal_in_range "$2" "$3" "$4"; then
        log_fail "$1 must be a decimal integer from $3 to $4 without leading zeros, got '$2'"
        usage
        test_result_finish FAIL "$TESTNAME prerequisite or argument check failed, see preceding diagnostic"
    fi
}

# parse_args <arguments...>
# Parse and validate the command line before any state on the device changes.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --iterations)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                ITERATIONS="$1"
                ;;
            --size-mb)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                SIZE_MB="$1"
                ;;
            --io-timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                IO_TIMEOUT="$1"
                ;;
            --work-dir)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                WORK_DIR="$1"
                ;;
            *)
                log_warn "Unknown option: $1"
                usage
                test_result_finish FAIL "$TESTNAME prerequisite or argument check failed, see preceding diagnostic"
                ;;
        esac
        shift
    done

    check_uint --iterations "$ITERATIONS" 1 1000
    check_uint --size-mb "$SIZE_MB" 1 65536
    check_uint --io-timeout "$IO_TIMEOUT" 1 86400
}

parse_args "$@"

if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 \
    check_dependencies dd readlink awk mktemp wc cat grep tr df sync rm date tail; then
    test_result_finish SKIP "Image lacks utilities required to write and read files on NVMe"
fi

# Applicability: a registered NVMe controller must exist. nvme_detection_validation
# reports a controller that failed to probe.
log_info "Looking for NVMe controllers in /sys/class/nvme"
controllers=$(storage_nvme_list_controllers)
if [ -z "$controllers" ]; then
    test_result_finish SKIP "No NVMe controller found in /sys/class/nvme"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
SCRATCH_DIR=""

if [ -z "$WORK_DIR" ]; then
    WORK_DIR="$PWD"
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    test_result_finish FAIL "Work directory $WORK_DIR is missing or not writable"
fi

# The disks that hold the root file system tell a boot NVMe from a secondary one.
log_info "Looking for the storage that holds /"
storage_target_describe / || true
root_disks="$STORAGE_PHYS_DISKS"

# The load only counts if it reaches an NVMe drive, so the file system that
# holds the scratch file must sit on one.
log_info "Looking for the storage that holds $WORK_DIR"
if ! storage_target_describe "$WORK_DIR"; then
    test_result_finish SKIP "$STORAGE_TARGET_REASON, so a write there would not reach an NVMe drive, use --work-dir"
fi
if [ "$STORAGE_BLOCK_KIND" != "nvme" ]; then
    test_result_finish SKIP "Work directory $WORK_DIR is on $STORAGE_BLOCK_KIND storage, not on NVMe, use --work-dir"
fi
target_block="$STORAGE_BLOCK"
target_fs="$STORAGE_FS_TYPE"
nvme_disk=""
for nvme_candidate in $STORAGE_PHYS_DISKS; do
    case "$nvme_candidate" in
        nvme*)
            nvme_disk="$nvme_candidate"
            break
            ;;
    esac
done
nvme_ctrl=$(storage_nvme_controller_of "$nvme_disk") || nvme_ctrl="unknown"
if [ "$nvme_ctrl" = "unknown" ]; then
    nvme_role="unknown"
else
    nvme_role=$(storage_nvme_role "$nvme_ctrl" "$root_disks")
fi
log_info "NVMe under test: controller $nvme_ctrl ($nvme_role), disk ${nvme_disk:-unknown}, partition $target_block, file system $target_fs"

if ! free_kb=$(dir_free_kb "$WORK_DIR"); then
    test_result_finish FAIL "Cannot determine the free space under $WORK_DIR"
fi
if [ "$free_kb" -lt $((SIZE_MB * 1024 + 65536)) ]; then
    test_result_finish SKIP "Under $((SIZE_MB + 64)) MiB free in $WORK_DIR, lower --size-mb or use --work-dir"
fi

SCRATCH_DIR=$(mktemp -d "$WORK_DIR/nvme-rw-data.XXXXXX") ||
    test_result_finish FAIL "Cannot create the scratch directory under $WORK_DIR"

# nvme_rw_cleanup
# Remove only the scratch directory this run created.
nvme_rw_cleanup() {
    if [ -n "$SCRATCH_DIR" ]; then
        rm -rf "$SCRATCH_DIR"
    fi
}
trap nvme_rw_cleanup 0
trap 'test_result_finish FAIL "NVMe read/write validation interrupted"' HUP INT TERM

# Direct I/O makes both directions reach the drive. Without it the data is
# flushed after the write and the page cache is dropped before the read.
WRITE_FLAG=$(storage_dd_write_flag "$SCRATCH_DIR")
READ_FLAG=""
if [ "$WRITE_FLAG" = "oflag=direct" ]; then
    READ_FLAG="iflag=direct"
fi
log_info "File: $SIZE_MB MiB per iteration, $ITERATIONS iteration(s), dd flags: write $WRITE_FLAG, read ${READ_FLAG:-buffered after dropping the page cache}, scratch $SCRATCH_DIR"

# nvme_rw_read <file> <log>
# Read <file> to /dev/null in 1 MiB blocks, bounded by IO_TIMEOUT.
nvme_rw_read() {
    if [ -n "$READ_FLAG" ]; then
        run_with_timeout "$IO_TIMEOUT" dd if="$1" of=/dev/null bs=1048576 "$READ_FLAG" 2>"$2"
    else
        run_with_timeout "$IO_TIMEOUT" dd if="$1" of=/dev/null bs=1048576 2>"$2"
    fi
}

cache_warned=0

# nvme_rw_iteration <number>
# One iteration: write SIZE_MB MiB of zeros, flush, read the file back, remove it.
# Returns: 0 when the write and the read both completed in full, 1 otherwise.
nvme_rw_iteration() {
    nri_n="$1"
    nri_file="$SCRATCH_DIR/rw.img"
    nri_wlog="$OUT_DIR/dd-write-$nri_n.log"
    nri_rlog="$OUT_DIR/dd-read-$nri_n.log"
    nri_bytes=$((SIZE_MB * 1048576))

    rm -f "$nri_file"
    run_with_timeout "$IO_TIMEOUT" dd if=/dev/zero of="$nri_file" bs=1048576 count="$SIZE_MB" "$WRITE_FLAG" 2>"$nri_wlog"
    nri_rc=$?
    if [ "$nri_rc" -eq 124 ]; then
        log_fail "Iteration $nri_n: the write exceeded ${IO_TIMEOUT}s, see $nri_wlog"
        rm -f "$nri_file"
        return 1
    fi
    nri_size=$(wc -c 2>/dev/null <"$nri_file") || nri_size=0
    if [ "$nri_rc" -ne 0 ] || [ "$nri_size" -ne "$nri_bytes" ] || ! grep -q "^$SIZE_MB+0 records out" "$nri_wlog"; then
        log_fail "Iteration $nri_n: the write failed (rc=$nri_rc, $nri_size of $nri_bytes bytes written), see $nri_wlog"
        rm -f "$nri_file"
        return 1
    fi
    log_info "Iteration $nri_n: write: $(tail -n 1 "$nri_wlog")"

    if ! run_with_timeout 60 sync; then
        log_fail "Iteration $nri_n: sync failed or timed out"
        rm -f "$nri_file"
        return 1
    fi
    if [ -z "$READ_FLAG" ] && ! page_cache_drop && [ "$cache_warned" -eq 0 ]; then
        cache_warned=1
        log_warn "$PAGE_CACHE_DROP_STATUS, so reads may be served from memory"
    fi

    nvme_rw_read "$nri_file" "$nri_rlog"
    nri_rc=$?
    if [ "$nri_rc" -eq 124 ]; then
        log_fail "Iteration $nri_n: the read exceeded ${IO_TIMEOUT}s, see $nri_rlog"
        rm -f "$nri_file"
        return 1
    fi
    if [ "$nri_rc" -ne 0 ] || ! grep -q "^$SIZE_MB+0 records in" "$nri_rlog"; then
        log_fail "Iteration $nri_n: the read failed (rc=$nri_rc), see $nri_rlog"
        rm -f "$nri_file"
        return 1
    fi
    log_info "Iteration $nri_n: read: $(tail -n 1 "$nri_rlog")"
    rm -f "$nri_file"
    return 0
}

# Kernel errors are judged as the difference between a scan before and after the
# run, so NVMe messages from earlier boot activity do not fail this test.
storage_nvme_dmesg_before "$OUT_DIR"

# Every iteration must pass. This is a repetition count and not a failure
# tolerance: one failed iteration fails the test.
pass_count=0
fail_count=0
iteration_no=1
while [ "$iteration_no" -le "$ITERATIONS" ]; do
    if nvme_rw_iteration "$iteration_no"; then
        pass_count=$((pass_count + 1))
    else
        fail_count=$((fail_count + 1))
    fi
    iteration_no=$((iteration_no + 1))
done
log_info "Iterations: $pass_count passed, $fail_count failed"

if [ "$fail_count" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS of $ITERATIONS iterations wrote and read back $SIZE_MB MiB on ${nvme_disk:-the NVMe disk} ($nvme_ctrl, $nvme_role)"
else
    test_result_record FAIL "$fail_count of $ITERATIONS iterations failed on ${nvme_disk:-the NVMe disk} ($nvme_ctrl, $nvme_role), see the preceding diagnostics"
fi

storage_nvme_dmesg_after "$OUT_DIR"
case "$?" in
    0)
        ;;
    2)
        test_result_record FAIL "Kernel log unavailable, NVMe errors during the run could not be checked"
        ;;
    *)
        test_result_record FAIL "New NVMe kernel errors appeared during the run, see $OUT_DIR/dmesg_new_errors.log"
        ;;
esac

test_result_finish
