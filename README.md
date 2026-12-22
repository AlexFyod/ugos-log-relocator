# ugos-log-relocator

Redirect UGOS Pro log writes to a storage volume or restore default eMMC logging.

## What it does

The script uses bind mounts so programs opening either log path use the selected volume once the mounts are active. It copies the directory layout, ownership, permissions, modification times, and supported ACLs and extended attributes. It creates empty placeholders for log files missing from the destination. Symlinks keep their existing targets, which can point outside the log tree. Earlier log contents stay where they were written. An active bind mount hides the original directory's contents at the system log path.

| UGOS Pro log path | Location on the selected volume |
| --- | --- |
| `/var/log` | `<volume>/system-logs/var-log` |
| `/var/ugreen/log` | `<volume>/system-logs/ugreen-log` |

A systemd timer reapplies the mounts after boot once the volume is available and its filesystem UUID matches. In volume mode, the script installs a journald drop-in that sets RAM storage with `RuntimeMaxUse=256M` and enables syslog forwarding. Settings in a later-sorting drop-in can take precedence. A reboot clears the in-memory journal. [systemd journal configuration and precedence](https://freedesktop.org/software/systemd/man/latest/journald.conf.html)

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

3. Enter the number for a mounted, writable Btrfs or ext4 volume under `/volume*`, choose **Default eMMC** to return file logging to eMMC, or choose **Cancel** to exit. Reboot when the script prompts you to apply a volume switch or return to eMMC.

Both `/var/log` and `/var/ugreen/log` must be directories. Volume setup rejects symlinks at either path. The volume root and its `system-logs` directory must be owned by root, with write access restricted to root. The installer rejects symlinks and separate mounts at `system-logs`, `var-log`, and `ugreen-log`. Keep both the original and destination log directories free of nested mounts.

Volume setup requires `getfacl` to check for default access control lists (ACLs) that could change who can read new logs. The `system-logs` directory must have no default ACL. If the installer needs to create it, the volume root must have no default ACL either.

An existing destination directory can keep its default ACL if it matches the source directory's default and the installer won't create any entries directly inside it. Otherwise, setup stops before copying either log tree. To inspect the directory named in the error, run `getfacl -d /volume1/system-logs` with the appropriate path.

The installer uses GNU `cp` to prepare the log directories. On GNU coreutils 9.2, it also uses GNU `tar` to preserve directory metadata.

After applying the mounts, the helper restarts rsyslog if it is running or still starting. If the restart fails, the timer retries it on the next run that verifies the selected volume and both bind mounts.

The helper also checks for writable log files that processes visible to it still have open on the previous filesystem. If it reports an old writable log handle, have the affected service reopen its logs or restart it after the mounts are active. To see the helper's messages for the current boot, run `sudo journalctl -b -u ugos-ssd-logs.service`.

### Return to eMMC

Run the installer again and choose **Default eMMC**. It removes the project's mount configuration. It also removes `/etc/systemd/journald.conf.d/99-ugos-log-relocator.conf` if the file matches the installer’s copy byte for byte. Volume setup stops if a file at that path differs, even if only comments or formatting were changed. If another edit occupies the drop-in path while the installer is returning a saved copy, the installer reports where it kept that copy. An existing `99-emmc.conf` or a custom journal override can keep the journal in RAM. After reboot, the `findmnt` commands below should show no `system-logs` binds. They may return no rows or show other system mounts.

### Verify the log mounts

Once the volume is mounted, wait for the helper to report that both bind mounts are verified in the current boot's journal. The timer retries every five minutes if the volume comes up late. Run the following with your selected path in `volume`. In `findmnt` output, `SOURCE` typically shows the filesystem device followed by the bind root in brackets, for example `/dev/sda1[/system-logs/var-log]`. Both mounts should show `rw` in `OPTIONS`. The two lines from each `stat` command should have matching device and inode numbers.

```bash
volume=/volume1
findmnt --mountpoint /var/log
findmnt --mountpoint /var/ugreen/log
sudo stat -Lc '%d:%i %n' /var/log "$volume/system-logs/var-log"
sudo stat -Lc '%d:%i %n' /var/ugreen/log "$volume/system-logs/ugreen-log"
```

## AI disclosure

This script was written using AI assistance from OpenAI GPT-6.2 Sol.
