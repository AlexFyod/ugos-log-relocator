# ugos-log-relocator

Redirect UGOS Pro log writes to a storage volume or restore default eMMC logging.

## What it does

The script uses bind mounts so programs opening either log path use the selected volume once the mounts are active. It copies the directory layout, ownership, permissions, modification times, and supported ACLs and extended attributes. It creates empty placeholders for log files missing from the destination. It skips `/var/log/journal` so journald manages its own binary files. Symlinks keep their existing targets, which can point outside the log tree. Earlier log contents stay where they were written. An active bind mount hides the original directory's contents at the system log path.

| UGOS Pro log path | Location on the selected volume |
| --- | --- |
| `/var/log` | `<volume>/system-logs/var-log` |
| `/var/ugreen/log` | `<volume>/system-logs/ugreen-log` |

A systemd timer reapplies the mounts after boot once the selected volume is available and its filesystem UUID matches. You can choose where to keep the systemd journal independently of the plain-text logs.

| Journal storage | What happens after a reboot |
| --- | --- |
| **RAM** (`RuntimeMaxUse=256M`) | The journal starts fresh. This avoids persistent journal writes. |
| **Selected volume** (`SystemMaxUse=512M`) | Saved entries remain available in `<volume>/system-logs/var-log/journal` for diagnosing previous boots. |

Both modes start in RAM with syslog forwarding enabled. In persistent mode, the helper verifies the volume and both writable bind mounts before enabling disk storage, restarting journald and running [`journalctl --flush`](https://www.freedesktop.org/software/systemd/man/latest/journalctl.html#--flush). It checks that journald has the system journal open on the volume. A normal timer check leaves a healthy journal running.

If the volume comes up late, the journal stays in RAM until a check succeeds. A reboot or power loss before the flush can lose those buffered entries. If activation fails, the helper attempts to return to RAM and retries on a later timer run. The timer checks periodically, so it cannot detect a disconnected volume immediately.

## Why I wrote it

I wrote this for my UGREEN NASync DXP4800 GT, which runs UGOS Pro from its built-in 64 GB eMMC system disk. [UGREEN product specifications](https://ai.ugreen.com/products/ugreen-nasync-dxp4800-gt-4-bay-nas-storage)

The NAND flash in eMMC wears with each program/erase cycle. Redirecting recurring log writes reduces that wear and can help the eMMC last longer. The benefit depends on how much of the NAS's eMMC write workload comes from those logs. [KIOXIA technical brief on flash endurance](https://americas.kioxia.com/content/dam/kioxia/en-us/business/memory/mlc-nand/asset/KIOXIA_TBW_WAF_NAND_Endurance_Technical_Brief.pdf)

On one heavily loaded DXP2800 running UGOS Pro, kernel tracing attributed most writes on the eMMC system partition to the persistent systemd journal. The NAS ran about 50 containers with a manually increased 500 MB journal limit. Keeping the journal in RAM sharply reduced writes on that unit, while plain-text logs continued to be written. [Original DXP2800 report on Reddit](https://www.reddit.com/r/UgreenNASync/comments/1wt9kmg/the_soldered_boot_emmc_in_base_dxp_models_can/) · [Same measurements in SecretLUL’s September 29, 2026 comment in the systemd issue](https://github.com/systemd/systemd/issues/40262)

UGOS still writes to eMMC, and file logs can land there during boot before the selected volume is ready. Programs that opened log files before a bind mount can keep writing to those files until they reopen them.

## Usage

1. Enable SSH on the NAS, copy `setup-ugos-ssd-logs.sh` to it, and sign in over SSH with an administrator account. [UGREEN's SSH guide](https://support.ugnas.com/detail/article/en-US/481)
2. From the directory containing the script, run it with Bash.

   ```bash
   sudo bash ./setup-ugos-ssd-logs.sh
   ```

3. Enter the number for a mounted, writable Btrfs or ext4 volume under `/volume*`, or choose **Default eMMC** to restore the original configuration.
4. If you selected a volume, choose **1** to keep the journal in RAM or **2** to save it on that volume. You can cancel at either menu before any changes are made.
5. Reboot when prompted to apply a volume switch or return to eMMC. To change only the journal mode, run the installer again and select the same volume.

Both `/var/log` and `/var/ugreen/log` must be directories. Volume setup rejects symlinks at either path. The volume root and its `system-logs` directory must be owned by root, with write access restricted to root. The installer rejects symlinks and separate mounts at `system-logs`, `var-log`, and `ugreen-log`. Keep both the original and destination log directories free of nested mounts.

Volume setup requires `getfacl` to check for default access control lists (ACLs) that could change who can read new logs. The `system-logs` directory must have no default ACL. If the installer needs to create it, the volume root must have no default ACL either.

An existing destination directory can keep its default ACL if it matches the source directory's default and the installer won't create any entries directly inside it. Otherwise, setup stops before copying either log tree. To inspect the directory named in the error, run `getfacl -d /volume1/system-logs` with the appropriate path.

The installer uses GNU `cp` to prepare the log directories. It also uses GNU `tar` to preserve directory metadata on coreutils 9.2 or when skipping an existing `/var/log/journal`. Persistent mode requires `journalctl` and a valid `/etc/machine-id`.

After applying the mounts, the helper restarts rsyslog if it is running or still starting. If the restart fails, the timer retries it on the next run that verifies the selected volume and both bind mounts.

The helper also checks for writable log files that processes visible to it still have open on the previous filesystem. If it reports an old writable log handle, have the affected service reopen its logs or restart it after the mounts are active. To see the helper's messages for the current boot, run `sudo journalctl -b -u ugos-ssd-logs.service`.

### Return to eMMC

Run the installer again and choose **Default eMMC**. It removes the project's mount configuration and its two journald drop-ins, leaving saved logs on the volume. Reboot to release the active binds. The `findmnt` commands below should then show no `system-logs` binds. They may return no rows or show other system mounts.

### Journal configuration

- `/etc/systemd/journald.conf.d/99-ugos-log-relocator.conf` sets the RAM defaults for every boot.
- `/run/systemd/journald.conf.d/99-ugos-log-volume.conf` enables persistent storage for the current boot only. It disappears on reboot.

The installer removes only drop-ins that match its own contents byte for byte. Volume setup stops if either file differs, even if only comments or formatting were changed. If another edit occupies a drop-in path while the installer is returning a saved copy, it reports where it kept that copy.

Check [systemd's configuration precedence](https://freedesktop.org/software/systemd/man/latest/journald.conf.html) if you have custom overrides. A later `Storage=persistent` setting can cause writes to eMMC before the volume mounts. A legacy `99-emmc.conf` can keep the journal in RAM after restoring the defaults.

### Verify the log mounts

Once the volume is mounted, wait for the helper to report that both bind mounts are verified in the current boot's journal. The timer retries every five minutes if the volume comes up late. Run the following with your selected path in `volume`. In `findmnt` output, `SOURCE` typically shows the filesystem device followed by the bind root in brackets, for example `/dev/sda1[/system-logs/var-log]`. Both mounts should show `rw` in `OPTIONS`. The two lines from each `stat` command should have matching device and inode numbers.

```bash
volume=/volume1
findmnt --mountpoint /var/log
findmnt --mountpoint /var/ugreen/log
sudo stat -Lc '%d:%i %n' /var/log "$volume/system-logs/var-log"
sudo stat -Lc '%d:%i %n' /var/ugreen/log "$volume/system-logs/ugreen-log"
```

### Verify persistent journal storage

Look for `Persistent journal verified on the selected volume.` in `sudo journalctl -b -u ugos-ssd-logs.service`. To inspect the journal directly on the selected volume, use the same `volume` variable as above.

```bash
sudo journalctl --directory="$volume/system-logs/var-log/journal/$(cat /etc/machine-id)" --list-boots
```

After another boot with persistent logging, the list should include the previous boot if its entries are still within the journal's retention limits.

## Measure log writes

Copy `measure-log-writes.sh` to a trusted, writable folder on the NAS outside both log trees and their backing directories on the volume. This keeps the report's own writes out of the measurement. Run it over SSH before or after relocating the logs. This command starts a one-hour measurement.

```bash
sudo bash ./measure-log-writes.sh -t 3600
```

Omit `-t` to enter the duration in seconds when prompted. The command prints a short summary and returns to the shell. On a NAS without kernel tracing, the output might look like this.

```text
Duration: 3600 seconds
/var/log -> /volume1/system-logs/var-log
/var/ugreen/log -> /volume1/system-logs/ugreen-log
Mode: Estimated file growth (excludes overwrites)
Report: /volume1/tools/log-writes-20261222-140000-AX1wL3.txt
```

**You can disconnect from SSH once the command succeeds and prints the report path.** The launcher waits up to ten seconds for the initial scan or trace setup. If it says the worker is still preparing, wait for `Started:` in the report before generating test traffic.

When run with `sudo` on UGOS, the script starts a [temporary systemd service](https://www.freedesktop.org/software/systemd/man/latest/systemd-run.html). The worker writes to a unique file beside the script, then exits. It doesn't install a timer or resume after a reboot. When running without root or systemd, it uses `nohup` and `setsid`, which depend on the host's logout policy.

When you reconnect, use `cat` with the printed path to read the report. A finished report ends with `Status: complete` and shows separate totals for each directory, even when they share a volume. If the worker detects a mount change or a measurement error, it records a failure. A report without a final status is still running or was interrupted.

### What the totals mean

The script uses Bash and standard Linux tools, including GNU `find`, `numfmt`, `findmnt` and `mountpoint`. It measures the two active log directories. Programs still writing through old file handles to the hidden eMMC directories are outside the sample. You can specify a mode alongside `-t` or let the script choose.

- **`--trace`** requires [bpftrace](https://bpftrace.org/docs/0.21) on a 64-bit kernel with BTF and syscall tracepoints. It counts bytes returned by successful `write`, `writev`, `pwrite64`, `pwritev` and `pwritev2` calls to regular files, including overwrites. It checks up to 32 parent directories per file. This is the default when bpftrace and kernel BTF are available.
- **`--growth`** is the fallback when bpftrace or kernel BTF is missing. It adds positive changes in file size between scans, usually about a second apart. Each tree counts a given device and inode once per scan, so renaming a file within the tree doesn't count it twice. Hard links across trees count in both. Sparse files, preallocation and files moved into a tree can inflate totals. Overwrites, truncation and short-lived files can hide writes.

The final growth scan starts at or after the requested deadline. Large trees can take longer to scan and include some later writes. If a trace fails, the report records the failure. Run again with `--growth` if tracing is unsupported on your NAS.

**Neither mode measures physical eMMC writes.** Memory-mapped updates, including much of journald's activity, can go undetected. A low total doesn't rule out heavy journal activity. Use the same mode for before-and-after comparisons.

## AI disclosure

These scripts were written using AI assistance from OpenAI GPT-6.2 Sol.
