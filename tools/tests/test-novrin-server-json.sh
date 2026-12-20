#!/usr/bin/env bash
# Tests for novrin-server's machine output (R44), read by the Cockpit page: list --json (its shape),
# and that the text of list and status stays the same (a small fixture catalog, so catalog changes do
# not touch it); list works as a normal user when caddy.env is unreadable; enable --dry-run's plan, which
# enable itself follows (R44-3); overview --json (R44-4): its shape, its values, a failing part, no
# secret, and that the text of ssh status, backup stale-check and autoupdate status stays the same.
# Runs in temporary roots with stubs, as a normal user. Usage: bash tools/tests/test-novrin-server-json.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRV="$(cd "${HERE}/../../desktop/shell/runtime/server" && pwd)"
BIN="${SRV}/bin/novrin-server"
WORK="$(mktemp -d)"; trap 'chmod -R u+rwX "${WORK}"; rm -rf "${WORK}"' EXIT
pass=0; fail=0
result() { if [[ "$2" -eq 0 ]]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }
command -v jq >/dev/null || { echo "FAIL jq is not installed (novrin-server's JSON output needs it)"; exit 1; }

STUBS="${WORK}/bin"; CALLS="${WORK}/calls.log"; OUT="${WORK}/out"; ERR="${WORK}/err"; UNITS="${WORK}/enabled"
mkdir -p "${STUBS}"; : > "${UNITS}"
cat > "${STUBS}/stub" <<'STUB'
#!/usr/bin/env bash
# Records every call; systemctl answers from ${UNITS} (enabled and running units, one per line).
me="$(basename "$0")"
echo "${me} $*" >> "${CALLS}"
case "${me} $1" in
    "systemctl is-enabled") grep -qxF "${*: -1}" "${UNITS}" ;;
    "systemctl is-active") if grep -qxF "${*: -1}" "${UNITS}"; then echo active; else echo inactive; exit 3; fi ;;
esac
STUB
chmod +x "${STUBS}/stub"
for s in systemctl tailscale podman pkexec; do ln -s stub "${STUBS}/${s}"; done
export PATH="${STUBS}:${PATH}" CALLS UNITS
ns() { : > "${CALLS}"; "${BIN}" "$@" > "${OUT}" 2> "${ERR}"; }

mkroot() {  # the real catalog, plugins and quadlets, as build_files/server.sh installs them
    mkdir -p "$1/usr/share/novrin-server" "$1/usr/share/containers/systemd"
    cp "${SRV}/apps.tsv" "$1/usr/share/novrin-server/apps.tsv"
    cp -r "${SRV}/commands.d" "${SRV}/config" "$1/usr/share/novrin-server/"
    cp -r "${SRV}/quadlets"/. "$1/usr/share/containers/systemd/"
}
R="${WORK}/root"; mkroot "${R}"; export NOVRIN_SERVER_ROOT="${R}"

# --- list --json ---------------------------------------------------------------------------------
on_app() {  # on_app ROOT UNIT: a default-off container app switched on (the drop-in enable writes)
    mkdir -p "$1/etc/containers/systemd/$2.container.d"; : > "$1/etc/containers/systemd/$2.container.d/50-novrin-enable.conf"
}
on_app "${R}" novrin-postgres; echo novrin-postgres.service >> "${UNITS}"
ns list --json && jq -e '(.apps | type == "array" and length > 30) and all(.apps[];
        (.id, .name, .category, .default, .ram, .description | type == "string")
        and (.on, .soon | type == "boolean") and (.image | type == "string" or type == "null")
        and (.address | type == "string" or type == "null") and (.deps | type == "array")
        and (.units | type == "array" and length > 0 and all(.[]; (.name, .active | type == "string"))))' "${OUT}" >/dev/null
result "list --json: every app with its keys and their types" $?
HOSTNAME_T="$(uname -n | cut -d. -f1)" jq -e '.apps[] | select(.id == "nextcloud") | .deps == ["postgres"]
        and .category == "files" and .on == false and .address == "https://\(env.HOSTNAME_T).local:8402/"' "${OUT}" >/dev/null
result "list --json: nextcloud needs postgres, is off, and has its address" $?
jq -e '(.apps[] | select(.id == "postgres") | .on == true and .units == [{name: "novrin-postgres.service", active: "active"}])
        and (.apps[] | select(.id == "postgres") | .address == null)
        and (.apps[] | select(.id == "immich") | [.units[].name] | length == 3)' "${OUT}" >/dev/null
result "list --json: an app that is on, its unit's state, no address, several units" $?

# --- the text of list and status does not change (fixture catalog) --------------------------------
F="${WORK}/fixture"; Q="${F}/usr/share/containers/systemd"
mkdir -p "${F}/usr/share/novrin-server" "${Q}/novrin-home.container.d" "${F}/etc/novrin-server/pinned" \
    "${F}/etc/containers/systemd/novrin-cloud.container.d" "${F}/var/lib/novrin-server"
{
    printf 'id\tname\tcategory\tdefault\tram\tport\tinternal\tunits\tdeps\tdescription\n'
    printf 'web\tWeb server\tcore\ton\t30 MB\t-\t-\tcaddy.service\t-\tServes the sites\n'
    printf 'home\tStart page\tcore\ton\t50 MB\t443\t127.0.0.1:3000\tnovrin-home.service\t-\tLinks\n'
    printf 'db\tDatabase\tdatabases\toff\t200 MB\t-\t127.0.0.1:5432\tnovrin-db.service\t-\tA database\n'
    printf 'cloud\tCloud\tfiles\toff\t500 MB\t8402\t-\tnovrin-cloud.service\tdb\tFiles\n'
    printf 'mqtt\tBroker\tsmarthome\toff\t20 MB\tdirect:1883\t-\tnovrin-mqtt.service\t-\tMQTT\n'
    printf 'pub\tPublic\tremote\toff\t60 MB\tpublic\t-\tnovrin-pub.service\t-\tOn the internet\n'
    printf 'multi\tTwo units\tmedia\toff\t1 GB\t8404\t-\tnovrin-multi.service,novrin-multi-db.service\tdb,cloud\tTwo\n'
    printf 'later\tNot yet\tcode\toff\t1 GB\t8410\t-\tnovrin-later.service\t-\tSoon\n'
} > "${F}/usr/share/novrin-server/apps.tsv"
for q in home db cloud mqtt pub multi multi-db; do printf '[Container]\nImage=example.org/%s:1@sha256:0\n' "${q}" > "${Q}/novrin-${q}.container"; done
printf '[Container]\nAutoUpdate=registry\n' > "${Q}/novrin-home.container.d/40-novrin-autoupdate.conf"
printf '[Container]\nAutoUpdate=registry\n' > "${F}/etc/containers/systemd/novrin-cloud.container.d/40-novrin-autoupdate.conf"
: > "${F}/etc/novrin-server/pinned/db"
printf 'NOVRIN_SERVER_NAME=box.local\nNOVRIN_PUBLIC_NAME=pub.example.net\n' > "${F}/var/lib/novrin-server/caddy.env"
chmod 0600 "${F}/var/lib/novrin-server/caddy.env"
printf '%s\n' caddy.service novrin-db.service novrin-multi.service > "${UNITS}"
# What the R43 novrin-server printed for this root.
cat > "${WORK}/list.want" <<'WANT'
ID             NAME                                   ON   IMAGE   RAM                                ADDRESS
web            Web server                             on   -       30 MB                              -
home           Start page                             on   auto    50 MB                              https://box.local/
db             Database                               off  pinned  200 MB                             127.0.0.1:5432 (this machine only)
cloud          Cloud                                  off  auto    500 MB                             https://box.local:8402/
mqtt           Broker                                 off  shipped 20 MB                              mqtt://box.local:1883
pub            Public                                 off  shipped 60 MB                              https://pub.example.net/
multi          Two units                              off  shipped 1 GB                               https://box.local:8404/
later          Not yet                                soon -       1 GB                               https://box.local:8410/
WANT
cat > "${WORK}/status.want" <<'WANT'
web: on  -
    caddy.service: active
home: on  https://box.local/
    novrin-home.service: inactive
WANT
NOVRIN_SERVER_ROOT="${F}" ns list && cmp -s "${WORK}/list.want" "${OUT}"
result "list: the text is unchanged (on/off/soon, pinned/auto/shipped, every kind of address)" $?
NOVRIN_SERVER_ROOT="${F}" ns status && cmp -s "${WORK}/status.want" "${OUT}" \
    && NOVRIN_SERVER_ROOT="${F}" ns status multi && printf '%s\n' 'multi: off (turn on: novrin-server enable multi)' \
        '    novrin-multi.service: active' '    novrin-multi-db.service: inactive' | cmp -s - "${OUT}"
result "status: the text is unchanged (all apps, and one app with two units)" $?

# --- a normal user, caddy.env unreadable (0600 root:root on a real server) ------------------------
if [[ ${EUID} -eq 0 ]]; then
    echo "skip caddy.env unreadable: running as root, who reads it anyway"
else
    chmod 000 "${F}/var/lib/novrin-server/caddy.env"
    host="$(uname -n | cut -d. -f1).local"
    NOVRIN_SERVER_ROOT="${F}" ns list && grep -qE "^home .* https://${host}/\$" "${OUT}" && [[ ! -s "${ERR}" ]] \
        && NOVRIN_SERVER_ROOT="${F}" ns list --json && jq -e '.apps[] | select(.id == "pub") | .address == null' "${OUT}" >/dev/null
    result "list as a normal user with caddy.env unreadable: the host name, and no errors" $?
    chmod 0600 "${F}/var/lib/novrin-server/caddy.env"
fi

# --- enable --dry-run (R44-3): the plan enable follows, and nothing changes --------------------------
snap() { find "$1" -printf '%p %s %T@\n' | sort; }
rm "${R}/etc/containers/systemd/novrin-postgres.container.d/50-novrin-enable.conf"
snap "${R}" > "${WORK}/before"
ns enable nextcloud --dry-run --json && jq -e '. == {id: "nextcloud", pulls: ["postgres"], already_on: []}' "${OUT}" >/dev/null \
    && ns enable nextcloud --dry-run && [[ "$(cat "${OUT}")" == "Would turn on postgres (needed by nextcloud)" ]]
result "enable nextcloud --dry-run with postgres off: it would turn postgres on" $?
snap "${R}" | cmp -s "${WORK}/before" - && ! grep -qvE '^systemctl is-enabled ' "${CALLS}"
result "enable --dry-run changes nothing in the root and only asks systemctl is-enabled" $?
on_app "${R}" novrin-postgres
ns enable nextcloud --dry-run --json && jq -e '. == {id: "nextcloud", pulls: [], already_on: ["postgres"]}' "${OUT}" >/dev/null \
    && ns enable nextcloud --dry-run && [[ "$(cat "${OUT}")" == "Already on: postgres (needed by nextcloud)" ]]
result "enable nextcloud --dry-run with postgres on: already_on" $?
ns enable postgres --dry-run --json && jq -e '. == {id: "postgres", pulls: [], already_on: []}' "${OUT}" >/dev/null \
    && ns enable postgres --dry-run && [[ ! -s "${OUT}" ]]
result "enable postgres --dry-run (no dependencies): empty lists, no lines" $?
# The fixture: multi needs db and cloud, cloud needs db; db is off (no drop-in), so both are pulled.
NOVRIN_SERVER_ROOT="${F}" ns enable multi --dry-run --json && jq -e '.pulls == ["db", "cloud"] and .already_on == []' "${OUT}" >/dev/null
result "enable --dry-run: a dependency's dependencies first, each once" $?
L="${WORK}/loop"; cp -a "${F}" "${L}"
printf 'loopa\tA\tcode\toff\t1 MB\t-\t-\tnovrin-loopa.service\tloopb\tA\nloopb\tB\tcode\toff\t1 MB\t-\t-\tnovrin-loopb.service\tloopa\tB\n' \
    >> "${L}/usr/share/novrin-server/apps.tsv"
NOVRIN_SERVER_ROOT="${L}" timeout 10 "${BIN}" enable loopa --dry-run --json > "${OUT}" 2> "${ERR}" \
    && jq -e '. == {id: "loopa", pulls: ["loopb"], already_on: []}' "${OUT}" >/dev/null
result "enable --dry-run: a loop in the deps stops" $?
E="${WORK}/enable"; cp -a "${F}" "${E}"
NOVRIN_SERVER_ROOT="${E}" ns enable multi && [[ "$(grep '^Turning on' "${OUT}")" == $'Turning on db (needed by multi)\nTurning on cloud (needed by multi)' ]] \
    && [[ -f "${E}/etc/containers/systemd/novrin-db.container.d/50-novrin-enable.conf" \
        && -f "${E}/etc/containers/systemd/novrin-cloud.container.d/50-novrin-enable.conf" ]]
result "enable multi follows the plan: db, then cloud, each turned on once" $?
ns enable nextcloud --json > /dev/null 2>&1; [[ $? -eq 2 ]]
result "enable <id> with a stray flag shows the usage" $?

# --- overview --json (R44-4) ------------------------------------------------------------------------
OV_KEYS='["server_name","remote","public_name","ssh","exit_node","vpn","backup","autoupdate","ca","home_network"]'
O1="${WORK}/ov-fresh"; mkroot "${O1}"; : > "${UNITS}"
NOVRIN_SERVER_ROOT="${O1}" ns overview --json && jq -e --argjson keys "${OV_KEYS}" '(keys_unsorted == $keys)
        and (.server_name | type == "string" and length > 0)
        and .remote == {on: false, url: null} and .public_name == null
        and .ssh == {on: false} and .exit_node == {on: false}
        and .vpn == {enabled: false, port: 51820, endpoint: null, devices: 0}
        and .backup == {targets: [], last_ok: null, stale: false}
        and (.autoupdate | type == "object" and (keys | sort) == ["auto_update", "next_run", "pinned"] and all(.[]; type == "string"))
        and .ca == {present: false, fingerprint: null, url: null}' "${OUT}" >/dev/null
result "overview --json, nothing set up: exit 0, every key, off/null, no VPN devices" $?

O2="${WORK}/ov-setup"; mkroot "${O2}"; V="${O2}/var/lib/novrin-server"; OV_SECRET="planted-web-password-$$-Zq9"
mkdir -p "${V}/wireguard" "${O2}/etc/novrin-server/pinned" "${O2}/etc/pki/ca-trust/source/anchors"
printf 'NOVRIN_SERVER_NAME=box.local\nNOVRIN_SERVER_TS_NAME=box.tail1.ts.net\nNOVRIN_PUBLIC_NAME=home.example.org\nWEB_PASSWORD=%s\n' \
    "${OV_SECRET}" > "${V}/caddy.env"
printf 'BACKUP_USB_UUID=1234-ABCD\n' > "${O2}/etc/novrin-server/backup.env"; chmod 0600 "${V}/caddy.env" "${O2}/etc/novrin-server/backup.env"
echo home.example.org > "${V}/wireguard/endpoint"; printf 'phone\nlaptop\n' > "${V}/wireguard/devices.list"
OV_LAST=$(( $(date +%s) - 3600 )); echo "${OV_LAST}" > "${V}/backup-last-ok"
: > "${O2}/etc/novrin-server/pinned/nextcloud"
ANCHOR="${O2}/etc/pki/ca-trust/source/anchors/novrin-server-caddy.crt"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "${WORK}/ca.key" -out "${ANCHOR}" \
    -subj /CN=overview-test -days 2 >/dev/null 2>&1
OV_FP="$(openssl x509 -noout -fingerprint -sha256 -in "${ANCHOR}" | sed 's/^[^=]*=//')"
TSB="${WORK}/ts-bin"; mkdir -p "${TSB}"  # tailscale whose prefs advertise the exit node
printf '#!/usr/bin/env bash\n[[ "$*" == "debug prefs" ]] && echo %q\n' '{"AdvertiseRoutes": ["0.0.0.0/0", "::/0"]}' > "${TSB}/tailscale"
chmod +x "${TSB}/tailscale"
printf '%s\n' sshd.service wg-quick@wg0.service > "${UNITS}"
ovs() { NOVRIN_SERVER_ROOT="$1" PATH="${TSB}:${PATH}" ns overview --json; }
ovs "${O2}" && OV_FP="${OV_FP}" OV_LAST="${OV_LAST}" jq -e --argjson keys "${OV_KEYS}" '(keys_unsorted == $keys)
        and .server_name == "box.local" and .remote == {on: true, url: "https://box.tail1.ts.net/"}
        and .public_name == "home.example.org" and .ssh == {on: true} and .exit_node == {on: true}
        and .vpn == {enabled: true, port: 51820, endpoint: "home.example.org", devices: 2}
        and .backup == {targets: ["usb"], last_ok: (env.OV_LAST | tonumber), stale: false}
        and .autoupdate.pinned == "nextcloud"
        and .ca == {present: true, fingerprint: env.OV_FP, url: "https://box.local/novrin-ca.crt"}
        and (env.OV_FP | test("^([0-9A-F]{2}:){31}[0-9A-F]{2}$"))' "${OUT}" >/dev/null
result "overview --json, set up: remote, public name, SSH, exit node, VPN, backup, CA fingerprint" $?
NOVRIN_SERVER_ROOT="${O2}" "${BIN}" autoupdate status > "${WORK}/au.txt" 2>/dev/null \
    && jq -r '.autoupdate | to_entries[] | "\(.key)=\(.value)"' "${OUT}" | cmp -s "${WORK}/au.txt" -
result "overview --json: autoupdate holds the same pairs as autoupdate status" $?
! grep -qF -- "${OV_SECRET}" "${OUT}" && ! grep -qF -- "${OV_SECRET}" "${ERR}"
result "overview --json: the web password in caddy.env never appears" $?

if [[ ${EUID} -eq 0 ]]; then
    echo "skip overview with caddy.env and backup.env unreadable: running as root"
else
    chmod 000 "${V}/caddy.env" "${O2}/etc/novrin-server/backup.env"
    ovs "${O2}" && [[ ! -s "${ERR}" ]] && OV_LAST="${OV_LAST}" HOST_T="$(uname -n | cut -d. -f1).local" jq -e '
            .remote == null and .public_name == "home.example.org" and .server_name == env.HOST_T
            and .backup == {targets: null, last_ok: (env.OV_LAST | tonumber), stale: false}
            and .vpn.devices == 2 and .ca.present == true' "${OUT}" >/dev/null
    result "overview --json as a normal user, 0600 files unreadable: null, not off; the VPN's public name" $?
    chmod 0600 "${V}/caddy.env" "${O2}/etc/novrin-server/backup.env"
fi

O3="${WORK}/ov-fail"; cp -a "${O2}" "${O3}"
echo 'bk_is_stale() { exit 1; }' >> "${O3}/usr/share/novrin-server/commands.d/backup.sh"
echo "ov_ssh() { echo '{}' '{}'; }" >> "${O3}/usr/share/novrin-server/commands.d/ssh.sh"
ovs "${O3}" && jq -e --argjson keys "${OV_KEYS}" '(keys_unsorted == $keys) and .backup == null and .ssh == null
        and .exit_node == {on: true} and .vpn.devices == 2 and .ca.present == true and .remote.on == true
        and (.autoupdate | type == "object")' "${OUT}" >/dev/null
result "overview --json: a part that fails, or prints two values, is null; the rest still appear" $?

# The text of ssh status, backup stale-check and autoupdate status, as the R44-3 novrin-server printed it.
H="${WORK}/home"; mkdir -p "${H}/.ssh"; printf '# mine\nssh-ed25519 AAAA one\n\nssh-ed25519 BBBB two\n' > "${H}/.ssh/authorized_keys"
want_ssh() { if [[ ${EUID} -eq 0 ]]; then echo "ssh=$1"; else printf 'ssh=%s\nkeys=%s\n' "$1" "$2"; fi; }
NOVRIN_SERVER_ROOT="${O2}" HOME="${H}" ns ssh status && want_ssh on 2 | cmp -s - "${OUT}" \
    && : > "${UNITS}" && NOVRIN_SERVER_ROOT="${O1}" HOME="${WORK}" ns ssh status && want_ssh off 0 | cmp -s - "${OUT}"
result "ssh status: the text is unchanged (on with two keys, off with none)" $?
st() { NOVRIN_SERVER_ROOT="$1" TZ=UTC ns backup stale-check; }
st "${O2}" && [[ ! -s "${OUT}" ]] \
    && echo 1000000000 > "${V}/backup-last-ok" && st "${O2}" \
    && [[ "$(cat "${OUT}")" == "The last good backup is older than 2 days (2001-09-09 01:46)." ]] \
    && rm "${V}/backup-last-ok" && st "${O2}" && [[ "$(cat "${OUT}")" == "The last good backup is older than 2 days (never)." ]] \
    && st "${O1}" && [[ ! -s "${OUT}" ]]
result "backup stale-check: the text is unchanged (fresh, old, never, not set up)" $?
A="${WORK}/autoupdate"; cp -a "${F}" "${A}"; cp -r "${SRV}/commands.d" "${A}/usr/share/novrin-server/"
NOVRIN_SERVER_ROOT="${A}" ns autoupdate status && printf '%s\n' next_run= auto_update=home pinned=db | cmp -s - "${OUT}"
result "autoupdate status: the text is unchanged (fixture catalog)" $?

echo "${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
