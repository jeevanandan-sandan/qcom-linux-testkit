# NVMe read/write validation

Checks that a file can be written to and read back from an NVMe file system,
repeatedly, without I/O errors and without new NVMe errors in the kernel log. It
works for an NVMe device that holds the root file system (boot) and for a
secondary one, as long as the secondary drive has a mounted file system.

The test writes only a scratch file in a directory it creates itself and removes
afterwards. It never writes a raw block device, and it does not mount, partition
or format anything.

## What it checks

1. `--work-dir` (default: the current directory) must be on a file system that
   sits on an NVMe drive. The test finds that drive, its controller and whether
   it is the boot or a secondary one, and logs them. A directory on another kind
   of storage, on tmpfs, or with too little free space makes the test skip.
2. Each iteration writes `--size-mb` MiB of zeros to the scratch file with `dd`,
   flushes it, reads the file back with `dd` and removes it. The write and the
   read must both exit 0, report the full number of blocks and, for the write,
   leave a file of the full size. Direct I/O (`oflag=direct` and `iflag=direct`)
   is used when `dd` and the file system accept it, so both directions reach the
   drive. Otherwise the data is flushed after the write and the page cache is
   dropped before the read.
3. Every iteration must pass. `--iterations` is a repetition count and not a
   failure tolerance: one failed iteration fails the test.
4. The kernel log is scanned for NVMe errors before the first iteration and after
   the last one, and only errors that appear in between count.

The throughput that `dd` reports for each write and read is logged. It is not
checked against a threshold.

## Which NVMe is tested

The one that holds `--work-dir`. A boot NVMe is tested by default, because the
current directory is normally on the root file system. To test a secondary NVMe,
mount a file system on it and pass the mount point:

```sh
./run.sh --work-dir /mnt/nvme1
```

## Prerequisites

- Image-provided `dd`, `readlink`, `awk`, `mktemp`, `wc`, `cat`, `grep`, `tr`,
  `df`, `sync`, `rm`, `date` and `tail`. No package installation is attempted.
- Root access to read the kernel log.
- A directory on an NVMe file system with at least `--size-mb` MiB plus 64 MiB
  free.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/nvme_read_write_validation
./run.sh
./run.sh --iterations 3 --size-mb 256
./run.sh --work-dir /nvme --io-timeout 600
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--iterations N` | 10 | Write and read back the file N times, every iteration must pass. |
| `--size-mb MB` | 1024 | Size of the file in each iteration. |
| `--io-timeout SEC` | 300 | Time allowed for each write and each read. |
| `--work-dir DIR` | current directory | Directory on an NVMe file system for the scratch file. |

The LAVA definition passes `ITERATIONS`, `SIZE_MB`, `IO_TIMEOUT` and `WORK_DIR`.
Set `WORK_DIR` when the test checkout is not on NVMe, because the test can only
skip there.

One iteration writes and reads `--size-mb` MiB once, so a full run moves
`--iterations` times that amount in each direction. The scratch file is removed
after every iteration.

## Results

`nvme_read_write_validation.res` is written to the directory the test is run from
and replaces the previous result. Reasons are reported in the console log, not in
the result file. Per-iteration `dd` output and the kernel log scans are kept in a
unique `results/nvme_read_write_validation/run-*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | Every iteration wrote and read back the full file, and no new NVMe kernel errors appeared during the run. |
| FAIL | An iteration failed: a write or read exited non-zero, did not report the full block count, left a short file, or exceeded `--io-timeout`. |
| FAIL | New NVMe errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No NVMe controller is registered. |
| SKIP | The work directory is on tmpfs or another kind of storage, not on NVMe. |
| SKIP | The work directory has less than `--size-mb` MiB plus 64 MiB free. |
| SKIP | A required utility is missing from the image. |

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt. The result file and the `results/nvme_read_write_validation/run-*`
evidence directory remain in the run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
