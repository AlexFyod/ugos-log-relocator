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
JOURNAL_FILE=/etc/systemd/journald.conf.d/99-ugos-log-relocator.conf
# This later-sorting override disappears at reboot, before UGOS mounts storage.
VOLUME_JOURNAL=/run/systemd/journald.conf.d/99-ugos-log-volume.conf
RAM_RESTART_PENDING=/run/ugos-ssd-logs-journal-pending
LEGACY_JOURNAL_FILE=/etc/systemd/journald.conf.d/99-emmc.conf
RSYSLOG_PENDING=/run/ugos-ssd-logs-rsyslog-pending
STALE_WRITERS=/run/ugos-ssd-logs-stale-writers
MOUNT_RECORD=/run/ugos-ssd-logs-mounts
# Each pair maps a system log path to a directory name under system-logs.
LOG_PAIRS=(/var/ugreen/log:ugreen-log /var/log:var-log)

# Print an informational message to standard output.
info() { printf '[INFO] %s\n' "$*"; }

# Print a warning to standard error.
warn() { printf '[WARN] %s\n' "$*" >&2; }

# Print an error to standard error and exit with status 1.
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

# Detect rsyslog during startup as well as after it has signalled readiness.
rsyslog_running() {
    local state
    state=$(systemctl show --property=ActiveState --value rsyslog.service) || return 2
    case $state in
        active|reloading|activating) return 0 ;;
        inactive|failed|deactivating|maintenance) return 1 ;;
        *) return 2 ;;
    esac
}

[[ $EUID -eq 0 ]] || fail 'Run this installer with sudo.'
for bin in findmnt mountpoint stat systemctl flock cmp rm cp install mktemp mv mkdir rmdir ln; do
    command -v "$bin" >/dev/null 2>&1 || fail "Required command not found: $bin"
done

# Helpers for destination selection, mount checks, and eMMC restore.
# The boot helper also uses the volume, directory, and mount identity checks.

# Return the UUID of a writable data volume, optionally checking a pinned mount ID.
volume_uuid() {
    local path=$1 pinned_id=${2-} metadata mount_id fs uuid options
    [[ -d $path && ! -L $path ]] && mountpoint -q -- "$path" || return 1
    metadata=$(findmnt -rn -M "$path" -o ID,FSTYPE,UUID,OPTIONS) || return 1
    [[ $metadata != *$'\n'* ]] || return 1
    read -r mount_id fs uuid options <<< "$metadata"
    if [[ -n $pinned_id ]]; then
        # The selected path must still reach the pinned mount after findmnt returns.
        [[ $mount_id == "$pinned_id" && $(fd_mount_id 3 3< "$path") == "$pinned_id" ]] || return 1
    fi
    [[ $fs == btrfs || $fs == ext4 ]] || return 1
    [[ -n $uuid && ,$options, == *,rw,* ]] || return 1
    printf '%s\n' "$uuid"
}

# Read the kernel mount ID of an open descriptor in this process.
fd_mount_id() {
    local field value
    while read -r field value _; do
        if [[ $field == mnt_id: ]]; then
            printf '%s\n' "$value"
            return 0
        fi
    done < "/proc/self/fdinfo/$1"
    return 1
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

# Choose how long to keep the journal, independently of plain-text log storage.
choose_journal() {
    local choice COLUMNS=1 PS3='Select journal storage by number: '
    local ram='RAM (256M, cleared on reboot)' disk="$VOLUME (512M, persistent)"
    printf '\nWhere should the systemd journal be stored?\n' >&2
    select choice in "$ram" "$disk" 'Cancel'; do
        case $choice in
            "$ram") JOURNAL_MODE=volatile; return 0 ;;
            "$disk") JOURNAL_MODE=persistent; return 0 ;;
            'Cancel') return 1 ;;
            *) printf 'Enter a number from the menu.\n' >&2 ;;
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

# Require root control of the directories that contain the bind sources.
trusted_parent() {
    local metadata owner mode
    metadata=$(stat -Lc '%u %a' -- "$1") || return 1
    read -r owner mode <<< "$metadata"
    [[ $owner == 0 && $mode =~ ^[0-7]{1,4}$ ]] && (( (8#$mode & 022) == 0 ))
}

# Compare device and inode numbers to identify the same directory.
same_directory() {
    local src_id dst_id
    src_id=$(stat -Lc '%d:%i' -- "$1") &&
        dst_id=$(stat -Lc '%d:%i' -- "$2") && [[ $src_id == "$dst_id" ]]
}

# Verify that an exact, unstacked mount allows writes through its target.
writable_mount() {
    local options
    options=$(findmnt -rn -M "$1" -o OPTIONS) || return 1
    [[ $options != *$'\n'* && ,$options, == *,rw,* && ,$options, != *,ro,* ]]
}

# Refuse to copy into or cover separate mounts below either log tree.
check_nested_log_mounts() {
    local log_root=$1 pair source destination table target path
    local -a paths=()
    for pair in "${LOG_PAIRS[@]}"; do
        source=$(readlink -m -- "${pair%%:*}") || fail "Could not resolve ${pair%%:*}."
        destination=$(readlink -m -- "$log_root/${pair#*:}") || fail "Could not resolve $log_root/${pair#*:}."
        paths+=("$source" "$destination")
    done
    table=$(findmnt -rn -o TARGET) || fail 'Could not read the mount table.'
    while IFS= read -r target; do
        # Raw findmnt output hex-escapes spaces, backslashes and other unsafe bytes.
        printf -v target '%b' "$target"
        for path in "${paths[@]}"; do
            if [[ $target == "$path/"* ]]; then
                fail "Separate mount at $target is below log directory $path."
            fi
        done
    done <<< "$table"
}

# Return the ID and directory identity of an exact, unstacked mount.
mount_identity() {
    local id directory_id
    id=$(findmnt -rn -M "$1" -o ID) || return 1
    [[ $id =~ ^[0-9]+$ ]] || return 1
    directory_id=$(stat -Lc '%d:%i' -- "$1") || return 1
    printf '%s:%s\n' "$id" "$directory_id"
}

# Remember verified live binds so they can be recognized after a source detach.
record_mounts() {
    local entry src temporary
    local -a entries=()
    for src in "$@"; do
        entry=$(mount_identity "$src") || return 1
        entries+=("$entry"$'\t'"$src")
    done
    temporary=$(mktemp "$MOUNT_RECORD.XXXXXX") || return 1
    if printf '%s\n' "${entries[@]}" > "$temporary" && mv -fT -- "$temporary" "$MOUNT_RECORD"; then
        return 0
    fi
    rm -f -- "$temporary"
    return 1
}

# Match the current mount identity against a record made during this boot.
recorded_mount() {
    local src=$1 id recorded_id recorded_path
    [[ -f $MOUNT_RECORD && ! -L $MOUNT_RECORD ]] || return 1
    id=$(mount_identity "$src") || return 1
    while IFS=$'\t' read -r recorded_id recorded_path; do
        if [[ $recorded_id == "$id" && $recorded_path == "$src" ]]; then
            return 0
        fi
    done < "$MOUNT_RECORD"
    return 1
}

# Match a live bind to a log directory on any mounted /volume*, including a
# previous destination when a new UUID is staged for reboot.
managed_mount() {
    local src=$1 suffix=$2 path
    recorded_mount "$src" && return 0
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
    MANAGED_MOUNTS=()
    for pair in "${LOG_PAIRS[@]}"; do
        src=${pair%%:*}
        suffix=${pair#*:}
        if [[ -n $VOLUME ]]; then
            [[ ! -L $src ]] || fail "Source directory cannot be a symlink: $src"
            [[ -d $src ]] || fail "Missing source directory: $src"
        fi
        mountpoint -q -- "$src" || continue
        if [[ -n $VOLUME ]] && same_directory "$src" "$LOG_ROOT/$suffix" 2>/dev/null; then
            writable_mount "$src" || fail "Existing log mount at $src is read-only or stacked."
            continue
        fi
        if managed_mount "$src" "$suffix"; then
            REBOOT_REQUIRED=1
            MANAGED_MOUNTS+=("$src")
        elif [[ -n $VOLUME ]]; then
            fail "Unexpected mount at $src."
        else
            warn "$src has an unrecognized mount. If an earlier log bind is still active, reboot to clear it."
        fi
    done
}

# Start every boot in RAM. Keep this identical to earlier installations.
journal_settings() {
    cat <<'JOURNAL'
# Managed by ugos-log-relocator.
[Journal]
Storage=volatile
RuntimeMaxUse=256M
ForwardToSyslog=yes
JOURNAL
}

# Override only storage and its disk limit for the rest of this boot.
volume_journal_settings() {
    cat <<'JOURNAL'
# Managed by ugos-log-relocator.
[Journal]
Storage=persistent
SystemMaxUse=512M
JOURNAL
}

# Recognize the temporary override without taking ownership of user edits.
owns_volume_journal() {
    local file=${1:-$VOLUME_JOURNAL}
    [[ -f $file && ! -L $file ]] && cmp -s -- "$file" <(volume_journal_settings)
}

# Check for a regular drop-in with settings that exactly match the installer's.
owns_journal_settings() {
    local file=${1:-$JOURNAL_FILE}
    [[ -f $file && ! -L $file ]] && cmp -s -- "$file" <(journal_settings)
}

# Allow a new journal drop-in or the installer's unchanged content.
check_journal_settings() {
    if [[ -e $VOLUME_JOURNAL || -L $VOLUME_JOURNAL ]]; then
        owns_volume_journal || fail "Existing journal drop-in has custom settings: $VOLUME_JOURNAL"
    fi
    if [[ -e $JOURNAL_FILE || -L $JOURNAL_FILE ]]; then
        owns_journal_settings || fail "Existing journal drop-in has custom settings: $JOURNAL_FILE"
    fi
}

# Stop the installer's timer and service if installed.
stop_redirection() {
    if [[ -f $TIMER_FILE ]]; then
        systemctl stop "${TIMER_FILE##*/}" || return 1
    fi
    if [[ -f $SERVICE_FILE ]]; then
        systemctl stop "${SERVICE_FILE##*/}" || return 1
    fi
}

# Replace a file atomically, preserving saved metadata when no mode is supplied.
replace_config() {
    local source=$1 destination=$2 mode=${3-} temporary
    local -a copy=(cp -a)
    [[ -z $mode ]] || copy=(install -m "$mode")
    temporary=$(mktemp "$destination.XXXXXX") || return 1
    if "${copy[@]}" -- "$source" "$temporary" && mv -fT -- "$temporary" "$destination"; then
        return 0
    fi
    rm -f -- "$temporary"
    return 1
}

# Copy existing regular files into the transaction backup.
backup_files() {
    local file
    for file in "$@"; do
        if [[ -e $file || -L $file ]]; then
            [[ -f $file && ! -L $file ]] || fail "Expected a regular configuration file at $file."
            cp -a -- "$file" "$WORK_DIR/previous/${file##*/}"
        fi
    done
}

# Save installed files and the timer state before stopping the old setup.
backup_configuration() {
    backup_files "${CONFIG_FILES[@]}"
    OLD_TIMER_ENABLED=$(systemctl is-enabled "${TIMER_FILE##*/}" 2>/dev/null) || :
    OLD_TIMER_ACTIVE=0
    if systemctl is-active --quiet "${TIMER_FILE##*/}"; then
        OLD_TIMER_ACTIVE=1
    fi
}

# Snapshot helper state only after its timer and service have stopped.
backup_runtime() {
    backup_files "$RSYSLOG_PENDING" "$STALE_WRITERS" "$MOUNT_RECORD" "$RAM_RESTART_PENDING"
    if owns_volume_journal && recorded_mount /var/log; then
        OLD_VOLUME_JOURNAL=1
    fi
    RUNTIME_BACKED_UP=1
}

# Publish a prepared drop-in only if the live path is still absent.
install_journal_settings() {
    if [[ -e $JOURNAL_FILE || -L $JOURNAL_FILE ]]; then
        check_journal_settings
        return 0
    fi

    JOURNAL_TEMP=$(mktemp "$JOURNAL_FILE.XXXXXX")
    install -m 644 -- "$staged/${JOURNAL_FILE##*/}" "$JOURNAL_TEMP"
    # Keep the inode open so rollback can recognize it even after an unlink.
    exec {JOURNAL_INSTALL_FD}<"$JOURNAL_TEMP"
    JOURNAL_ACTION=install
    if ! ln -T -- "$JOURNAL_TEMP" "$JOURNAL_FILE" 2>/dev/null; then
        [[ -e $JOURNAL_FILE || -L $JOURNAL_FILE ]] || fail "Could not create journal drop-in: $JOURNAL_FILE"
        check_journal_settings
    fi
    rm -f -- "$JOURNAL_TEMP"
    JOURNAL_TEMP=
}

# Move the live entry aside on the same filesystem so we can inspect what moved.
hold_journal_settings() {
    JOURNAL_QUARANTINE=$(mktemp -d "$JOURNAL_FILE.XXXXXX") || return 1
    if mv -fT -- "$JOURNAL_FILE" "$JOURNAL_QUARANTINE/drop-in"; then
        return 0
    fi
    [[ ! -e $JOURNAL_FILE && ! -L $JOURNAL_FILE ]]
}

# Return the held entry if the live path is free. Keep it accessible on conflict.
return_held_journal_settings() {
    [[ -n $JOURNAL_QUARANTINE ]] || return 0
    local held="$JOURNAL_QUARANTINE/drop-in"
    [[ -e $held || -L $held ]] || return 0
    if [[ -d $held && ! -L $held ]]; then
        # A directory can only appear here after a concurrent path replacement.
        mv -nT -- "$held" "$JOURNAL_FILE" 2>/dev/null || :
    elif ln -PT -- "$held" "$JOURNAL_FILE" 2>/dev/null; then
        rm -f -- "$held" || return 1
    fi
    if [[ -e $held || -L $held ]]; then
        warn "Journal settings preserved at $held because they could not be returned to $JOURNAL_FILE."
        [[ -e $JOURNAL_FILE || -L $JOURNAL_FILE ]]
    fi
}

# Publish a complete per-boot override without replacing an existing entry.
enable_volume_journal() {
    local temporary
    owns_volume_journal && return 0
    mkdir -p -- "${VOLUME_JOURNAL%/*}" || return 1
    temporary=$(mktemp "$VOLUME_JOURNAL.XXXXXX") || return 1
    if volume_journal_settings > "$temporary" && ln -T -- "$temporary" "$VOLUME_JOURNAL"; then
        rm -f -- "$temporary"
        return
    fi
    rm -f -- "$temporary"
    return 1
}

# Recheck the actual entry moved aside before discarding a runtime override.
disable_volume_journal() {
    local JOURNAL_FILE=$VOLUME_JOURNAL JOURNAL_QUARANTINE= held
    [[ -e $VOLUME_JOURNAL || -L $VOLUME_JOURNAL ]] || return 0
    owns_volume_journal && hold_journal_settings || return 1
    held="$JOURNAL_QUARANTINE/drop-in"
    if owns_volume_journal "$held"; then
        rm -f -- "$held" || return 1
    else
        return_held_journal_settings || return 1
    fi
    rmdir -- "$JOURNAL_QUARANTINE" || return 1
    [[ ! -e $VOLUME_JOURNAL && ! -L $VOLUME_JOURNAL ]]
}

# Refuse a journal path that could redirect writes outside the verified bind.
journal_path_ok() {
    local root=$1/journal machine file
    machine=$(< /etc/machine-id) || return 1
    [[ $machine =~ ^[0-9a-f]{32}$ ]] && log_directory_ok "$root" &&
        log_directory_ok "$root/$machine" || return 1
    # Persistent mode may also open separate user journals.
    for file in "$root/$machine"/*.journal; do
        [[ ! -L $file && ( ! -e $file || -f $file ) ]] || return 1
    done
}

# A successful flush alone doesn't tell us whether journald accepted the override.
volume_journal_active() {
    local pid fd machine file found=1
    machine=$(< /etc/machine-id) || return 1
    file="$1/journal/$machine/system.journal"
    [[ -f $file ]] || return 1
    pid=$(systemctl show --property=MainPID --value systemd-journald.service) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    for fd in /proc/"$pid"/fd/*; do
        # While both files are open journald still prefers the runtime journal.
        [[ $fd -ef /run/log/journal/$machine/system.journal ]] && return 1
        [[ $fd -ef $file ]] && found=0
    done
    return "$found"
}

# Hold a matching drop-in until the restore transaction commits.
remove_journal_settings() {
    owns_journal_settings || return 0
    JOURNAL_ACTION=remove
    hold_journal_settings || return 1
    if ! owns_journal_settings "$JOURNAL_QUARANTINE/drop-in"; then
        return_held_journal_settings || return 1
        JOURNAL_ACTION=
    fi
}

# Undo this transaction's journal change while preserving subsequent edits.
rollback_journal_settings() {
    if [[ $JOURNAL_ACTION == remove ]]; then
        return_held_journal_settings
        return
    fi
    [[ $JOURNAL_ACTION == install ]] || return 0
    if [[ -e $JOURNAL_FILE || -L $JOURNAL_FILE ]]; then
        if owns_journal_settings && [[ $JOURNAL_FILE -ef /proc/self/fd/$JOURNAL_INSTALL_FD ]]; then
            hold_journal_settings || return 1
            local held="$JOURNAL_QUARANTINE/drop-in"
            if owns_journal_settings "$held" && [[ $held -ef /proc/self/fd/$JOURNAL_INSTALL_FD ]]; then
                rm -f -- "$held"
            else
                return_held_journal_settings
            fi
        else
            warn "Preserving journal settings updated during this run at $JOURNAL_FILE."
        fi
    fi
}

# Undo binds introduced by this activation, leaving pre-existing mounts in place.
rollback_activation_mounts() {
    local pair src expected index failed=0
    local -a mounts=()
    for (( index=${#LOG_PAIRS[@]}-1; index>=0; index-- )); do
        pair=${LOG_PAIRS[index]}
        src=${pair%%:*}
        expected=${ACTIVATION_MOUNTS[$src]-}
        [[ -n $expected ]] && mountpoint -q -- "$src" || continue
        if [[ $(stat -Lc '%d:%i' -- "$src") == "$expected" ]]; then
            mounts+=("$src")
        fi
    done
    (( ${#mounts[@]} )) || return 0

    if rsyslog_running; then
        RSYSLOG_STOPPED=1
        systemctl stop rsyslog.service || failed=1
    fi
    for src in "${mounts[@]}"; do
        if ! umount -- "$src"; then
            warn "Could not undo the mount at $src. Reboot to clear it."
            failed=1
        fi
    done
    return "$failed"
}

# Restore the saved configuration and units when an activation step fails.
rollback_configuration() {
    local file saved failed=0
    local -a files=("${CONFIG_FILES[@]}")
    if (( RUNTIME_BACKED_UP )); then
        files+=("$RSYSLOG_PENDING" "$STALE_WRITERS" "$MOUNT_RECORD" "$RAM_RESTART_PENDING")
    fi
    stop_redirection || failed=1
    # Release the journal's open files before trying to undo a new bind.
    if (( JOURNAL_RESTARTED )) && owns_volume_journal; then
        disable_volume_journal && systemctl restart systemd-journald.service || failed=1
    fi
    rollback_activation_mounts || failed=1
    if (( TIMER_ENABLE_CHANGED )) && [[ -f $TIMER_FILE ]]; then
        systemctl disable "${TIMER_FILE##*/}" || failed=1
    fi
    for file in "${files[@]}"; do
        saved="$WORK_DIR/previous/${file##*/}"
        if [[ -f $saved ]]; then
            replace_config "$saved" "$file" || failed=1
        else
            rm -f -- "$file" || failed=1
        fi
    done
    rollback_journal_settings || failed=1
    systemctl daemon-reload || failed=1
    if (( TIMER_ENABLE_CHANGED )); then
        case $OLD_TIMER_ENABLED in
            enabled) systemctl enable "${TIMER_FILE##*/}" || failed=1 ;;
            enabled-runtime) systemctl enable --runtime "${TIMER_FILE##*/}" || failed=1 ;;
        esac
    fi
    if (( JOURNAL_RESTARTED )); then
        systemctl restart systemd-journald.service || failed=1
        if (( OLD_VOLUME_JOURNAL )); then
            # Let the restored helper revalidate the old UUID and both writable
            # binds before returning to disk, just as on a normal boot.
            recorded_mount /var/log && recorded_mount /var/ugreen/log &&
                systemctl start "${SERVICE_FILE##*/}" && owns_volume_journal &&
                volume_journal_active /var/log || failed=1
        fi
    fi
    if (( OLD_RSYSLOG_ACTIVE || RSYSLOG_STOPPED )) && ! rsyslog_running; then
        systemctl start rsyslog.service || failed=1
    fi
    if (( OLD_TIMER_ACTIVE )); then
        systemctl start "${TIMER_FILE##*/}" || failed=1
    fi
    return "$failed"
}

# Roll back unfinished changes on exit and retain backups if rollback fails.
finish_configuration() {
    local status=$1 keep_backups=0 held
    trap - EXIT
    if (( CONFIG_IN_PROGRESS )); then
        if rollback_configuration; then
            warn 'Restored the previous logging configuration.'
        else
            warn "Configuration rollback was incomplete. Backups are in $WORK_DIR/previous until reboot."
            status=1
            keep_backups=1
        fi
    fi
    if [[ -n $JOURNAL_TEMP ]]; then
        rm -f -- "$JOURNAL_TEMP" || warn "Could not remove temporary drop-in $JOURNAL_TEMP."
    fi
    if [[ -n $JOURNAL_QUARANTINE ]]; then
        held="$JOURNAL_QUARANTINE/drop-in"
        if (( ! CONFIG_IN_PROGRESS )) && [[ $JOURNAL_ACTION == remove ]]; then
            if owns_journal_settings "$held"; then
                rm -f -- "$held" || warn "Could not remove the retired drop-in at $held."
            else
                return_held_journal_settings || status=1
            fi
        fi
        if [[ ! -e $held && ! -L $held ]]; then
            rmdir -- "$JOURNAL_QUARANTINE" || warn "Could not remove $JOURNAL_QUARANTINE."
        fi
    fi
    if (( ! keep_backups )); then
        rm -rf -- "$WORK_DIR" || warn "Could not remove staging directory $WORK_DIR."
    fi
    exit "$status"
}

# Create private working directories for staged files and configuration backups.
stage_configuration() {
    WORK_DIR=$(mktemp -d /run/ugos-log-relocator.XXXXXX)
    declare -gA ACTIVATION_MOUNTS=()
    CONFIG_IN_PROGRESS=0
    RUNTIME_BACKED_UP=0
    TIMER_ENABLE_CHANGED=0
    JOURNAL_ACTION=
    JOURNAL_INSTALL_FD=
    JOURNAL_TEMP=
    JOURNAL_QUARANTINE=
    JOURNAL_RESTARTED=0
    OLD_VOLUME_JOURNAL=0
    OLD_RSYSLOG_ACTIVE=0
    RSYSLOG_STOPPED=0
    trap 'finish_configuration "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -- "$WORK_DIR/previous" "$WORK_DIR/staged"
}

# Remove redirection for eMMC restore and report if a reboot is needed.
restore_emmc() {
    local file
    # Existing binds disappear at reboot, after services release their log files.
    if [[ -e $TIMER_FILE || -e $SERVICE_FILE || -e $MOUNT_SCRIPT || -e $UUID_FILE ]] ||
        owns_journal_settings || owns_volume_journal; then
        CONFIG_FILES=("$TIMER_FILE" "$SERVICE_FILE" "$MOUNT_SCRIPT" "$UUID_FILE")
        stage_configuration
        backup_configuration
        CONFIG_IN_PROGRESS=1
        stop_redirection
        backup_runtime
        inspect_mounts
        if (( ${#MANAGED_MOUNTS[@]} )) && ! record_mounts "${MANAGED_MOUNTS[@]}"; then
            warn 'Could not record the active log mounts. Reboot after restoring eMMC.'
        fi
        if [[ -f $TIMER_FILE ]]; then
            TIMER_ENABLE_CHANGED=1
            systemctl disable "${TIMER_FILE##*/}"
        fi
        rm -f -- "${CONFIG_FILES[@]}"
        remove_journal_settings
        systemctl daemon-reload
        CONFIG_IN_PROGRESS=0
        if owns_volume_journal; then
            disable_volume_journal || warn "Could not remove $VOLUME_JOURNAL. Reboot to clear it."
        fi
        rm -f -- "$RSYSLOG_PENDING" "$STALE_WRITERS" "$RAM_RESTART_PENDING" || warn 'Could not clear the runtime log status.'
        REBOOT_REQUIRED=1
    else
        inspect_mounts
    fi
    for file in "$LEGACY_JOURNAL_FILE" "$JOURNAL_FILE"; do
        if [[ -e $file || -L $file ]]; then
            info "Existing settings at $file may keep the journal in RAM."
        fi
    done
    if (( REBOOT_REQUIRED )); then
        info 'Default eMMC logging is selected. Reboot the NAS to apply it.'
    else
        info 'Default eMMC logging is selected.'
    fi
}

# Stage 2. Choose the log destination and lock the installer
# List eligible /volume* mountpoints alongside default eMMC and Cancel.
# Take the lock after the choice so only one installer changes the setup.
if ! choose_destination || { [[ -n $VOLUME ]] && ! choose_journal; }; then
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
for bin in mount umount systemd-analyze chown chmod find readlink getfacl; do
    command -v "$bin" >/dev/null 2>&1 || fail "Required command not found: $bin"
done
if [[ $JOURNAL_MODE == persistent ]]; then
    command -v journalctl >/dev/null || fail 'Persistent storage requires journalctl.'
fi
[[ $(cp --help 2>&1) == *--attributes-only* ]] || \
    fail 'GNU cp with --attributes-only is required to preserve log layouts without copying log contents.'
# Prefer a skip mode that reports success when the destination already exists.
COPY_SKIP_OPTION=--no-clobber
if cp --update=none --version >/dev/null 2>&1; then
    COPY_SKIP_OPTION=--update=none
else
    cp_version=$(LC_ALL=C cp --version)
    case ${cp_version%%$'\n'*} in
        'cp (GNU coreutils) 9.2'|'cp (GNU coreutils) 9.2'[.-]*)
            COPY_SKIP_OPTION=
            ;;
    esac
fi

# The per-entry copy also lets us leave binary journals entirely to journald.
if [[ -z $COPY_SKIP_OPTION || -e /var/log/journal || -L /var/log/journal ]]; then
    [[ $(LC_ALL=C tar --version 2>/dev/null) == 'tar (GNU tar)'* ]] || \
        fail 'GNU tar is required to preserve directory metadata during selective copying.'
fi

[[ $(volume_uuid "$VOLUME") == "$VOLUME_UUID" ]] || fail "The mounted filesystem at $VOLUME changed. Select the volume again."
trusted_parent "$VOLUME" || fail "$VOLUME must be owned by root and writable only by root."
check_journal_settings
for path in "$LOG_ROOT" "$LOG_ROOT/ugreen-log" "$LOG_ROOT/var-log"; do
    log_directory_ok "$path" || fail "Expected a regular directory at $path."
done
inspect_mounts
info "Verified volume at $VOLUME (UUID: $VOLUME_UUID)"

# Stage 5. Prepare the log directories on the selected volume
# Set up both destinations before installing the boot helper.

# An inherited default ACL can change access even when the file mode matches.
# A reused directory may keep a matching default if no entries will inherit it.
check_default_acl() {
    local dst=$1 src=${2-} acl original= path=$VOLUME entry target
    [[ $dst == . ]] || path+="/$dst"
    acl=$(getfacl -cpdn -- "$dst") || fail "Could not read the default ACL on $path."
    [[ -n $acl ]] || return 0
    if [[ -n $src ]]; then
        original=$(getfacl -cpdn -- "$src") || fail "Could not read the default ACL on $src."
    fi
    [[ $acl == "$original" ]] || fail "A default ACL on $path could change log permissions."

    # Even matching defaults can override permissions on files that predate them.
    for entry in "$src"/*; do
        [[ $entry != /var/log/journal ]] || continue
        target="$dst/${entry##*/}"
        [[ -e $target || -L $target ]] || fail "A new entry in $path could inherit its default ACL."
    done
}

# Copy a directory header with its metadata and leave its entries in place.
copy_directory_metadata() {
    local src=$1 dst=$2
    local -a metadata=(--xattrs '--xattrs-include=*')
    tar "${metadata[@]}" --format=pax --no-recursion -C "$src" -cf - . |
        tar "${metadata[@]}" --overwrite-dir --numeric-owner -C "$dst" -xpf -
}

# Merge missing entries without creating invalid empty journal files.
copy_missing_log_entries() {
    local src=$1 dst=$2 entry target
    for entry in "$src"/*; do
        [[ $entry != /var/log/journal ]] || continue
        target="$dst/${entry##*/}"
        if [[ -n $COPY_SKIP_OPTION ]]; then
            cp -a --attributes-only "$COPY_SKIP_OPTION" -T -- "$entry" "$target"
        elif [[ ! -e $target && ! -L $target ]]; then
            cp -a --attributes-only --no-clobber -T -- "$entry" "$target"
        elif [[ -d $entry && ! -L $entry ]]; then
            [[ -d $target && ! -L $target ]] || fail "Expected a directory at $target."
            copy_missing_log_entries "$entry" "$target"
        fi
    done
    copy_directory_metadata "$src" "$dst"
}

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
    if [[ -z $COPY_SKIP_OPTION || ( $src == /var/log && ( -e $src/journal || -L $src/journal ) ) ]]; then
        copy_missing_log_entries "$src" "$dst"
    else
        cp -a --attributes-only "$COPY_SKIP_OPTION" -- "$src/." "$dst/"
    fi
    info "Prepared $VOLUME/$dst"
}

# Use the mounted filesystem as the working directory to keep relative writes
# on that filesystem even if the volume is detached during setup.
(
    exec {volume_fd}<"$VOLUME"
    pinned_id=$(fd_mount_id "$volume_fd")
    [[ $(volume_uuid "$VOLUME" "$pinned_id") == "$VOLUME_UUID" ]] || \
        fail "The mounted filesystem at $VOLUME changed. Select the volume again."
    cd -- "/proc/self/fd/$volume_fd"
    trusted_parent . || fail "$VOLUME must be owned by root and writable only by root."
    for path in system-logs system-logs/ugreen-log system-logs/var-log; do
        log_directory_ok "$path" || fail "Expected a regular directory at $VOLUME/$path."
    done
    check_nested_log_mounts "/proc/self/fd/$volume_fd/system-logs"
    if [[ $JOURNAL_MODE == persistent ]]; then
        journal_path_ok system-logs/var-log || fail "Invalid journal path on $VOLUME or missing machine ID."
    fi
    if [[ ! -d system-logs ]]; then
        check_default_acl .
        mkdir -- system-logs
    fi
    trusted_parent system-logs || fail "$LOG_ROOT must be owned by root and writable only by root."
    check_default_acl system-logs
    # Include hidden entries and let unmatched globs expand to nothing.
    shopt -s dotglob nullglob
    # Check reused directories in both trees before copying into either one.
    for pair in "${LOG_PAIRS[@]}"; do
        src=${pair%%:*}
        dst="system-logs/${pair#*:}"
        [[ -d $dst ]] || continue
        same_directory "$src" "$dst" && continue
        find "$dst" -path system-logs/var-log/journal -prune -o -type d -print0 | while IFS= read -r -d '' dir; do
            original="$src${dir#"$dst"}"
            [[ -d $original && ! -L $original ]] || continue
            check_default_acl "$dir" "$original"
        done
    done
    for pair in "${LOG_PAIRS[@]}"; do
        prepare_dir "${pair%%:*}" "system-logs/${pair#*:}"
    done
)

# Stage 6. Install the mount helper and save the volume UUID
# Stage the helper and UUID. The helper keeps the source filesystem pinned
# while it checks the UUID and binds both log directories.
stage_configuration
CONFIG_FILES=("$MOUNT_SCRIPT" "$UUID_FILE" "$SERVICE_FILE" "$TIMER_FILE")
staged="$WORK_DIR/staged"
{
    printf '#!/usr/bin/env bash\nset -euo pipefail\numask 077\nVOLUME=%q\n' "$VOLUME"
    printf 'JOURNAL_MODE=%q\nJOURNAL_FILE=%q\nVOLUME_JOURNAL=%q\n' "$JOURNAL_MODE" "$JOURNAL_FILE" "$VOLUME_JOURNAL"
    printf 'RAM_RESTART_PENDING=%q\n' "$RAM_RESTART_PENDING"
    printf 'UUID_FILE=%q\nRSYSLOG_PENDING=%q\nSTALE_WRITERS=%q\nMOUNT_RECORD=%q\n' \
        "$UUID_FILE" "$RSYSLOG_PENDING" "$STALE_WRITERS" "$MOUNT_RECORD"
    declare -p LOG_PAIRS
    declare -f volume_uuid fd_mount_id log_directory_ok trusted_parent same_directory writable_mount check_nested_log_mounts \
        mount_identity record_mounts rsyslog_running warn fail
    declare -f journal_settings owns_journal_settings volume_journal_settings owns_volume_journal \
        hold_journal_settings return_held_journal_settings enable_volume_journal disable_volume_journal \
        journal_path_ok volume_journal_active
    cat <<'MOUNT_HELPER'
# Return to the boot default if storage disappears or activation fails.
use_ram_journal() {
    if owns_volume_journal; then
        : > "$RAM_RESTART_PENDING" || return 1
        disable_volume_journal || return 1
    fi
    [[ -e $RAM_RESTART_PENDING ]] || return 0
    if ! systemctl restart systemd-journald.service; then
        warn 'Could not return journald to RAM. The timer will retry.'
        return 1
    fi
    rm -f -- "$RAM_RESTART_PENDING"
}

# Recheck storage across potentially slow service restarts and flushes.
volume_and_binds_ready() {
    local src
    for src in "${!sources[@]}"; do
        same_directory "$src" "${sources[$src]}" && writable_mount "$src" || return 1
    done
    [[ $(volume_uuid "$VOLUME" "$pinned_id") == "$EXPECTED_UUID" ]]
}

# Enable persistence only on verified mounts. Leave healthy journals alone.
use_volume_journal() {
    local log_dir=${sources[/var/log]}
    owns_journal_settings && journal_path_ok "$log_dir" && volume_and_binds_ready || return 1
    if owns_volume_journal && volume_journal_active "$log_dir"; then
        return 0
    fi
    enable_volume_journal && systemctl restart systemd-journald.service &&
        volume_and_binds_ready && journal_path_ok "$log_dir" && journalctl --flush &&
        volume_journal_active "$log_dir" && volume_and_binds_ready
}

trap 'use_ram_journal' EXIT
if [[ ! -s "$UUID_FILE" ]]; then
    fail 'Volume UUID configuration is missing.'
fi

# UGOS mounts the volume dynamically; don't mount anything too early.
if ! mountpoint -q -- "$VOLUME"; then
    echo "$VOLUME is not mounted yet; will retry on the next timer run."
    exit 0
fi

EXPECTED_UUID=$(< "$UUID_FILE")
exec {volume_fd}<"$VOLUME" || fail "Could not open $VOLUME."
pinned_id=$(fd_mount_id "$volume_fd") || fail "Could not identify the mount at $VOLUME."
[[ $(volume_uuid "$VOLUME" "$pinned_id") == "$EXPECTED_UUID" ]] || \
    fail "Unexpected or read-only filesystem at $VOLUME."

LOG_ROOT="/proc/self/fd/$volume_fd/system-logs"
log_directory_ok "$LOG_ROOT" || fail "Expected a regular directory at $VOLUME/system-logs."
trusted_parent "/proc/self/fd/$volume_fd" && trusted_parent "$LOG_ROOT" || \
    fail "$VOLUME and its system-logs directory must be owned by root and writable only by root."
declare -A sources=() original_filesystems=()
declare -a pending_binds=() attempted_binds=()
reopen_rsyslog=0
created_restart_marker=0

# Remove only mounts created by this invocation, in reverse order.
rollback_binds() {
    local status=$1 index src busy=0
    trap - EXIT
    use_ram_journal || status=1
    for (( index=${#attempted_binds[@]}-1; index>=0; index-- )); do
        src=${attempted_binds[index]}
        if mountpoint -q -- "$src" && same_directory "$src" "${sources[$src]}"; then
            if ! umount -- "$src"; then
                warn "Could not undo the mount at $src. Reboot to clear it."
                busy=1
            fi
        fi
    done
    if (( created_restart_marker && ! busy )); then
        rm -f -- "$RSYSLOG_PENDING" || warn 'Could not clear the rsyslog restart marker after rollback.'
    fi
    exit "$status"
}

# Check that both mount targets are safe before changing either one.
prepare_bind() {
    local src=$1 suffix=$2 dst fd original
    dst="$LOG_ROOT/$suffix"
    [[ -d $src && ! -L $src && -d $dst ]] && log_directory_ok "$dst" || \
        fail "Invalid log directory for $src."
    exec {fd}<"$dst"
    [[ $(fd_mount_id "$fd") == "$pinned_id" ]] || fail "Unexpected mount at $VOLUME/system-logs/$suffix."
    sources[$src]="/proc/self/fd/$fd"

    if mountpoint -q -- "$src"; then
        same_directory "$src" "${sources[$src]}" || fail "Unexpected mount at $src."
        writable_mount "$src" || fail "Existing log mount at $src is read-only or stacked."
        original=${src%/*}
    else
        original=$src
        pending_binds+=("$src")
    fi
    original_filesystems[$src]=$(stat -fLc '%t:%i' -- "$original")
}

# Report visible processes with writable descriptors on the original filesystem.
check_open_log_files() {
    local fd path src filesystem pid field flags value
    : > "$STALE_WRITERS" || return 1
    while IFS= read -r -d '' fd; do
        [[ -f $fd ]] || continue
        path=$(readlink -- "$fd" 2>/dev/null) || continue
        case $path in
            /var/ugreen/log/*) src=/var/ugreen/log ;;
            /var/log/*) src=/var/log ;;
            *) continue ;;
        esac
        # OverlayFS can expose different st_dev values for a directory and file.
        filesystem=$(stat -fLc '%t:%i' -- "$fd" 2>/dev/null) || continue
        [[ $filesystem == "${original_filesystems[$src]}" && $filesystem != "${selected_filesystems[$src]}" ]] || continue
        flags=
        while read -r field value _; do
            if [[ $field == flags: ]]; then
                flags=$value
                break
            fi
        done 2>/dev/null < "${fd/\/fd\//\/fdinfo\/}" || continue
        [[ $flags =~ ^[0-7]+$ ]] && (( (8#$flags & 3) == 1 || (8#$flags & 3) == 2 )) || continue
        pid=${fd#/proc/}
        pid=${pid%%/*}
        printf 'PID %s has an open writable log on the original filesystem: %q\n' "$pid" "$path" >> "$STALE_WRITERS" || return 1
    done < <(find /proc/[0-9]*/fd -maxdepth 1 -type l \( -lname '/var/log/*' -o -lname '/var/ugreen/log/*' \) -print0 2>/dev/null)
    if [[ -s $STALE_WRITERS ]]; then
        warn 'Some processes still have logs open on the original filesystem. Reopen their logs or restart the affected services.'
        cat -- "$STALE_WRITERS" >&2 || return 1
    fi
}

# Remember whether a reopen is needed and distinguish an unavailable status.
check_rsyslog_for_restart() {
    local status=0
    rsyslog_running || status=$?
    case $status in
        0) reopen_rsyslog=1 ;;
        1) return 0 ;;
        *) fail 'Could not query rsyslog status.' ;;
    esac
}

check_nested_log_mounts "$LOG_ROOT"
for pair in "${LOG_PAIRS[@]}"; do
    prepare_bind "${pair%%:*}" "${pair#*:}"
done

trap 'rollback_binds "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if (( ${#pending_binds[@]} )) && [[ ! -e $RSYSLOG_PENDING ]]; then
    check_rsyslog_for_restart
fi
for src in "${pending_binds[@]}"; do
    mountpoint -q -- "$src" && fail "A mount appeared at $src during setup."
    # Track the attempt before mount can change the kernel mount table.
    attempted_binds+=("$src")
    # Keep util-linux from expanding the pinned descriptor back to a pathname.
    mount --no-canonicalize --bind "${sources[$src]}" "$src"
done
declare -A selected_filesystems=()
for src in "${!sources[@]}"; do
    mountpoint -q -- "$src" && same_directory "$src" "${sources[$src]}" && writable_mount "$src" || \
        fail "Could not verify a writable bind mount at $src."
    selected_filesystems[$src]=$(stat -fLc '%t:%i' -- "${sources[$src]}")
done
if (( ${#attempted_binds[@]} && ! reopen_rsyslog )) && [[ ! -e $RSYSLOG_PENDING ]]; then
    check_rsyslog_for_restart
fi
[[ $(volume_uuid "$VOLUME" "$pinned_id") == "$EXPECTED_UUID" ]] || fail "The volume at $VOLUME changed during setup."
if (( reopen_rsyslog )) && [[ ! -e $RSYSLOG_PENDING ]]; then
    created_restart_marker=1
    : > "$RSYSLOG_PENDING"
fi
record_mounts "${!sources[@]}" || fail 'Could not remember the active log mounts.'
trap 'use_ram_journal' EXIT
trap - INT TERM

# Keep verified binds even if journald cannot switch yet. Retry on the timer.
if [[ $JOURNAL_MODE == persistent ]]; then
    if use_volume_journal; then
        rm -f -- "$RAM_RESTART_PENDING"
        echo 'Persistent journal verified on the selected volume.'
    else
        use_ram_journal || exit 1
        volume_and_binds_ready || fail 'Log mounts changed during journal activation. The timer will retry.'
        warn 'Could not verify the persistent journal. The timer will retry.'
    fi
else
    use_ram_journal || exit 1
fi
trap - EXIT

# Retry a recorded restart even if the previous attempt left rsyslog inactive.
if [[ -e $RSYSLOG_PENDING ]]; then
    if systemctl restart rsyslog.service; then
        rm -f -- "$RSYSLOG_PENDING" || warn 'Could not clear the rsyslog restart marker.'
    else
        warn 'rsyslog did not restart. The timer will retry after verifying the volume and both mounts.'
    fi
fi

if ! check_open_log_files; then
    rm -f -- "$STALE_WRITERS" || :
    warn 'Could not check for open log files on the original filesystem.'
fi
echo 'Both log bind mounts verified.'
MOUNT_HELPER
} > "$staged/${MOUNT_SCRIPT##*/}"
bash -n "$staged/${MOUNT_SCRIPT##*/}"
printf '%s\n' "$VOLUME_UUID" > "$staged/${UUID_FILE##*/}"

# Stage 7. Configure systemd and journald
# Create a service to run the helper and a timer to check the mounts at boot
# and retry periodically. Start in RAM until the helper verifies both binds.
cat > "$staged/${SERVICE_FILE##*/}" <<'SERVICE'
[Unit]
Description=Redirect UGOS and Linux logs to a storage volume
After=storage_serv.service

[Service]
Type=oneshot
ExecStart=/bin/bash /usr/local/sbin/ugos-ssd-logs.sh
SERVICE

cat > "$staged/${TIMER_FILE##*/}" <<'TIMER'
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

journal_settings > "$staged/${JOURNAL_FILE##*/}"

# Stage 8. Activate the setup and verify the mounts
# Validate staged units before stopping or replacing anything. If logs are
# still mounted from another volume, schedule the switch for reboot.
systemd-analyze verify "$staged/${SERVICE_FILE##*/}" "$staged/${TIMER_FILE##*/}"
backup_configuration
CONFIG_IN_PROGRESS=1
stop_redirection
backup_runtime
inspect_mounts
for directory in "${MOUNT_SCRIPT%/*}" "${JOURNAL_FILE%/*}"; do
    [[ -d $directory ]] || install -d -m 755 -- "$directory"
done
for file in "${CONFIG_FILES[@]}"; do
    case $file in
        "$MOUNT_SCRIPT") mode=755 ;;
        "$UUID_FILE") mode=600 ;;
        *) mode=644 ;;
    esac
    replace_config "$staged/${file##*/}" "$file" "$mode"
done
install_journal_settings

systemctl daemon-reload
TIMER_ENABLE_CHANGED=1
systemctl enable "${TIMER_FILE##*/}"
if (( REBOOT_REQUIRED )); then
    CONFIG_IN_PROGRESS=0
    info "$VOLUME is selected with a $JOURNAL_MODE journal. Reboot the NAS to switch the active log mounts."
    exit 0
fi

# Record the identities of mounts this activation can create for rollback.
for pair in "${LOG_PAIRS[@]}"; do
    src=${pair%%:*}
    if ! mountpoint -q -- "$src"; then
        ACTIVATION_MOUNTS[$src]=$(stat -Lc '%d:%i' -- "$LOG_ROOT/${pair#*:}")
    fi
done
if rsyslog_running; then
    OLD_RSYSLOG_ACTIVE=1
fi

JOURNAL_RESTARTED=1
disable_volume_journal || fail "Could not return to RAM storage. Check $VOLUME_JOURNAL."
systemctl restart systemd-journald.service
rm -f -- "$RAM_RESTART_PENDING"
systemctl start "${TIMER_FILE##*/}"
systemctl start "${SERVICE_FILE##*/}"

for pair in "${LOG_PAIRS[@]}"; do
    src=${pair%%:*}
    suffix=${pair#*:}
    dst="$LOG_ROOT/$suffix"
    mountpoint -q -- "$src" && same_directory "$src" "$dst" && writable_mount "$src" || \
        fail "Final verification failed for $src"
done
CONFIG_IN_PROGRESS=0

for pair in "${LOG_PAIRS[@]}"; do
    findmnt --mountpoint "${pair%%:*}" || :
done
info "Verified both log bind mounts on $VOLUME."
if [[ -e $RSYSLOG_PENDING ]]; then
    warn 'The rsyslog restart is pending. The timer will retry after verifying the volume and both mounts.'
fi
if [[ -s $STALE_WRITERS ]]; then
    warn "Some log writers still need to reopen their files. See journalctl -u ${SERVICE_FILE##*/}."
elif [[ ! -f $STALE_WRITERS ]]; then
    warn "The open-log check did not finish. See journalctl -u ${SERVICE_FILE##*/}."
fi
if [[ $JOURNAL_MODE == volatile ]]; then
    info 'The journal is configured for RAM storage (256M).'
elif owns_volume_journal && volume_journal_active "$LOG_ROOT/var-log"; then
    info "Verified persistent journal storage on $VOLUME (512M)."
else
    warn 'Persistent journal storage is pending. The timer will retry after verifying both mounts.'
fi
info 'Boot-time remounts are handled by ugos-ssd-logs.timer.'
info 'Reboot later to verify that UGOS recreates both mounts automatically.'
