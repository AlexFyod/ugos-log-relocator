# ugos-log-relocator

Redirect UGOS Pro log writes to a storage volume or restore default eMMC logging.

## What it does

The script uses bind mounts to keep the original log paths while storing new file logs on the volume you select. Existing log files stay where they were written.

| UGOS Pro log path | Location on the selected volume |
| --- | --- |
| `/var/log` | `<volume>/system-logs/var-log` |
| `/var/ugreen/log` | `<volume>/system-logs/ugreen-log` |

A systemd timer reapplies the mounts after boot once the volume is available and its filesystem UUID matches. In volume mode, the script keeps the systemd journal in RAM and enables forwarding to syslog. A reboot clears the in-memory journal. [systemd journal storage options](https://freedesktop.org/software/systemd/man/latest/journald.conf.html#Storage=)

## Why I wrote it

I wrote this for my UGREEN NASync DXP4800 GT, which runs UGOS Pro from its built-in 64 GB eMMC system disk. [UGREEN product specifications](https://ai.ugreen.com/products/ugreen-nasync-dxp4800-gt-4-bay-nas-storage)

The NAND flash in eMMC wears with each program/erase cycle. Redirecting recurring log writes reduces that wear and can help the eMMC last longer. The benefit depends on how much of the NAS's eMMC write workload comes from those logs. [KIOXIA technical brief on flash endurance](https://americas.kioxia.com/content/dam/kioxia/en-us/business/memory/mlc-nand/asset/KIOXIA_TBW_WAF_NAND_Endurance_Technical_Brief.pdf)

On one heavily loaded DXP2800 running UGOS Pro, kernel tracing attributed most writes on the eMMC system partition to the persistent systemd journal. Keeping the journal in RAM sharply reduced those writes on that unit, while plain-text logs continued to be written. [Original DXP2800 report on Reddit](https://www.reddit.com/r/UgreenNASync/comments/1wt9kmg/the_soldered_boot_emmc_in_base_dxp_models_can/) · [UGOS Pro measurements reported to systemd](https://github.com/systemd/systemd/issues/40262)

UGOS still writes to eMMC, and file logs can land there during boot before the selected volume is ready.

## Usage

1. Enable SSH on the NAS, copy `setup-ugos-ssd-logs.sh` to it, and sign in over SSH with an administrator account. [UGREEN's SSH guide](https://support.ugnas.com/detail/article/en-US/481)
2. From the directory containing the script, run it with Bash.

   ```bash
   sudo bash ./setup-ugos-ssd-logs.sh
   ```

3. Enter the number for a mounted, writable Btrfs or ext4 volume under `/volume*`, choose **Default eMMC** to restore normal logging, or choose **Cancel** to exit. Reboot when the script prompts you to apply a volume switch or return to eMMC.

To check that both directories are redirected after setup or reboot, run the following once your chosen volume is mounted. The `SOURCE` column should point to the selected volume's `system-logs` subdirectories.

```bash
findmnt --mountpoint /var/log
findmnt --mountpoint /var/ugreen/log
```

## AI disclosure

This script was written using AI assistance from OpenAI GPT-6.2 Sol.
