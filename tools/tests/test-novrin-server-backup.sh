#!/usr/bin/env bash
# Tests for Novrin Server's nightly restic backups (commands.d/backup.sh, restore.sh): the USB drive is
# a mount unit and is never formatted, a missing drive is skipped with an alert, dumps only for running
# apps, the MariaDB password never in argv, retention 7/4/6, restore is a dry run unless --yes and
# moves the old folder aside, and the staleness alert. Runs novrin-server in a temporary root with
# stubs (the approach of test-novrin-server-remote.sh); no real disk or repository is touched.
# Usage: bash tools/tests/test-novrin-server-backup.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRV="$(cd "${HERE}/../../desktop/shell/runtime/server" && pwd)"
BIN="${SRV}/bin/novrin-server"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass=0; fail=0
result() { if [[ "$2" -eq 0 ]]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }

STUBS="${WORK}/bin"; CALLS="${WORK}/calls.log"; ENVLOG="${WORK}/env.log"; OUT="${WORK}/out"; ERR="${WORK}/err"
mkdir -p "${STUBS}"
cat > "${STUBS}/stub" <<'STUB'
#!/usr/bin/env bash
# Records every call. USB_PRESENT=1: the drive mounts. ACTIVE: the units that are running.
me="$(basename "$0")"
case "${me}" in
    restic) echo "restic $* REPO=${RESTIC_REPOSITORY:-} PWFILE=${RESTIC_PASSWORD_FILE:-} CACHE=${RESTIC_CACHE_DIR:-}" >> "${CALLS}"
        echo "restic REST=${RESTIC_REST_USERNAME:-}:${RESTIC_REST_PASSWORD:-}" >> "${ENVLOG}" ;;
    podman) echo "podman $*" >> "${CALLS}"; echo "podman MYSQL_PWD=${MYSQL_PWD:-}" >> "${ENVLOG}" ;;
    # curl: the message itself comes on stdin (--data-binary @-); log it after the arguments.
    curl) echo "curl $* $( [[ " $* " == *" @- "* ]] && cat )" >> "${CALLS}" ;;
    *) echo "${me} $*" >> "${CALLS}" ;;
esac
case "${me} $1" in
    "systemctl is-enabled") echo enabled ;;
    "systemctl is-active") [[ " ${ACTIVE:-} " == *" $3 "* ]] || exit 3 ;;
    "systemctl start") [[ "$2" != *.mount || "${USB_PRESENT:-0}" == 1 ]] || exit 1 ;;
    "mountpoint -q") [[ "${USB_PRESENT:-0}" == 1 ]] || exit 1 ;;
    "systemd-escape -p") echo 'var-mnt-novrin\x2dbackup.mount' ;;
    "lsblk -dnr") echo "sda 0 sata"; echo "sdb 1 usb" ;;
    "lsblk -dno") echo "${FSTYPE:-ext4}" ;;
    "lsblk -o") echo "NAME UUID FSTYPE SIZE LABEL MOUNTPOINT"; echo "sdb1 1234-ABCD exfat 1T BACKUP" ;;
    "podman exec") echo "-- dump --" ;;
    "restic ls") echo "snapshot 1234abcd"; echo "${LS_PATH:-${*: -1}}/data/file.txt" ;;  # LS_PATH: a snapshot of another folder
    "restic cat") [[ -z "${NOREPO:-}" ]] || exit 1 ;;
esac
exit 0
STUB
chmod +x "${STUBS}/stub"
for s in systemctl podman mountpoint lsblk systemd-escape restic curl mkfs mkfs.ext4 mkfs.exfat mkfs.vfat \
    wipefs parted sgdisk sfdisk fdisk; do ln -s stub "${STUBS}/${s}"; done
export PATH="${STUBS}:${PATH}" CALLS ENVLOG

mkroot() {  # mkroot DIR: the files build_files/server.sh installs, at the same paths under DIR
    mkdir -p "$1/usr/share/novrin-server/caddy" "$1/usr/share/containers/systemd" "$1/usr/lib/systemd/system"
    cp "${SRV}/apps.tsv" "$1/usr/share/novrin-server/apps.tsv"
    cp -r "${SRV}/prepare.d" "${SRV}/config" "${SRV}/commands.d" "${SRV}/hooks.d" "$1/usr/share/novrin-server/"
    cp -r "${SRV}/caddy/Caddyfile" "${SRV}/caddy/apps" "$1/usr/share/novrin-server/caddy/"
    cp -r "${SRV}/quadlets"/* "$1/usr/share/containers/systemd/"
    cp "${SRV}/systemd"/*.service "${SRV}/systemd"/*.timer "$1/usr/lib/systemd/system/"
    mkdir -p "$1/etc" "$1/var/lib/novrin-server/secrets"
    printf '/dev/sda1 / ext4 defaults 0 1\n' > "$1/etc/fstab"
    printf 'NTFY_TOKEN=tok\n' > "$1/var/lib/novrin-server/secrets/ntfy.env"
    printf 'MARIADB_ROOT_PASSWORD=Sekr3tMariaPw\n' > "$1/var/lib/novrin-server/secrets/mariadb.env"
}
ns() { : > "${CALLS}"; : > "${ENVLOG}"; "${BIN}" "$@" > "${OUT}" 2> "${ERR}"; }
called() { grep -qE -- "$1" "${CALLS}"; }
T="${WORK}/root"; mkroot "${T}"; export NOVRIN_SERVER_ROOT="${T}"
UNIT="${T}/etc/systemd/system/var-mnt-novrin\\x2dbackup.mount"
BENV="${T}/etc/novrin-server/backup.env"
FORMAT='^(mkfs|mkfs\.[a-z0-9]+|wipefs|parted|sgdisk|sfdisk|fdisk) '
fstab_sum="$(cksum < "${T}/etc/fstab")"

ns enable backups; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'backup setup' "${ERR}" && ! called '^systemctl enable'
result "enable backups without a target refuses, points to backup setup, enables nothing" $?

ns backup setup usb; rc=$?
[[ ${rc} -eq 0 ]] && grep -q '1234-ABCD' "${OUT}" && called '^lsblk -dnr' && [[ ! -e "${UNIT}" ]]
result "setup usb without a UUID lists the removable and USB drives, writes nothing" $?

FSTYPE=crypto_LUKS USB_PRESENT=1 ns backup setup usb 1234-ABCD; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'crypto_LUKS' "${ERR}" && grep -q 'never formats' "${ERR}" && [[ ! -e "${UNIT}" ]] \
    && ! called "${FORMAT}"
result "setup usb refuses a filesystem restic can't write to, and formats nothing" $?

USB_PRESENT=1 NOREPO=1 ns backup setup usb 1234-ABCD; rc=$?
[[ ${rc} -eq 0 && -f "${UNIT}" ]] && grep -qx 'What=/dev/disk/by-uuid/1234-ABCD' "${UNIT}" \
    && grep -qx 'Where=/var/mnt/novrin-backup' "${UNIT}" && grep -qx 'Options=nofail,noatime' "${UNIT}" \
    && ! grep -q '^\[Install\]' "${UNIT}" && grep -qx 'BACKUP_USB_UUID=1234-ABCD' "${BENV}" \
    && called '^restic init REPO=.*/var/mnt/novrin-backup/novrin-restic' \
    && called '^systemctl enable --now novrin-backup.timer novrin-backup-stale.timer' \
    && ! called "${FORMAT}"
result "setup usb writes the by-uuid mount unit (nofail, no [Install]), inits the repo, never runs mkfs/wipefs/parted/sgdisk" $?

pw="$(sed -n 's/^RESTIC_PASSWORD=//p' "${T}/var/lib/novrin-server/secrets/backups.env")"
[[ -n "${pw}" ]] && grep -q "Keep a copy of this password somewhere safe (password manager): without it" "${OUT}" \
    && ! grep -qF "${pw}" "${OUT}" "${CALLS}" \
    && [[ "$(stat -c %a "${T}/var/lib/novrin-server/secrets/backups.restic-password")" == 600 ]] \
    && called 'PWFILE=[^ ]*/backups.restic-password( |$)'
result "setup makes the password once, says to keep it, hides it off a tty, gives restic a 0600 file" $?

[[ "$(cksum < "${T}/etc/fstab")" == "${fstab_sum}" ]] && ! grep -rqs novrin-backup "${T}/etc/fstab"
result "fstab is untouched" $?

ns backup setup rest http://100.64.0.2:8000/novrin < /dev/null; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'BACKUP_REST_URL=http://100.64.0.2:8000/novrin' "${BENV}" && ! called '^restic init'
result "setup rest stores the URL and keeps an existing repository" $?

ns backup setup rest https://u:S3cretInUrl@h/ < /dev/null; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'leave the user name and password out of the URL' "${ERR}" \
    && ! grep -rqF 'S3cretInUrl' "${CALLS}" "${BENV}" "${T}/var/lib/novrin-server/secrets" && ! called '^restic'
result "setup rest refuses a URL with a user and password, stores nothing, runs nothing with it" $?

printf 'alice\nRestS3cretPw\n' | ns backup setup rest http://100.64.0.2:8000/novrin; rc=$?
BSEC="${T}/var/lib/novrin-server/secrets/backups.env"
[[ ${rc} -eq 0 && "$(stat -c %a "${BSEC}")" == 600 ]] && grep -qx 'RESTIC_REST_USERNAME=alice' "${BSEC}" \
    && grep -qx 'RESTIC_REST_PASSWORD=RestS3cretPw' "${BSEC}" && ! grep -qF 'RestS3cretPw' "${BENV}" "${CALLS}" \
    && grep -qx 'restic REST=alice:RestS3cretPw' "${ENVLOG}"
result "setup rest reads the login from stdin into secrets/backups.env (0600); restic gets it through the environment" $?
ns backup setup rest http://100.64.0.2:8000/novrin < /dev/null; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'RESTIC_REST_PASSWORD=RestS3cretPw' "${BSEC}"
result "setup rest from a script with nothing on stdin keeps the stored login" $?
printf 'bob\nPw with edge \n' | ns backup setup rest http://100.64.0.2:8000/novrin; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'RESTIC_REST_USERNAME=bob' "${BSEC}" && grep -qx 'RESTIC_REST_PASSWORD=Pw with edge ' "${BSEC}"
result "setup rest keeps the spaces around a password (leading and trailing)" $?
printf 'alice\nRestS3cretPw\n' | ns backup setup rest http://100.64.0.2:8000/novrin
result "setup rest login restored for the next tests" $?

ACTIVE="novrin-postgres.service novrin-mariadb.service" USB_PRESENT=0 ns backup run; rc=$?
D="${T}/var/lib/novrin-server/backup-dumps"
[[ ${rc} -eq 0 ]] && called '^curl .*backup skipped: USB drive not connected' \
    && called '^restic backup --exclude-caches --exclude-file .*/config/backups/excludes .* REPO=rest:http://100.64.0.2:8000/novrin' \
    && ! called '^restic backup .*REPO=.*/var/mnt/' && [[ -s "${T}/var/lib/novrin-server/backup-last-ok" ]]
result "run with the USB drive missing notifies and skips it, and still backs up to the rest target" $?
grep -qx 'restic REST=alice:RestS3cretPw' "${ENVLOG}" && ! grep -qF 'RestS3cretPw' "${CALLS}"
result "run: the rest-server login reaches restic in its environment, never argv" $?

[[ -s "${D}/postgres.sql" && -s "${D}/mariadb.sql" && ! -e "${D}/mongodb.archive" && ! -e "${D}/immich-db.sql" ]] \
    && [[ "$(stat -c %a "${D}")" == 700 ]] && ! ls "${D}"/*.tmp > /dev/null 2>&1 \
    && called '^podman exec novrin-postgres pg_dumpall -U postgres' && called '^podman exec -e MYSQL_PWD novrin-mariadb mariadb-dump' \
    && ! called '^podman exec .*(novrin-mongodb|novrin-immich-db|supabase-db|novrin-forgejo)'
result "dumps only for the running apps, into a 0700 folder" $?

! grep -qF 'Sekr3tMariaPw' "${CALLS}" && grep -qx 'podman MYSQL_PWD=Sekr3tMariaPw' "${ENVLOG}"
result "the MariaDB password goes through the environment, never argv" $?

called '^restic forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6 '
result "retention is forget --prune 7 daily, 4 weekly, 6 monthly" $?

N="${T}/var/lib/novrin-server/nextcloud"; mkdir -p "${N}"; echo precious > "${N}/marker"
ns restore nextcloud; rc=$?
[[ ${rc} -eq 0 && "$(cat "${N}/marker")" == precious ]] && ! ls -d "${N}".before-restore-* > /dev/null 2>&1 \
    && called '^restic ls --recursive latest .*/var/lib/novrin-server/nextcloud' \
    && ! called '^restic restore' && ! called '^systemctl stop' && grep -q 'Nothing was changed' "${OUT}"
result "restore without --yes is a dry run: lists, changes nothing" $?

ns restore nextcloud --yes; rc=$?
aside="$(find "$(dirname "${N}")" -maxdepth 1 -name 'nextcloud.before-restore-*' | head -n 1)"
[[ ${rc} -eq 0 && -n "${aside}" && "$(cat "${aside}/marker" 2> /dev/null)" == precious ]] \
    && called '^systemctl stop novrin-nextcloud.service' && called '^restic restore latest --target / --include .*/var/lib/novrin-server/nextcloud' \
    && called '^systemctl start novrin-nextcloud.service'
result "restore --yes stops the app, moves the old folder aside (not deleted), restores, starts it" $?

mkdir -p "${N}"; echo current > "${N}/marker"  # the stubbed restore wrote nothing back
LS_PATH="${N}.old" ns restore nextcloud --yes; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'has nothing in .*/var/lib/novrin-server/nextcloud' "${ERR}" && [[ "$(cat "${N}/marker")" == current ]] \
    && [[ "$(find "$(dirname "${N}")" -maxdepth 1 -name 'nextcloud.before-restore-*' | wc -l)" -eq 1 ]] \
    && ! called '^systemctl stop' && ! called '^restic restore'
result "restore --yes from a snapshot without the app's folder refuses and moves nothing" $?

echo old-dump > "${D}/postgres.sql"
ns restore postgres --yes; rc=$?
olddump="$(find "${D}" -maxdepth 1 -name 'postgres.sql.before-restore-*' | head -n 1)"
[[ ${rc} -eq 0 && -n "${olddump}" && "$(cat "${olddump}")" == old-dump ]]
result "restore of a database app moves the current dump aside first" $?
[[ ${rc} -eq 0 ]] && grep -q 'backup-dumps/postgres.sql' "${OUT}" && grep -q 'psql -U postgres' "${OUT}" \
    && called '^restic restore .*--include .*/backup-dumps/postgres.sql' && ! called 'psql'
result "restore of a database app names the dump and the command, and does not load it" $?

echo $(( $(date +%s) - 3 * 86400 )) > "${T}/var/lib/novrin-server/backup-last-ok"
ns backup stale-check; rc=$?
[[ ${rc} -eq 0 ]] && called '^curl .*Title: Novrin Server: backups are stale'
result "stale-check notifies when the last good backup is 3 days old" $?

date +%s > "${T}/var/lib/novrin-server/backup-last-ok"
ns backup stale-check; rc=$?
[[ ${rc} -eq 0 ]] && ! called '^curl'
result "stale-check is quiet after a recent backup" $?

T2="${WORK}/root2"; mkroot "${T2}"
NOVRIN_SERVER_ROOT="${T2}" ns backup stale-check; rc=$?
[[ ${rc} -eq 0 ]] && ! called '^curl'
result "stale-check is quiet before setup" $?

ns enable backups; rc=$?
[[ ${rc} -eq 0 ]] && called '^systemctl enable --now novrin-backup.timer novrin-backup-stale.timer'
result "enable backups after setup turns both timers on" $?

# R51-1: run as the nightly service runs it, with no $HOME: restic still gets a cache folder
env -u HOME -u XDG_CACHE_HOME -u RESTIC_CACHE_DIR USB_PRESENT=1 bash -c '"$0" backup run > "$1" 2> "$2"' "${BIN}" "${OUT}" "${ERR}"; rc=$?
[[ ${rc} -eq 0 ]] && called "^restic backup .*CACHE=${T}/var/cache/novrin-backup\$" && [[ -d "${T}/var/cache/novrin-backup" ]]
result "backup run without \$HOME gives restic its own cache folder" $?
grep -qx 'CacheDirectory=novrin-backup' "${SRV}/systemd/novrin-backup.service" \
    && grep -qx 'Environment=RESTIC_CACHE_DIR=%C/novrin-backup' "${SRV}/systemd/novrin-backup.service"
result "the nightly service gives restic a cache folder" $?

echo "${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
