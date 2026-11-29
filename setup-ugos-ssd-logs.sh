#!/usr/bin/env bash
# UGREEN UGOS Pro: redirect /var/log and /var/ugreen/log to a mounted
# storage volume, or restore the default system storage (eMMC).
# Run as: sudo bash setup-ugos-ssd-logs.sh
# This is an unofficial, reversible configuration.
set -euo pipefail
umask 022

# Keep these names for compatibility with existing installations.
UUID_FILE=/etc/ugos-ssd-logs.uuid
MOUNT_SCRIPT=/usr/local/sbin/ugos-ssd-logs.sh
SERVICE_FILE=/etc/systemd/system/ugos-ssd-logs.service
TIMER_FILE=/etc/systemd/system/ugos-ssd-logs.timer
JOURNAL_FILE=/etc/systemd/journald.conf.d/99-emmc.conf
LOG_PAIRS=(/var/ugreen/log:ugreen-log /var/log:var-log)

info() { printf '[INFO] %s\n' "$*"; }
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || fail 'Run this installer with sudo.'
for bin in findmnt mountpoint stat systemctl flock cmp rm; do
    command -v "$bin" >/dev/null 2>&1 || fail "Required command not found: $bin"
done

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

log_directory_ok() {
    local path=$1
    [[ ! -L $path ]] || return 1
    [[ ! -e $path ]] || { [[ -d $path ]] && ! mountpoint -q -- "$path"; }
}

same_directory() {
    local src_id dst_id
    src_id=$(stat -Lc '%d:%i' -- "$1") &&
        dst_id=$(stat -Lc '%d:%i' -- "$2") && [[ $src_id == "$dst_id" ]]
}

# Identify an existing bind even when a previous run already staged a new UUID.
managed_mount() {
    local src=$1 suffix=$2 path
    for path in /volume*; do
        [[ -d $path && ! -L $path ]] && mountpoint -q -- "$path" || continue
        log_directory_ok "$path/system-logs" && log_directory_ok "$path/system-logs/$suffix" || continue
        [[ -d $path/system-logs/$suffix ]] && same_directory "$src" "$path/system-logs/$suffix" && return 0
    done
    return 1
}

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

journal_settings() {
    cat <<'JOURNAL'
[Journal]
Storage=volatile
RuntimeMaxUse=256M
ForwardToSyslog=yes
JOURNAL
}

owns_journal_settings() {
    [[ -f $JOURNAL_FILE && ! -L $JOURNAL_FILE ]] && cmp -s -- "$JOURNAL_FILE" <(journal_settings)
}

stop_redirection() {
    if [[ -f $TIMER_FILE ]]; then
        systemctl stop "${TIMER_FILE##*/}"
    fi
    if [[ -f $SERVICE_FILE ]]; then
        systemctl stop "${SERVICE_FILE##*/}"
    fi
}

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

if ! choose_destination; then
    info 'Cancelled. No changes were made.'
    exit 0
fi

exec 9>/run/ugos-ssd-logs.lock
flock -n 9 || fail 'Another installer is already running.'
LOG_ROOT=${VOLUME:+$VOLUME/system-logs}

if [[ -z $VOLUME ]]; then
    restore_emmc
    exit 0
fi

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

# Prepare volume directories without copying historical log contents.
# GNU cp --attributes-only preserves directory structure, ownership,
# permissions, symlinks and empty file placeholders that services may need.
# Existing log files are never overwritten.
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

# Hold the mounted directory as cwd while writing so a later detach cannot
# redirect these relative paths into an unmounted directory on system storage.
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

# Mount helper installed for the timer to run on each boot.
# It checks the actual mounted UUID, so changing /dev/mapper names is safe.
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

stop_redirection
inspect_mounts
mv -fT -- "$temp_helper" "$MOUNT_SCRIPT"
mv -fT -- "$temp_uuid" "$UUID_FILE"

# Delayed retries allow UGOS to mount the selected volume dynamically.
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

# Systemd journal in tmpfs (RAM), with traditional syslog forwarding kept on.
install -d -m 755 /etc/systemd/journald.conf.d
journal_settings > "$JOURNAL_FILE"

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

# Verify both paths really refer to the selected volume directories.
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
