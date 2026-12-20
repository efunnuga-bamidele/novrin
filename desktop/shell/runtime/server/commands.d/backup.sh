# shellcheck shell=bash
# novrin-server backup: nightly restic backups of the apps' data to a USB drive and/or over the
# tailnet (rest-server or SFTP), and restore (commands.d/restore.sh). Settings are in
# /etc/novrin-server/backup.env, the repository password and a rest-server's login in
# secrets/backups.env (the login reaches restic through its environment, never argv). Nothing here
# formats, wipes or partitions a disk, and /etc/fstab is never touched (the drive is a mount unit).
#:   novrin-server backup setup usb [<UUID>] | rest <url> | sftp <user@host:/path>
#:                                           where backups go (usb without a UUID lists the drives)
#:   novrin-server backup status | now       targets, last good backup, latest snapshots | back up now
#:   novrin-server backup run | stale-check  (systemd) the nightly backup | alert when it is 2+ days old
BK_ENV="${ETC}/backup.env"
BK_MNT=/var/mnt/novrin-backup  # the USB drive's mount point (the path systemd sees)
BK_DUMPS="${STATE}/backup-dumps"
BK_LAST="${STATE}/backup-last-ok"
BK_PATHS=(/var/lib/novrin-server /etc/novrin-server /etc/containers/systemd)
BK_FS='^(ext4|xfs|btrfs|exfat|vfat|ntfs|ntfs3)$'  # filesystems restic can write its repository to

bk_get() { kv_get "${BK_ENV}" "$1"; }
bk_targets() {  # the configured targets, one per line: usb, rest, sftp
    [[ -z "$(bk_get BACKUP_USB_UUID)" ]] || echo usb
    [[ -z "$(bk_get BACKUP_REST_URL)" ]] || echo rest
    [[ -z "$(bk_get BACKUP_SFTP)" ]] || echo sftp
}
backup_setup_check() {  # enable_backups: refuse until a target is set up
    [[ -n "$(bk_targets)" ]] || die "no backup target yet: run \"novrin-server backup setup usb\" (a USB drive), \"novrin-server backup setup rest <url>\" or \"novrin-server backup setup sftp <user@host:/path>\" first. Nothing was started."
}
bk_timers_on() { systemctl enable --now novrin-backup.timer novrin-backup-stale.timer; }
bk_mount_unit() { systemd-escape -p --suffix=mount "${BK_MNT}"; }
bk_repo() {  # bk_repo TARGET: its restic repository
    case "$1" in
        usb) echo "${ROOT}${BK_MNT}/novrin-restic" ;;
        rest) echo "rest:$(bk_get BACKUP_REST_URL)" ;;
        sftp) echo "sftp:$(bk_get BACKUP_SFTP)" ;;
    esac
}
bk_passfile() {  # restic reads the password from this 0600 file: never from argv or the environment
    local f="${SECRETS}/backups.restic-password"
    secrets_dir
    (umask 077; secret_get backups RESTIC_PASSWORD > "${f}")
    chmod 0600 "${f}"
    echo "${f}"
}
bk_restic() {  # bk_restic TARGET ARGS...: restic on TARGET's repository
    local t="$1" pw
    shift
    local -a opt=()
    [[ "${t}" != sftp ]] || opt=(-o "sftp.args=-o BatchMode=yes -o StrictHostKeyChecking=accept-new")
    pw="$(bk_passfile)"
    (   # a rest-server's login: through the environment (restic 0.17+), never argv
        if [[ "${t}" == rest && -n "$(secret_get backups RESTIC_REST_USERNAME)" ]]; then
            export RESTIC_REST_USERNAME RESTIC_REST_PASSWORD
            RESTIC_REST_USERNAME="$(secret_get backups RESTIC_REST_USERNAME)"
            RESTIC_REST_PASSWORD="$(secret_get backups RESTIC_REST_PASSWORD)"
        fi
        # R51-1: the nightly service has no $HOME, and restic 0.19 stops without a cache folder
        if [[ -z "${RESTIC_CACHE_DIR:-}" && -z "${XDG_CACHE_HOME:-}" && -z "${HOME:-}" ]]; then
            export RESTIC_CACHE_DIR="${ROOT}/var/cache/novrin-backup"
            mkdir -p "${RESTIC_CACHE_DIR}" && chmod 0700 "${RESTIC_CACHE_DIR}"
        fi
        RESTIC_REPOSITORY="$(bk_repo "${t}")" RESTIC_PASSWORD_FILE="${pw}" restic "${opt[@]}" "$@"
    )
}
bk_reachable() {  # bk_reachable TARGET: the USB drive is mounted / the server answers
    if [[ "$1" == usb ]]; then
        systemctl start "$(bk_mount_unit)" 2>/dev/null && mountpoint -q "${ROOT}${BK_MNT}"
    else
        bk_restic "$1" cat config > /dev/null
    fi
}
bk_release() { [[ "$1" != usb ]] || systemctl stop "$(bk_mount_unit)" 2>/dev/null || true; }  # unmount: the drive can be unplugged
bk_pick() {  # the first reachable target, for restore
    local t
    for t in $(bk_targets); do if bk_reachable "${t}"; then echo "${t}"; return 0; fi; done
    return 1
}

# --- setup --------------------------------------------------------------------------------------------
bk_password() {  # make the repository password once; the first time, say loudly to keep a copy
    [[ -z "$(secret_get backups RESTIC_PASSWORD)" ]] || return 0
    secret_put backups RESTIC_PASSWORD
    cat <<'LOUD'
==========================================================================================
  IMPORTANT: Keep a copy of this password somewhere safe (password manager): without it
  the backups can't be read
==========================================================================================
LOUD
    if [[ -t 1 ]]; then
        echo "  Backup password: $(secret_get backups RESTIC_PASSWORD)"
    else
        echo "  (Not shown: this is not a terminal. See it with: sudo novrin-server secret backups)"
    fi
    echo
}
bk_usb_candidates() {  # removable and USB drives, with their filesystems' UUIDs
    local name rm tran found=0
    while read -r name rm tran; do
        [[ "${rm}" == 1 || "${tran}" == usb ]] || continue
        found=1
        lsblk -o NAME,UUID,FSTYPE,SIZE,LABEL,MOUNTPOINT "/dev/${name}"
    done < <(lsblk -dnr -o NAME,RM,TRAN)
    [[ ${found} -eq 1 ]] || echo "No removable or USB drive is connected."
}
bk_setup_usb() {  # bk_setup_usb [UUID]: a systemd mount unit for the drive (never formatted)
    local uuid="${1:-}" fs unit
    if [[ -z "${uuid}" ]]; then
        bk_usb_candidates
        echo "Then: sudo novrin-server backup setup usb <UUID>  (the drive is used as it is: never formatted)"
        return 0
    fi
    [[ "${uuid}" =~ ^[A-Za-z0-9-]+$ ]] || die "not a filesystem UUID: ${uuid} (see: novrin-server backup setup usb)"
    fs="$(lsblk -dno FSTYPE "/dev/disk/by-uuid/${uuid}" 2>/dev/null || true)"
    [[ -n "${fs}" ]] || die "no connected filesystem has the UUID ${uuid} (see: novrin-server backup setup usb)"
    [[ "${fs}" =~ ${BK_FS} ]] || die "that drive's filesystem is ${fs}, which restic can't write to (ext4, xfs, btrfs, exfat, vfat or ntfs3 can). Nothing was changed: novrin-server never formats a drive."
    unit="$(bk_mount_unit)"
    mkdir -p "${ROOT}/etc/systemd/system"
    cat > "${ROOT}/etc/systemd/system/${unit}" <<UNIT
# Novrin Server: the backup USB drive, written by "novrin-server backup setup usb". Mounted by the
# nightly backup and unmounted after it; no [Install]. nofail: a missing drive never holds up boot.
[Unit]
Description=Novrin Server: backup USB drive

[Mount]
What=/dev/disk/by-uuid/${uuid}
Where=${BK_MNT}
Options=nofail,noatime
UNIT
    daemon_reload
    kv_put "${BK_ENV}" BACKUP_USB_UUID "${uuid}"
    bk_reachable usb || die "the drive did not mount at ${BK_MNT} (journalctl -u ${unit})"
}
bk_rest_login() {  # the rest-server's user and password, read from the terminal (or stdin), into secrets/
    local user="" pass=""
    if [[ -t 0 ]]; then
        read -rp "rest-server user name (leave empty if it has no login): " user || true
        if [[ -n "${user}" ]]; then read -rsp "rest-server password: " pass || true; echo >&2; fi
    else
        # Two lines on stdin (user, password), given within 5 s; with nothing given, a stored login
        # is kept (so changing only the URL from a script never drops it).
        IFS= read -r -t 5 user || true
        if [[ -n "${user}" ]]; then IFS= read -r -t 5 pass || true; fi
        [[ -n "${user}" ]] || return 0
    fi
    if [[ -z "${user}" ]]; then
        kv_del "${SECRETS}/backups.env" RESTIC_REST_USERNAME; kv_del "${SECRETS}/backups.env" RESTIC_REST_PASSWORD
        return 0
    fi
    [[ "${user}" =~ ^[^:[:space:]]+$ ]] || die "that is not a rest-server user name (no spaces or :)"
    [[ -n "${pass}" ]] || die "no password was given for ${user}"
    secrets_dir
    kv_put "${SECRETS}/backups.env" RESTIC_REST_USERNAME "${user}"
    kv_put "${SECRETS}/backups.env" RESTIC_REST_PASSWORD "${pass}"
}
bk_setup_sftp() {  # bk_setup_sftp USER@HOST:/PATH: root's SSH key, to add on the other machine
    local key="${ROOT}/root/.ssh/id_ed25519"
    kv_put "${BK_ENV}" BACKUP_SFTP "$1"
    if [[ ! -f "${key}" ]]; then
        mkdir -p "$(dirname "${key}")"; chmod 0700 "$(dirname "${key}")"
        ssh-keygen -q -t ed25519 -N '' -C "novrin-backup@$(hostname -s)" -f "${key}"
    fi
    echo "This server's SSH key: add this line to ~/.ssh/authorized_keys of ${1%%:*} on the other machine:"
    cat "${key}.pub"
    echo
}
bk_setup() {
    local t="${1:-}"
    case "${t} $#" in
        "usb 1"|"usb 2") bk_setup_usb "${2:-}"; [[ -n "${2:-}" ]] || return 0 ;;
        "rest 2")
            [[ "$2" =~ ^https?://[^[:space:]]+$ ]] || die "usage: novrin-server backup setup rest <http(s)://host:port/path> (a rest-server on your tailnet)"
            [[ ! "$2" =~ ^https?://[^/]*@ ]] || die "leave the user name and password out of the URL: novrin-server backup setup rest <http(s)://host:port/path> asks for them. Nothing was changed."
            bk_rest_login
            kv_put "${BK_ENV}" BACKUP_REST_URL "$2" ;;
        "sftp 2")
            [[ "$2" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:/[^[:space:]]*$ ]] || die "usage: novrin-server backup setup sftp <user@host:/path>"
            bk_setup_sftp "$2" ;;
        *) die "usage: novrin-server backup setup usb [<UUID>] | rest <url> | sftp <user@host:/path>" ;;
    esac
    bk_password
    if ! bk_restic "${t}" cat config > /dev/null 2>&1; then
        bk_restic "${t}" init > /dev/null || {
            bk_release "${t}"
            die "could not make the restic repository on ${t}$([[ "${t}" != sftp ]] || echo ': add the key above on the other machine first'), then run this again"
        }
        echo "Made the restic repository on ${t}."
    fi
    bk_release "${t}"
    bk_timers_on
    echo "Backups to ${t} are set up: every night at 03:00. To back up now: sudo novrin-server backup now"
}

# --- the nightly run --------------------------------------------------------------------------------------
bk_dump() {  # bk_dump FILE CMD...: CMD's output into backup-dumps/FILE, through FILE.tmp
    local out="${BK_DUMPS}/$1"
    shift
    if "$@" > "${out}.tmp"; then
        mv -f "${out}.tmp" "${out}"; echo "Dumped ${out##*/}."
    else
        rm -f "${out}.tmp"; echo "novrin-server: the ${out##*/} dump failed" >&2; return 1
    fi
}
bk_active() { systemctl is-active --quiet "$1"; }
bk_dumps() {  # database dumps of the apps that are running; 1 when one failed
    local rc=0
    mkdir -p "${BK_DUMPS}"; chmod 0700 "${BK_DUMPS}"
    if bk_active novrin-postgres.service; then
        bk_dump postgres.sql podman exec novrin-postgres pg_dumpall -U postgres || rc=1
    fi
    if bk_active novrin-mariadb.service; then  # the password goes in through the environment, not argv
        ( export MYSQL_PWD; MYSQL_PWD="$(secret_get mariadb MARIADB_ROOT_PASSWORD)"
          bk_dump mariadb.sql podman exec -e MYSQL_PWD novrin-mariadb mariadb-dump --all-databases --single-transaction -uroot ) || rc=1
    fi
    if bk_active novrin-immich-db.service; then
        bk_dump immich-db.sql podman exec novrin-immich-db pg_dumpall -U postgres || rc=1
    fi
    if bk_active novrin-supabase.service; then  # the compose file names its db container supabase-db
        # "postgres" is not a superuser in Supabase's image; supabase_admin is, with POSTGRES_PASSWORD
        # (the image's migrate.sh sets it), passed through the environment, not argv.
        ( export PGPASSWORD; PGPASSWORD="$(secret_get supabase POSTGRES_PASSWORD)"
          bk_dump supabase.sql podman exec -e PGPASSWORD supabase-db pg_dumpall -U supabase_admin -h 127.0.0.1 ) || rc=1
    fi
    if bk_active novrin-mongodb.service; then  # the password: the container's own variable, through a file descriptor
        # shellcheck disable=SC2016 # expanded by bash inside the container
        bk_dump mongodb.archive podman exec novrin-mongodb bash -c 'mongodump --archive --quiet --username=root --authenticationDatabase=admin --config=<(printf "password: %s\n" "${MONGO_INITDB_ROOT_PASSWORD}")' || rc=1
    fi
    if bk_active novrin-forgejo.service; then
        bk_dump forgejo-dump.tar.gz podman exec -u git novrin-forgejo forgejo dump --type tar.gz --file - || rc=1
    fi
    return "${rc}"
}
bk_paths() {  # what restic backs up: the apps' data, the settings, the quadlet drop-ins, Supabase's db-config volume
    local p vol
    for p in "${BK_PATHS[@]}"; do [[ ! -d "${ROOT}${p}" ]] || echo "${ROOT}${p}"; done
    vol="$(podman volume inspect -f '{{.Mountpoint}}' novrin-supabase_db-config 2> /dev/null || true)"
    [[ -z "${vol}" ]] || echo "${vol}"
}
bk_run() {
    local t failed=0 done=0
    local -a ok=() paths=()
    backup_setup_check
    for t in $(bk_targets); do
        if bk_reachable "${t}"; then
            ok+=("${t}")
        elif [[ "${t}" == usb ]]; then
            echo "Skipped the USB drive: it is not connected."
            cmd_notify "Novrin Server: backup skipped" "backup skipped: USB drive not connected"
        else
            echo "novrin-server: the ${t} backup server is not reachable" >&2; failed=1
        fi
    done
    if [[ ${#ok[@]} -gt 0 ]]; then
        bk_dumps || failed=1
        mapfile -t paths < <(bk_paths)
        for t in "${ok[@]}"; do
            echo "Backing up to ${t}..."
            if bk_restic "${t}" backup --exclude-caches --exclude-file "${SHARE}/config/backups/excludes" "${paths[@]}"; then
                done=1
            else
                failed=1
            fi
            bk_restic "${t}" forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6 || failed=1
            if [[ "$(date +%u)" == 7 ]]; then bk_restic "${t}" check || failed=1; fi
            bk_release "${t}"
        done
    fi
    [[ ${failed} -eq 0 ]] || die "the backup had errors (see above)"
    if [[ ${done} -eq 1 ]]; then date +%s > "${BK_LAST}"; echo "Backup done."; fi
}
bk_last_ok() {  # the time of the last good backup (seconds since 1970), 0 when there is none
    local last; last="$(cat "${BK_LAST}" 2> /dev/null || true)"
    [[ "${last}" =~ ^[0-9]+$ ]] || last=0
    echo "${last}"
}
bk_is_stale() {  # the last good backup is more than 2 days old, or there is none
    local now last
    now="$(date +%s)"; last="$(bk_last_ok)"
    (( now - last > 2 * 86400 ))
}
bk_stale_check() {  # notify when the last good backup is more than 2 days old (only once set up)
    local last
    [[ -n "$(bk_targets)" ]] || return 0
    bk_is_stale || return 0
    last="$(bk_last_ok)"
    if [[ "${last}" -eq 0 ]]; then last="never"; else last="$(date -d "@${last}" '+%Y-%m-%d %H:%M')"; fi
    echo "The last good backup is older than 2 days (${last})."
    cmd_notify "Novrin Server: backups are stale" "No good backup in over 2 days (last: ${last}). See: novrin-server backup status" high
}
bk_status() {
    local t last
    echo "Targets:"
    [[ -n "$(bk_targets)" ]] || echo "  none yet: sudo novrin-server backup setup usb | rest <url> | sftp <user@host:/path>"
    for t in $(bk_targets); do echo "  ${t}: $(bk_repo "${t}" | sed 's|//[^/@]*@|//***@|')"; done
    last="$(cat "${BK_LAST}" 2> /dev/null || true)"
    if [[ "${last}" =~ ^[0-9]+$ ]]; then last="$(date -d "@${last}" '+%Y-%m-%d %H:%M')"; else last="never"; fi
    echo "Last good backup: ${last}"
    echo "Nightly timer: $(systemctl is-enabled novrin-backup.timer 2> /dev/null || true)"
    systemctl list-timers --no-pager novrin-backup.timer novrin-backup-stale.timer 2> /dev/null || true
    for t in $(bk_targets); do
        if bk_reachable "${t}"; then
            echo "Latest snapshots on ${t}:"
            bk_restic "${t}" snapshots --latest 3 || true
            bk_release "${t}"
        else
            echo "${t}: not reachable now"
        fi
    done
}

# --- restore ------------------------------------------------------------------------------------------------
BK_DUMP="" BK_HINT=""
bk_db_hint() {  # bk_db_hint ID: BK_DUMP, the dump to load after restoring a database app, and BK_HINT, how
    local f c
    BK_DUMP="" BK_HINT=""
    case "$1" in
        postgres) f=postgres.sql c='sudo podman exec -i novrin-postgres psql -U postgres' ;;
        mariadb) f=mariadb.sql c="sudo podman exec -i novrin-mariadb sh -c 'MYSQL_PWD=\"\$MARIADB_ROOT_PASSWORD\" mariadb -uroot'" ;;
        immich) f=immich-db.sql c='sudo podman exec -i novrin-immich-db psql -U postgres' ;;
        supabase) f=supabase.sql
            # shellcheck disable=SC2016 # a command printed for the user to run, not run here
            c='sudo podman exec -i -e PGPASSWORD="$(sudo sed -n s/^POSTGRES_PASSWORD=//p /var/lib/novrin-server/secrets/supabase.env)" supabase-db psql -U supabase_admin -h 127.0.0.1' ;;
        mongodb) f=mongodb.archive c="sudo podman exec -i novrin-mongodb bash -c 'mongorestore --archive --username=root --authenticationDatabase=admin --config=<(printf \"password: %s\\n\" \"\$MONGO_INITDB_ROOT_PASSWORD\")'" ;;
        *) return 0 ;;
    esac
    BK_DUMP="${f}"
    BK_HINT="${c} < /var/lib/novrin-server/backup-dumps/${f}"
}
bk_lists() {  # bk_lists PATH LISTING: a line of the restic ls LISTING is PATH or is inside it
    local l
    while IFS= read -r l; do [[ "${l}" == "$1" || "${l}" == "$1"/* ]] && return 0; done <<< "$2"
    return 1
}
bk_restore() {  # bk_restore ID [--snapshot ID] [--yes]: a dry run unless --yes
    local id="" snap=latest yes=0 t path aside list u stamp dump
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --snapshot) [[ $# -ge 2 && "$2" =~ ^[0-9a-f]{8,64}$ ]] || die "usage: novrin-server restore <id> [--snapshot <ID>] [--yes]"; snap="$2"; shift 2 ;;
            --yes) yes=1; shift ;;
            *) [[ -z "${id}" && "$1" != -* ]] || die "usage: novrin-server restore <id> [--snapshot <ID>] [--yes]"; id="$1"; shift ;;
        esac
    done
    [[ -n "${id}" ]] || die "usage: novrin-server restore <id> [--snapshot <ID>] [--yes]"
    app "${id}"
    need_root
    backup_setup_check
    t="$(bk_pick)" || die "no backup target is reachable (is the USB drive connected? is the tailnet up?)"
    path="${STATE}/${id}"
    list="$(bk_restic "${t}" ls --recursive "${snap}" "${path}")" || { bk_release "${t}"; die "could not read snapshot ${snap} on ${t}"; }
    bk_lists "${path}" "${list}" || { bk_release "${t}"; die "snapshot ${snap} on ${t} has nothing in ${path}: nothing was changed"; }
    echo "From snapshot ${snap} on ${t}, ${A_NAME} would be restored into ${path}:"
    sed -n '1,40p' <<< "${list}"
    echo "($(grep -c . <<< "${list}") lines)"
    echo "The current ${path} would move aside to ${path}.before-restore-<date> (it is never deleted)."
    bk_db_hint "${id}"
    local -a inc=(--include "${path}")
    [[ -z "${BK_DUMP}" ]] || inc+=(--include "${BK_DUMPS}/${BK_DUMP}")
    if [[ ${yes} -eq 0 ]]; then
        bk_release "${t}"
        echo "Nothing was changed (dry run). To restore: sudo novrin-server restore ${id}$([[ "${snap}" == latest ]] || echo " --snapshot ${snap}") --yes"
        return 0
    fi
    app "${id}"
    for u in $(units); do systemctl stop "${u}" || true; done
    stamp="$(date +%Y%m%d-%H%M%S)"
    aside="${path}.before-restore-${stamp}"
    if [[ -e "${path}" ]]; then mv "${path}" "${aside}"; echo "Moved the current folder aside to ${aside}."; fi
    dump="${BK_DUMPS}/${BK_DUMP}"
    if [[ -n "${BK_DUMP}" && -e "${dump}" ]]; then
        mv "${dump}" "${dump}.before-restore-${stamp}"; echo "Moved the current dump aside to ${dump}.before-restore-${stamp}."
    fi
    bk_restic "${t}" restore "${snap}" --target / "${inc[@]}" \
        || { bk_release "${t}"; die "the restore failed; your previous data is in ${aside}. ${A_NAME} was left stopped."; }
    bk_release "${t}"
    echo "Restored ${path} from snapshot ${snap}."
    if [[ -n "${BK_DUMP}" ]]; then
        echo "Its database is not in the folder: load the dump yourself once ${A_NAME} is up:"
        echo "  ${BK_HINT}"
    fi
    for u in $(units); do systemctl start "${u}"; done
    echo "${A_NAME} is started again."
}

cmd_main() {
    need_root
    case "${1:-} $#" in
        setup\ *) shift; bk_setup "$@" ;;
        "run 1") bk_run ;;
        "status 1") bk_status ;;
        "now 1")
            backup_setup_check
            echo "Backing up now (this can take a while; follow it with: journalctl -fu novrin-backup)..."
            systemctl start novrin-backup.service || die "the backup failed: journalctl -u novrin-backup"
            echo "Backup done." ;;
        "stale-check 1") bk_stale_check ;;
        *) usage ;;
    esac
}
