#!/usr/bin/env bash
# UGREEN UGOS Pro: redirect /var/log and /var/ugreen/log to a mounted
# storage volume, or restore the default system storage (eMMC).
# Run as: sudo bash setup-ugos-ssd-logs.sh
# This is an unofficial, reversible configuration.

# Stage 1. Initialize the installer and check prerequisites
# Set Bash's error handling, define the installed paths, and check root access
# and the tools needed for both volume setup and eMMC restore.
set -euo pipefail
umask 022

# Keep these names for compatibility with existing installations.
UUID_FILE=/etc/ugos-ssd-logs.uuid
MOUNT_SCRIPT=/usr/local/sbin/ugos-ssd-logs.sh
SERVICE_FILE=/etc/systemd/system/ugos-ssd-logs.service
TIMER_FILE=/etc/systemd/system/ugos-ssd-logs.timer
JOURNAL_FILE=/etc/systemd/journald.conf.d/99-emmc.conf
# Each pair maps a system log path to a directory name under system-logs.
LOG_PAIRS=(/var/ugreen/log:ugreen-log /var/log:var-log)

# Print an informational message to standard output.
info() { printf '[INFO] %s\n' "$*"; }

# Print an error to standard error and exit with status 1.
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || fail 'Run this installer with sudo.'
for bin in findmnt mountpoint stat systemctl flock cmp rm; do
    command -v "$bin" >/dev/null 2>&1 || fail "Required command not found: $bin"
done

# Helpers for destination selection, mount checks, and eMMC restore.
# The boot helper also uses the volume, directory, and mount identity checks.

# Return a UUID for an exact mountpoint on a writable Btrfs or ext4 filesystem.
volume_uuid() {
    local path=$1 metadata fs uuid options
    [[ -d $path && ! -L $path ]] && mountpoint -q -- "$path" || return 1
    metadata=$(findmnt -rn -M "$path" -o FSTYPE,UUID,OPTIONS) || return 1
    [[ $metadata != *$'\n'* ]] || return 1
    read -r fs uuid options <<< "$metadata"
    [[ $fs == btrfs || $fs == ext4 ]] || return 1
    [[ -n $uuid && ,$options, == *,rw,* ]] || return 1
    printf '%s\n' "$uuid"
}

# Prompt for a destination and record its path and UUID. An empty path selects eMMC.
choose_destination() {
    local path uuid choice
    local -a choices=('Default eMMC')
    local -A uuids=()
    local PS3='Select log storage by number: '

    for path in /volume*; do
        if uuid=$(volume_uuid "$path"); then
            choices+=("$path")
            uuids["$path"]=$uuid
        fi
    done

    select choice in "${choices[@]}" 'Cancel'; do
        case $choice in
            'Default eMMC') VOLUME=; return 0 ;;
            'Cancel') return 1 ;;
            '') printf 'Enter a number from the menu.\n' >&2 ;;
            *) VOLUME=$choice; VOLUME_UUID=${uuids[$choice]}; return 0 ;;
        esac
    done
    return 1
}

# Accept a missing path or an ordinary directory for log storage.
# Reject symlinks and separate mountpoints.
log_directory_ok() {
    local path=$1
    [[ ! -L $path ]] || return 1
    [[ ! -e $path ]] || { [[ -d $path ]] && ! mountpoint -q -- "$path"; }
}

# Compare device and inode numbers to identify the same directory.
same_directory() {
    local src_id dst_id
    src_id=$(stat -Lc '%d:%i' -- "$1") &&
        dst_id=$(stat -Lc '%d:%i' -- "$2") && [[ $src_id == "$dst_id" ]]
}

# Match a live bind to a log directory on any mounted /volume*, including a
# previous destination when a new UUID is staged for reboot.
managed_mount() {
    local src=$1 suffix=$2 path
    for path in /volume*; do
        [[ -d $path && ! -L $path ]] && mountpoint -q -- "$path" || continue
        log_directory_ok "$path/system-logs" && log_directory_ok "$path/system-logs/$suffix" || continue
        [[ -d $path/system-logs/$suffix ]] && same_directory "$src" "$path/system-logs/$suffix" && return 0
    done
    return 1
}

# Check both live log paths. Switching away from a managed bind mount
# requires a reboot. Volume setup stops if it finds an unrelated mount.
inspect_mounts() {
    local pair src suffix
    REBOOT_REQUIRED=0
    for pair in "${LOG_PAIRS[@]}"; do
        src=${pair%%:*}
        suffix=${pair#*:}
        [[ -z $VOLUME || -d $src ]] || fail "Missing source directory: $src"
        mountpoint -q -- "$src" || continue
        if [[ -n $VOLUME ]] && same_directory "$src" "$LOG_ROOT/$suffix" 2>/dev/null; then
            continue
        fi
        if managed_mount "$src" "$suffix"; then
            REBOOT_REQUIRED=1
        elif [[ -n $VOLUME ]]; then
            fail "Unexpected mount at $src."
        fi
    done
}

# Print the journald drop-in used for volume logging.
journal_settings() {
    cat <<'JOURNAL'
[Journal]
Storage=volatile
RuntimeMaxUse=256M
ForwardToSyslog=yes
JOURNAL
}

# Check for a regular drop-in with settings that exactly match the installer's.
owns_journal_settings() {
    [[ -f $JOURNAL_FILE && ! -L $JOURNAL_FILE ]] && cmp -s -- "$JOURNAL_FILE" <(journal_settings)
}

# Stop the installer's timer and service if installed.
stop_redirection() {
    if [[ -f $TIMER_FILE ]]; then
        systemctl stop "${TIMER_FILE##*/}"
    fi
    if [[ -f $SERVICE_FILE ]]; then
        systemctl stop "${SERVICE_FILE##*/}"
    fi
}

# Remove redirection for eMMC restore and report if a reboot is needed.
restore_emmc() {
    # Existing binds disappear at reboot, after services release their log files.
    inspect_mounts
    if [[ -e $TIMER_FILE || -e $SERVICE_FILE || -e $MOUNT_SCRIPT || -e $UUID_FILE ]]; then
        stop_redirection
        if [[ -f $TIMER_FILE ]]; then
            systemctl disable "${TIMER_FILE##*/}"
        fi
        if owns_journal_settings; then
            rm -f -- "$JOURNAL_FILE"
        fi
        rm -f -- "$TIMER_FILE" "$SERVICE_FILE" "$MOUNT_SCRIPT" "$UUID_FILE"
        systemctl daemon-reload
        REBOOT_REQUIRED=1
    fi
    if (( REBOOT_REQUIRED )); then
        info 'Default eMMC logging is selected. Reboot the NAS to apply it.'
    else
        info 'Default eMMC logging is selected.'
    fi
}

# Stage 2. Choose the log destination and lock the installer
# List eligible /volume* mountpoints alongside default eMMC and Cancel.
# Take the lock after the choice so only one installer changes the setup.
if ! choose_destination; then
    info 'Cancelled. No changes were made.'
    exit 0
fi

exec 9>/run/ugos-ssd-logs.lock
flock -n 9 || fail 'Another installer is already running.'
LOG_ROOT=${VOLUME:+$VOLUME/system-logs}

# Stage 3. Restore default eMMC logging when selected
# Remove the installed redirection and its matching journal override. Any live
# bind mounts are released at reboot, after services close their log files.
if [[ -z $VOLUME ]]; then
    restore_emmc
    exit 0
fi

# Stage 4. Validate the selected volume and current log mounts
# Recheck the UUID from the menu and check for conflicting mounts or a custom
# journal drop-in before preparing the destination.
for bin in cp mount systemd-analyze install chown chmod mkdir mktemp mv; do
    command -v "$bin" >/dev/null 2>&1 || fail "Required command not found: $bin"
done
[[ $(cp --help 2>&1) == *--attributes-only* ]] || \
    fail 'GNU cp with --attributes-only is required to preserve log layouts without copying log contents.'

[[ $(volume_uuid "$VOLUME") == "$VOLUME_UUID" ]] || fail "The mounted filesystem at $VOLUME changed. Select the volume again."
if [[ -e $JOURNAL_FILE || -L $JOURNAL_FILE ]]; then
    owns_journal_settings || fail "Existing journal drop-in has custom settings: $JOURNAL_FILE"
fi
for path in "$LOG_ROOT" "$LOG_ROOT/ugreen-log" "$LOG_ROOT/var-log"; do
    log_directory_ok "$path" || fail "Expected a regular directory at $path."
done
inspect_mounts
info "Verified volume at $VOLUME (UUID: $VOLUME_UUID)"

# Stage 5. Prepare the log directories on the selected volume
# Set up both destinations before installing the boot helper.

# Copy the log layout and metadata, creating empty file placeholders.
prepare_dir() {
    local src=$1 dst=$2
    if [[ -d $dst ]] && same_directory "$src" "$dst"; then
        info "$src already uses the selected destination."
        return
    fi
    mkdir -p "$dst"
    chown --reference="$src" "$dst"
    chmod --reference="$src" "$dst"
    cp -a --attributes-only --no-clobber "$src/." "$dst/"
    info "Prepared $VOLUME/$dst"
}

# Use the mounted filesystem as the working directory to keep relative writes
# on that filesystem even if the volume is detached during setup.
(
    cd -- "$VOLUME"
    [[ $(volume_uuid "$VOLUME") == "$VOLUME_UUID" ]] && same_directory . "$VOLUME" || \
        fail "The mounted filesystem at $VOLUME changed. Select the volume again."
    for path in system-logs system-logs/ugreen-log system-logs/var-log; do
        log_directory_ok "$path" || fail "Expected a regular directory at $VOLUME/$path."
    done
    for pair in "${LOG_PAIRS[@]}"; do
        prepare_dir "${pair%%:*}" "system-logs/${pair#*:}"
    done
)

# Stage 6. Install the mount helper and save the volume UUID
# Prepare the helper and UUID in temporary files, then check the helper's
# syntax. At runtime the helper checks the UUID before applying either bind.
install -d -m 755 /usr/local/sbin
temp_helper=$(mktemp "$MOUNT_SCRIPT.XXXXXX")
temp_uuid=
trap 'rm -f -- "$temp_helper" ${temp_uuid:+"$temp_uuid"}' EXIT
temp_uuid=$(mktemp "$UUID_FILE.XXXXXX")
{
    printf '#!/usr/bin/env bash\nset -euo pipefail\nVOLUME=%q\n' "$VOLUME"
    declare -f volume_uuid log_directory_ok same_directory
    cat <<'MOUNT_HELPER'
UUID_FILE="/etc/ugos-ssd-logs.uuid"

if [[ ! -s "$UUID_FILE" ]]; then
    echo 'ERROR: Volume UUID configuration is missing.' >&2
    exit 1
fi

# UGOS mounts the volume dynamically; don't mount anything too early.
if ! mountpoint -q -- "$VOLUME"; then
    echo "$VOLUME is not mounted yet; will retry on the next timer run."
    exit 0
fi

EXPECTED_UUID=$(< "$UUID_FILE")
if [[ $(volume_uuid "$VOLUME") != "$EXPECTED_UUID" ]]; then
    echo "ERROR: Unexpected or read-only filesystem at $VOLUME; refusing to bind logs." >&2
    exit 1
fi

LOG_ROOT="$VOLUME/system-logs"
for path in "$LOG_ROOT" "$LOG_ROOT/ugreen-log" "$LOG_ROOT/var-log"; do
    if ! log_directory_ok "$path"; then
        echo "ERROR: Expected a regular directory at $path." >&2
        exit 1
    fi
done

CHANGED=0

# Bind the selected directory over the system log path. Accept an existing
# correct bind and reject a conflicting mount.
bind_log_dir() {
    local src=$1 dst=$2
    [[ -d $src && -d $dst ]] || {
        echo "ERROR: Missing source or destination: $src -> $dst" >&2
        return 1
    }

    if mountpoint -q "$src"; then
        if same_directory "$src" "$dst"; then
            echo "Already redirected: $src"
            return 0
        fi
        echo "ERROR: Unexpected mount at $src; refusing to stack mounts." >&2
        return 1
    fi

    mount --bind "$dst" "$src"
    CHANGED=1
    echo "Redirected: $src -> $dst"
}

bind_log_dir /var/ugreen/log "$LOG_ROOT/ugreen-log"
bind_log_dir /var/log "$LOG_ROOT/var-log"

# Ensure rsyslog reopens its file outputs after a new bind mount.
if (( CHANGED )) && systemctl is-active --quiet rsyslog.service; then
    systemctl try-restart rsyslog.service
fi

echo 'Volume log mount check completed.'
MOUNT_HELPER
} > "$temp_helper"
bash -n "$temp_helper"
chmod 755 "$temp_helper"
printf '%s\n' "$VOLUME_UUID" > "$temp_uuid"

# Stop the previous units and recheck the live mounts before installing.
stop_redirection
inspect_mounts
mv -fT -- "$temp_helper" "$MOUNT_SCRIPT"
mv -fT -- "$temp_uuid" "$UUID_FILE"

# Stage 7. Configure systemd and journald
# Create a service to run the helper and a timer to check the mounts at boot
# and retry periodically. Keep the journal in RAM with syslog forwarding.
cat > "$SERVICE_FILE" <<'SERVICE'
[Unit]
Description=Redirect UGOS and Linux logs to a storage volume
After=storage_serv.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ugos-ssd-logs.sh
SERVICE

cat > "$TIMER_FILE" <<'TIMER'
[Unit]
Description=Check UGOS and Linux log mounts

[Timer]
OnBootSec=30s
OnUnitInactiveSec=5min
AccuracySec=10s
Unit=ugos-ssd-logs.service

[Install]
WantedBy=timers.target
TIMER

install -d -m 755 /etc/systemd/journald.conf.d
journal_settings > "$JOURNAL_FILE"

# Stage 8. Activate the setup and verify the mounts
# Validate the units. If logs are still mounted from another volume, enable
# the timer for the next boot. Otherwise start it now and check both mounts.
systemd-analyze verify "$SERVICE_FILE" "$TIMER_FILE"

systemctl daemon-reload
if (( REBOOT_REQUIRED )); then
    systemctl enable "${TIMER_FILE##*/}"
    info "$VOLUME is selected. Reboot the NAS to switch the active log mounts."
    exit 0
fi

systemctl restart systemd-journald.service
systemctl enable --now ugos-ssd-logs.timer
systemctl start ugos-ssd-logs.service

for pair in "${LOG_PAIRS[@]}"; do
    src=${pair%%:*}
    suffix=${pair#*:}
    dst="$LOG_ROOT/$suffix"
    same_directory "$src" "$dst" || \
        fail "Final verification failed for $src"
    findmnt --mountpoint "$src"
done

info "Installation complete. Both log directories now use $VOLUME."
info 'The systemd journal uses RAM. Boot-time remounts are handled by ugos-ssd-logs.timer.'
info 'Reboot later to verify that UGOS recreates both mounts automatically.'
