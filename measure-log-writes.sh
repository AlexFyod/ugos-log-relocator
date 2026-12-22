#!/usr/bin/env bash
# Measure writes to the two UGOS log directories without changing their mounts.
# Run as: sudo bash measure-log-writes.sh [-t SECONDS] [--trace | --growth]
#
# Start at main() for the interactive flow. It creates a report and starts
# a second copy of this script with --worker. That copy samples the logs,
# appends the results to the same report and exits on its own.
#
# Neither mode measures physical writes to the storage device. Journald can
# update memory-mapped files without a write call or a change in file size.

# --- 1. Shared settings and command-line help ---

# Keep tool output predictable and new reports private.
set -euo pipefail
export LC_ALL=C
umask 077

# Array indices double as open directory descriptors. Keep 8 and 9 in sync
# with open_logs(), the trace program and the roots passed to GNU find.
paths=([8]=/var/log [9]=/var/ugreen/log)
suffixes=([8]=var-log [9]=ugreen-log)
totals=([8]=0 [9]=0)

# Report errors to the terminal during setup or to the report after launch.
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

# Show the public interface. The worker runs in a separate session.
usage() {
    cat <<'HELP'
Usage: sudo bash measure-log-writes.sh [-t SECONDS] [--trace | --growth]
  -t SECONDS  Positive whole seconds. Omit to enter the duration interactively.
  --trace     Require bpftrace to count bytes from successful write calls.
  --growth    Estimate file growth with GNU find, without kernel tracing.
By default, use tracing when bpftrace and kernel BTF are available.
The report is saved beside this script. You can disconnect after launch.
HELP
}

# --- 2. Identify and verify the live log mounts ---

# Read a descriptor's mount ID, which distinguishes binds on the same filesystem.
mount_id() {
    local key value
    while read -r key value _; do
        if [[ $key == mnt_id: ]]; then
            printf '%s\n' "$value"
            return 0
        fi
    done < "/proc/self/fdinfo/$1"
    return 1
}

# Pin both directories and record the exact mounts seen by this process.
open_logs() {
    local fd id inode
    for fd in 8 9; do
        [[ -d ${paths[fd]} && ! -L ${paths[fd]} ]] || fail "Expected a log directory at ${paths[fd]}."
    done
    # Keep a reference to each directory even if a new mount covers its path.
    exec 8</var/log 9</var/ugreen/log
    identities=()
    for fd in 8 9; do
        id=$(mount_id "$fd") || fail "No mount ID for ${paths[fd]}."
        inode=$(stat -Lc '%d:%i' "/proc/self/fd/$fd")
        identities[fd]="$id:$inode"
    done
    [[ ! /proc/self/fd/8 -ef /proc/self/fd/9 ]] || fail 'Both log paths resolve to the same directory.'
}

# Reject changed mounts and nested filesystems instead of mixing their results.
check_mounts() {
    local fd path id target
    for fd in 8 9; do
        path=${paths[fd]}
        # Open the current path on a temporary descriptor. The mount ID
        # catches a rebind, while -ef compares the device and inode.
        id=$(mount_id 3 3< "$path") || fail "Cannot inspect $path."
        [[ $id == "${identities[fd]%%:*}" && $path -ef /proc/self/fd/$fd ]] ||
            fail "$path changed during measurement. Run again."
    done
    # Field five is the mount point. A child mount could introduce writes
    # to another filesystem inside a tree reported as a single volume.
    while read -r _ _ _ _ target _; do
        case $target in
            /var/log/*|/var/ugreen/log/*) fail "Separate mount below a log path: $target" ;;
        esac
    done < /proc/self/mountinfo
}

# Prefer the visible UGOS path. Otherwise show the device and filesystem,
# looking up the writable upper layer when the system root uses OverlayFS.
location() {
    local fd=$1 volume dest id source fs target options upper rows
    for volume in /volume*; do
        dest="$volume/system-logs/${suffixes[fd]}"
        [[ ! -L $volume && ! -L $volume/system-logs && ! -L $dest &&
           $dest -ef /proc/self/fd/$fd ]] || continue
        if mountpoint -q -- "$volume"; then
            printf '%s\n' "$dest"
            return
        fi
    done

    # Before relocation, the log path may be part of the root filesystem.
    # If findmnt returns several rows, use the ID of the open directory.
    rows=$(findmnt -rn -T "${paths[fd]}" -o ID,SOURCE,FSTYPE,TARGET,OPTIONS) || return 1
    while read -r id source fs target options; do
        [[ $id == "${identities[fd]%%:*}" ]] || continue
        if [[ $fs == overlay && ,$options, =~ ,upperdir=([^,]+), ]]; then
            upper=${BASH_REMATCH[1]}
            if [[ -d $upper ]] && rows=$(findmnt -rn -T "$upper" -o SOURCE,FSTYPE,TARGET) &&
                [[ $rows != *$'\n'* ]]; then
                read -r source fs target <<< "$rows"
                fs="$fs, overlay upper layer"
            fi
        fi
        [[ $source != /dev/mmcblk* ]] || source="eMMC $source"
        printf '%s (%s on %s)\n' "$source" "$fs" "$target"
        return
    done <<< "$rows"
    return 1
}

# Keep the script's report out of both trees, including their volume paths.
check_report_directory() {
    local dir=$PWD
    while [[ -n $dir ]]; do
        if [[ $dir -ef /proc/self/fd/8 || $dir -ef /proc/self/fd/9 ]]; then
            fail 'Move the script outside both log trees so the report cannot count its own writes.'
        fi
        dir=${dir%/*}
    done
}

# --- 3. Trace logical writes with bpftrace ---

# Count successful write-family calls by tree, including in-place overwrites.
# The sleep child inherits descriptors 8 and 9. On a 64-bit kernel each entry
# in its file descriptor table is 8 bytes. Compare ancestor dentries so writes
# via either the bind or the original volume path count toward the same tree.
trace_writes() {
    local program input pid key value complete=0 linux= ugos= partial=0
    program=$(cat <<'BPF'
// Start counting when the sleep command supplied with -c goes to sleep.
// Only the timer probes filter by child PID. Writers can be any process.
tracepoint:syscalls:sys_enter_clock_nanosleep
/pid == cpid/
{
    $fds = (uint64)((struct task_struct *)curtask)->files->fdt->fd;
    $a = (struct file *)*(uint64 *)($fds + 8 * 8);
    $b = (struct file *)*(uint64 *)($fds + 9 * 8);
    @a = (uint64)$a->f_path.dentry;
    @b = (uint64)$b->f_path.dentry;
    // Mask off permissions and require two distinct directories.
    // 61440 is S_IFMT, 16384 is S_IFDIR and 32768 below is S_IFREG.
    if (@a && @b && @a != @b &&
        ($a->f_inode->i_mode & 61440) == 16384 &&
        ($b->f_inode->i_mode & 61440) == 16384) {
        @linux_bytes = sum(0);
        @ugos_bytes = sum(0);
        @running = 1;
        printf("READY\n");
    }
}

// Resolve the descriptor in the calling process at syscall entry.
// Ignore writes to pipes, sockets and other special files.
tracepoint:syscalls:sys_enter_write,
tracepoint:syscalls:sys_enter_writev,
tracepoint:syscalls:sys_enter_pwrite64,
tracepoint:syscalls:sys_enter_pwritev,
tracepoint:syscalls:sys_enter_pwritev2
/@running/
{
    $table = ((struct task_struct *)curtask)->files->fdt;
    if (args->fd < $table->max_fds) {
        $file = (struct file *)*(uint64 *)((uint64)$table->fd + args->fd * 8);
        if ((uint64)$file != 0 && ($file->f_inode->i_mode & 61440) == 32768) {
            $dir = $file->f_path.dentry->d_parent;
            $a = @a;
            $b = @b;
            $which = 0;
            $depth = 0;
            // Stop at either log root, a self-parenting filesystem root,
            // or the 32-directory limit. Deeper files may go uncounted.
            while ($depth < 32) {
                if ((uint64)$dir == $a) { $which = 1; break; }
                if ((uint64)$dir == $b) { $which = 2; break; }
                $next = $dir->d_parent;
                if ((uint64)$next == (uint64)$dir) { break; }
                $dir = $next;
                $depth++;
            }
            // Pair entry and return by thread. Two threads in the same
            // process can write to different log trees at the same time.
            if ($which) { @tree[tid] = $which; }
        }
    }
}

// Count the bytes actually accepted, including short writes. Ignore
// failed calls and calls that finished outside the sampling window.
tracepoint:syscalls:sys_exit_write,
tracepoint:syscalls:sys_exit_writev,
tracepoint:syscalls:sys_exit_pwrite64,
tracepoint:syscalls:sys_exit_pwritev,
tracepoint:syscalls:sys_exit_pwritev2
/@tree[tid]/
{
    if (@running && args->ret > 0) {
        if (@tree[tid] == 1) { @linux_bytes = sum(args->ret); }
        else { @ugos_bytes = sum(args->ret); }
    }
    delete(@tree[tid]);
}

// A normal end to the sleep distinguishes an idle sample from an
// interrupted trace. Both counters were initialized to zero at startup.
tracepoint:syscalls:sys_exit_clock_nanosleep
/pid == cpid && @running && args->ret == 0/
{
    @running = 0;
    @completed = 1;
}

// Leave only the two totals and the completion flag for Bash to parse.
END {
    clear(@tree);
    clear(@running);
    clear(@a);
    clear(@b);
}
BPF
)
    # Stream the readiness signal as soon as the probes are attached. A
    # command substitution would buffer it until the measurement ended.
    exec {input}< <(BPFTRACE_MISSING_PROBES=error bpftrace -q -B line -e "$program" -c "sleep $seconds" 2>&1)
    pid=$!
    while read -r key value; do
        if [[ $key == READY ]]; then
            printf 'Started: %(%FT%T%z)T\n' -1
            continue
        fi
        # Older bpftrace versions can warn and continue with only some
        # probes attached. A missing entry or exit would invalidate totals.
        if [[ $key != @* ]]; then
            [[ -n $key ]] || continue
            printf '%s %s\n' "$key" "$value" >&2
            case "${key,,} ${value,,}" in
                attaching\ *\ probes*) ;;
                *attach*|*skipping*probe*|*probe*not*found*) partial=1 ;;
            esac
            continue
        fi
        [[ $value =~ ^[0-9]+$ ]] || continue
        case $key in
            @linux_bytes:) linux=$value ;;
            @ugos_bytes:) ugos=$value ;;
            @completed:) complete=$value ;;
        esac
    done <&"$input"
    exec {input}<&-
    wait "$pid" || fail 'Tracing failed. Check bpftrace permissions and syscall tracepoint support.'
    # Missing counters indicate an incomplete trace, even on a clean exit.
    [[ $partial == 0 && $complete == 1 && -n $linux && -n $ugos ]] ||
        fail 'Incomplete trace. No totals are available.'
    totals[8]=$linux
    totals[9]=$ugos
}

# --- 4. Estimate file growth from successive snapshots ---

# GNU find emits only numeric metadata and the pinned root, never file names.
# Alternate two snapshots indexed by tree, device and inode to handle renames
# and count each hard-linked file once. The initial scan is the baseline.
snapshot() {
    # Namerefs let the caller swap the old and new arrays without copying them.
    local -n before=$1 after=$2
    local input pid root file size fd key delta
    after=()
    # -H follows only the descriptor links passed on the command line.
    # Each row holds the root (%H), device and inode (%D:%i), and size (%s).
    exec {input}< <(find -H /proc/self/fd/8 /proc/self/fd/9 -ignore_readdir_race -xdev \
        -type f -printf '%H %D:%i %s\n')
    pid=$!
    while read -r root file size; do
        fd=${root##*/}
        key="$fd:$file"
        [[ ! ${after[$key]+seen} ]] || continue
        after[$key]=$size
        if [[ $3 == count ]]; then
            # Count a newly observed file from zero. Truncation or deletion
            # must not subtract bytes already counted in an earlier interval.
            delta=$((size - ${before[$key]:-0}))
            if (( delta > 0 )); then
                totals[fd]=$((totals[fd] + delta))
            fi
        fi
    done <&"$input"
    exec {input}<&-
    # Reaching EOF on the pipe doesn't guarantee that find finished its scan.
    wait "$pid" || fail 'Could not scan all log files.'
}

# Use monotonic time so clock corrections and scan times don't add extra sleeps.
uptime_ticks() {
    local up
    read -r up _ < /proc/uptime
    # Convert uptime to hundredths of a second. Force base ten so a
    # leading zero never makes Bash interpret the value as octal.
    ticks=$((10#${up/./}))
}

# Sample positive file-size changes roughly once a second until the deadline.
measure_growth() {
    local -A first=() second=()
    local ticks deadline next remaining delay scan_start swap=0
    snapshot second first baseline
    printf 'Started: %(%FT%T%z)T\n' -1
    uptime_ticks
    deadline=$((ticks + seconds * 100))
    next=$((ticks + 100))
    while :; do
        remaining=$((next - ticks))
        if (( remaining > 0 )); then
            printf -v delay '%d.%02d' "$((remaining / 100))" "$((remaining % 100))"
            sleep "$delay"
        fi
        check_mounts
        uptime_ticks
        scan_start=$ticks
        if (( swap )); then
            snapshot second first count
        else
            snapshot first second count
        fi
        # Even if the scan ran past the deadline, files near the start of
        # the walk may still be missing the last writes of the interval.
        if (( scan_start >= deadline )); then break; fi
        swap=$((1 - swap))
        next=$((scan_start + 100))
        if (( next > deadline )); then next=$deadline; fi
        uptime_ticks
    done
}

# --- 5. Run the detached worker and finish the report ---

# Print each total in binary units, keeping the exact byte count alongside it.
print_total() {
    local fd=$1 bytes=${totals[$1]} size
    if (( bytes < 1024 )); then
        size="$bytes B"
    else
        size=$(numfmt --to=iec-i --suffix=B --round=nearest --format='%.2f' -- "$bytes")
        size="${size%???} ${size: -3} ($bytes bytes)"
    fi
    printf '  %-16s %s\n' "${paths[fd]}" "$size"
}

# The detached worker records failures in the report, never as zero writes.
measure() {
    local seconds=$1 mode=$2
    # Record unexpected exits until both totals and the completion marker
    # have been written. The success path removes this trap.
    trap 'printf "\nStatus: failed (exit %d)\n" "$?"' EXIT
    printf 'Worker PID: %d\n' "$BASHPID"
    open_logs
    # UGOS may have mounted a volume between the initial summary and startup.
    [[ ${identities[8]} == "$3" && ${identities[9]} == "$4" ]] ||
        fail 'The log mounts changed before the measurement started.'
    check_mounts
    if [[ $mode == trace ]]; then
        printf 'Memory-mapped writes and physical device traffic are excluded.\n'
        trace_writes
    else
        printf 'Growth can miss overwrites, preallocated files and short-lived logs.\n'
        measure_growth
    fi
    check_mounts
    printf 'Finished: %(%FT%T%z)T\n\n' -1
    if [[ $mode == trace ]]; then
        printf 'Logical bytes written\n'
    else
        printf 'Estimated file growth\n'
    fi
    print_total 8
    print_total 9
    printf '\nStatus: complete\n'
    trap - EXIT
}

# Reopen only the private file created by this invocation before writing results.
worker() {
    [[ $# == 6 && $3 =~ ^[1-9][0-9]{0,14}$ && ( $4 == growth || $4 == trace ) ]] ||
        fail 'Invalid measurement request.'
    local report=$1 identity=$2
    shift 2
    [[ $report == log-writes-*.txt && $report != */* && -f $report && ! -L $report ]]
    # Compare the opened file's device and inode with the launcher's copy
    # before redirecting both output streams. A filename can be reused.
    exec 4>>"$report"
    [[ $(stat -Lc '%d:%i' /proc/self/fd/4) == "$identity" ]]
    exec >&4 2>&1
    measure "$@"
}

# --- 6. Launch the measurement from the SSH session ---

# Use an independent transient system service on UGOS, outside the SSH login
# session. Without systemd, detach from the terminal with nohup and setsid.
launch() {
    local -a command=("$BASH" "./${script##*/}" --worker "$@")
    if [[ $EUID == 0 && -d /run/systemd/system ]] && command -v systemd-run >/dev/null; then
        # Wait for the worker to start. Systemd then owns its lifetime and
        # --collect releases the transient unit even if the worker fails.
        systemd-run --quiet --collect --property=Type=exec --working-directory="$PWD" -- "${command[@]}"
    else
        # Release the terminal and all three standard streams so SSH can close.
        nohup setsid --fork "${command[@]}" </dev/null >/dev/null 2>&1
    fi
}

# A successful fork alone doesn't mean the baseline or trace is ready.
# Slow initialization can continue after the launcher disconnects.
wait_for_start() {
    local attempt
    for ((attempt=0; attempt<100; attempt++)); do
        if grep -qE '^(Started|Status):' /proc/self/fd/4; then
            if grep -q '^Status: failed' /proc/self/fd/4; then return 1; fi
            return 0
        fi
        sleep 0.1
    done
    if ! grep -q '^Worker PID:' /proc/self/fd/4; then
        printf 'Status: worker startup unconfirmed\n' >&4
        return 1
    fi
    printf 'Worker still preparing. Check the report for the Started line before testing.\n' >&2
}

# Parse and validate before detaching, including the interactive duration.
main() {
    local seconds= mode=auto script report identity stamp label fd unit=seconds failed=0
    local -a locations
    while (( $# )); do
        case $1 in
            -h|--help) usage; return ;;
            -t)
                [[ -n ${2-} && -z $seconds ]] || fail 'Supply one duration in seconds after -t.'
                seconds=$2
                shift ;;
            --growth|--trace)
                [[ $mode == auto ]] || fail 'Choose one measurement mode.'
                mode=${1#--} ;;
            *) fail "Unknown option: $1. See --help." ;;
        esac
        shift
    done
    if [[ -z $seconds ]]; then
        read -r -p 'Measurement duration in seconds: ' seconds || fail 'Duration required.'
    fi
    # Strip leading zeros before Bash arithmetic and leave room for the
    # conversion to hundredths of a second in measure_growth().
    [[ $seconds =~ ^0*([1-9][0-9]{0,14})$ ]] || fail 'Enter a positive whole number of seconds.'
    seconds=${BASH_REMATCH[1]}
    [[ $seconds != 1 ]] || unit=second

    # Only automatic mode may choose the estimate when tracing is unavailable.
    if [[ $mode == auto ]]; then
        mode=growth
        if command -v bpftrace >/dev/null && [[ -r /sys/kernel/btf/vmlinux ]]; then
            mode=trace
        fi
    fi
    if [[ $mode == trace ]]; then
        command -v bpftrace >/dev/null && [[ -r /sys/kernel/btf/vmlinux ]] ||
            fail 'Tracing requires bpftrace and kernel BTF. Try --growth.'
        label='Logical writes (bpftrace, excludes mmap)'
    else
        label='Estimated file growth (excludes overwrites)'
    fi

    # Resolve symlinks so reports go beside the actual script regardless
    # of the directory where the SSH user ran the command.
    script=$(readlink -f -- "${BASH_SOURCE[0]}")
    cd -- "${script%/*}/"
    open_logs
    check_report_directory
    for fd in 8 9; do
        locations[fd]=$(location "$fd") || fail "Could not identify the mount for ${paths[fd]}."
    done
    check_mounts

    # The timestamp makes reports sortable. mktemp keeps simultaneous
    # measurements separate even when they start in the same second.
    printf -v stamp '%(%Y%m%d-%H%M%S)T' -1
    report=$(mktemp "log-writes-$stamp-XXXXXX.txt") || fail 'Cannot create a report beside the script.'
    exec 4>>"$report"
    [[ -f /proc/self/fd/4 && -O /proc/self/fd/4 && ! -s /proc/self/fd/4 && ! -L $report ]] ||
        fail 'Unexpected report file.'
    identity=$(stat -Lc '%d:%i' /proc/self/fd/4)
    {
        printf 'Duration: %s %s\n' "$seconds" "$unit"
        printf '%s -> %s\n' "${paths[8]}" "${locations[8]}" "${paths[9]}" "${locations[9]}"
        printf 'Mode: %s\n' "$label"
    } >&4
    cat /proc/self/fd/4

    # Pass the report identity and both mount identities to the worker.
    # It checks all three before taking a sample.
    if ! launch "$report" "$identity" "$seconds" "$mode" "${identities[8]}" "${identities[9]}"; then
        printf 'Status: failed to launch\n' >&4
        failed=1
    elif ! wait_for_start; then
        failed=1
    fi
    # Let the worker open the private report before handing it to the SSH
    # user. Linux can deny root a second open in a shared sticky directory.
    if [[ $EUID == 0 && ${SUDO_UID-} =~ ^[0-9]+$ && ${SUDO_GID-} =~ ^[0-9]+$ ]]; then
        chown -- "$SUDO_UID:$SUDO_GID" /proc/self/fd/4
    fi
    [[ $report -ef /proc/self/fd/4 ]] || fail 'The report path changed during launch.'
    (( failed == 0 )) || fail "Worker failed. See $PWD/$report"
    printf 'Report: %s/%s\n' "${PWD%/}" "$report"
}

# The private worker entry point skips prompting and never launches a new job.
if [[ ${1-} == --worker ]]; then
    shift
    worker "$@"
else
    main "$@"
fi
