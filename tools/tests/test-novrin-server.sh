#!/usr/bin/env bash
# Tests for Novrin Server (R38): the catalog, the quadlets and the rules they keep, the Caddy and
# firewalld files, the README's app list, and novrin-server itself in a temporary root with stubs
# for everything that would touch the machine (systemctl, podman, firewall-cmd, caddy, tailscale,
# chcon, ip, curl, pkexec). Every check reads apps.tsv, so apps added later are covered as they land.
# Usage: bash tools/tests/test-novrin-server.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRV="$(cd "${HERE}/../../desktop/shell/runtime/server" && pwd)"
BIN="${SRV}/bin/novrin-server"
CATALOG="${SRV}/apps.tsv"
Q="${SRV}/quadlets"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass=0; fail=0
result() { if [[ "$2" -eq 0 ]]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }
bad() { echo "     $*"; }  # one offending item, printed above its FAIL line

# --- catalog ---------------------------------------------------------------------------------------
# Columns: id name category default ram port internal units deps description.
rows() { awk -F'\t' 'NR > 1' "${CATALOG}"; }
field() { awk -F'\t' -v id="$1" -v n="$2" 'NR > 1 && $1 == id { print $n }' "${CATALOG}"; }
IDS=(); while IFS= read -r id; do IDS+=("${id}"); done < <(rows | cut -f1)
# A novrin-* unit shipped in systemd/ (a plain unit, e.g. novrin-backup.timer) is not a quadlet: as is_unit_app.
CONTAINER_APPS=(); for id in "${IDS[@]}"; do [[ "$(field "${id}" 8)" == novrin-* && ! -f "${SRV}/systemd/$(field "${id}" 8 | cut -d, -f1)" ]] && CONTAINER_APPS+=("${id}"); done
units_of() { field "$1" 8 | tr ',' '\n'; }
quadlet_of() { echo "${1%.service}.container"; }
have_quadlets() { local u; for u in $(units_of "$1"); do [[ -f "${Q}/$(quadlet_of "${u}")" ]] || return 1; done; }
READY=(); MISSING=()  # container apps whose quadlets are all in the tree / none of them yet
for id in "${CONTAINER_APPS[@]}"; do if have_quadlets "${id}"; then READY+=("${id}"); else MISSING+=("${id}"); fi; done

r=0
while IFS= read -r line; do bad "apps.tsv line ${line%%:*} has ${line#*:} columns, not 10"; r=1; done \
    < <(awk -F'\t' 'NF != 10 { print NR ":" NF }' "${CATALOG}")
[[ "$(head -n 1 "${CATALOG}")" == $'id\tname\tcategory\tdefault\tram\tport\tinternal\tunits\tdeps\tdescription' ]] \
    || { bad "apps.tsv header is not id name category default ram port internal units deps description"; r=1; }
result "apps.tsv: every row has exactly 10 tab-separated columns" "${r}"

r=0
while IFS= read -r d; do bad "duplicate id ${d}"; r=1; done < <(rows | cut -f1 | sort | uniq -d)
while IFS= read -r d; do bad "duplicate port ${d}"; r=1; done < <(rows | cut -f6 | sed 's/^direct://' | grep -E '^[0-9]+$' | sort | uniq -d)
while IFS= read -r d; do bad "duplicate internal port ${d}"; r=1; done < <(rows | cut -f7 | sed 's/^127\.0\.0\.1://' | grep -E '^[0-9]+$' | sort | uniq -d)
# Caddy listens on the public ports on every address, so no container may take one of them either.
while IFS= read -r d; do bad "port ${d} is both a public port and an internal port"; r=1; done \
    < <(comm -12 <(rows | cut -f6 | sed 's/^direct://' | grep -E '^[0-9]+$' | sort -u) \
                 <(rows | cut -f7 | sed 's/^127\.0\.0\.1://' | grep -E '^[0-9]+$' | sort -u))
result "apps.tsv: ids, ports and internal ports are unique" "${r}"

r=0
for id in "${IDS[@]}"; do
    [[ "$(field "${id}" 4)" =~ ^(on|off)$ ]] || { bad "${id}: default is '$(field "${id}" 4)', not on/off"; r=1; }
    [[ "${id}" =~ ^[a-z0-9]+$ ]] || { bad "${id}: ids are lowercase letters and digits"; r=1; }
done
result "apps.tsv: ids are lowercase words and every default is on or off" "${r}"

# --- quadlets ----------------------------------------------------------------------------------------
r=0
for id in "${CONTAINER_APPS[@]}"; do
    n=0; total=0
    for u in $(units_of "${id}"); do
        total=$((total + 1))
        [[ "${u}" == novrin-*.service ]] || { bad "${id}: unit ${u} is not novrin-*.service"; r=1; }
        [[ -f "${Q}/$(quadlet_of "${u}")" ]] && n=$((n + 1))
    done
    if [[ ${n} -ne 0 && ${n} -ne ${total} ]]; then bad "${id}: only ${n} of its ${total} quadlets are in quadlets/"; r=1; fi
done
for f in "${Q}"/*.container; do
    u="$(basename "${f}" .container).service"
    rows | cut -f8 | tr ',' '\n' | grep -qxF "${u}" || { bad "$(basename "${f}"): no app in apps.tsv runs ${u}"; r=1; }
done
result "quadlets: each container app has all of its quadlets or none yet, and every quadlet belongs to an app" "${r}"
echo "     (not available yet: ${MISSING[*]:-none})"

r=0
for f in "${Q}"/*.container; do
    grep -qE '^Image=' "${f}" || { bad "$(basename "${f}"): no Image="; r=1; }
    while IFS= read -r line; do bad "$(basename "${f}"): ${line} is not <repo>:<tag>@sha256:<64 hex>"; r=1; done \
        < <(grep -E '^[[:space:]]*Image[[:space:]]*=' "${f}" | grep -vE '^Image=[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$')
done
result "every Image= is pinned as <repo>:<tag>@sha256:<digest>" "${r}"

r=0
while IFS= read -r hit; do bad "${hit#"${SRV}/"}"; r=1; done \
    < <(grep -rnE '^[[:space:]]*(MemoryHigh|MemoryMax|MemorySwapMax)[[:space:]]*=' "${SRV}")
result "no MemoryHigh, MemoryMax or MemorySwapMax anywhere (systemd-oomd kills throttled cgroups)" "${r}"

r=0
while IFS= read -r hit; do bad "${hit#"${SRV}/"}"; r=1; done \
    < <(grep -rnE --exclude=README.md '^[[:space:]]*PublishPort[[:space:]]*=' "${SRV}" | grep -vE ':[[:space:]]*PublishPort=127\.0\.0\.1:[0-9]+:[0-9]+(/(tcp|udp))?$')
result "every PublishPort= is 127.0.0.1:<port>:<port> (published ports bypass firewalld)" "${r}"

r=0
for id in "${READY[@]}"; do
    for u in $(units_of "${id}"); do
        f="${Q}/$(quadlet_of "${u}")"; b="$(basename "${f}")"
        if [[ "$(field "${id}" 4)" == off ]]; then
            grep -q '^\[Install\]' "${f}" && { bad "${b}: ${id} is off by default but has [Install]"; r=1; }
        else
            { grep -q '^\[Install\]' "${f}" && grep -qx 'WantedBy=multi-user.target' "${f}"; } \
                || { bad "${b}: ${id} is on by default but has no [Install] WantedBy=multi-user.target"; r=1; }
        fi
        grep -qxF "ExecStartPre=/usr/bin/novrin-server prepare ${id}" "${f}" \
            || { bad "${b}: no ExecStartPre=/usr/bin/novrin-server prepare ${id}"; r=1; }
        grep -qxF 'OnFailure=novrin-server-alert@%n.service' "${f}" \
            || { bad "${b}: no OnFailure=novrin-server-alert@%n.service"; r=1; }
    done
done
result "app quadlets: [Install] only when on by default, prepare as ExecStartPre, alert as OnFailure" "${r}"

r=0
while IFS= read -r hit; do bad "${hit#"${SRV}/"}"; r=1; done < <(
    grep -rniE '^[^#;]*(password|passwd|secret|token|api_?key)[a-z0-9_]*[=:][[:space:]]*[^[:space:]$%@{"]' "${Q}" "${SRV}/systemd"
    # shellcheck disable=SC2016 # literal $ in the bcrypt pattern
    grep -rnE '\$2[aby]\$[0-9]{2}\$|tk_[a-z0-9]{29}' "${SRV}")
result "no unit holds a literal password, and no hash or ntfy token is in the tree" "${r}"

# --- Caddy, firewalld, README --------------------------------------------------------------------------
r=0
for id in "${READY[@]}"; do
    port="$(field "${id}" 6)"; internal="$(field "${id}" 7)"
    [[ "${port}" =~ ^[0-9]+$ ]] || continue
    if [[ "${port}" == 443 ]]; then
        grep -qE "^[[:space:]]*reverse_proxy 127\.0\.0\.1:${internal}$" "${SRV}/caddy/Caddyfile" \
            || { bad "Caddyfile: ${id} (port 443) is not proxied to 127.0.0.1:${internal}"; r=1; }
        continue
    fi
    f="${SRV}/caddy/apps/${id}.caddyfile"
    if [[ ! -f "${f}" ]]; then bad "caddy/apps/${id}.caddyfile is missing (${id} has port ${port})"; r=1; continue; fi
    grep -qE "^\{\\\$NOVRIN_SERVER_NAME\}:${port}, \{\\\$NOVRIN_SERVER_TS_NAME:localhost\}:${port} \{$" "${f}" \
        || { bad "caddy/apps/${id}.caddyfile: does not serve port ${port} on the LAN and Tailscale names"; r=1; }
    grep -qE "^[[:space:]]*reverse_proxy 127\.0\.0\.1:${internal}( 127\.0\.0\.1:[0-9]+)*( \{)?$" "${f}" \
        || { bad "caddy/apps/${id}.caddyfile: does not proxy to 127.0.0.1:${internal}"; r=1; }
done
for f in "${SRV}"/caddy/apps/*.caddyfile; do
    printf '%s\n' "${IDS[@]}" | grep -qxF "$(basename "${f}" .caddyfile)" || { bad "${f#"${SRV}/"}: no such app"; r=1; }
done
result "every app with a port has its Caddy snippet on that port, proxied to its internal port" "${r}"

r=0
while IFS= read -r hit; do bad "${hit#"${SRV}/"}"; r=1; done < <(
    grep -rnE '^[[:space:]]*reverse_proxy' "${SRV}/caddy" | awk '{ for (i = 3; i <= NF; i++) if ($i !~ /^127\.0\.0\.1:[0-9]+$/ && $i != "{") { print; next } }')
grep -rqE '^[[:space:]]*reverse_proxy' "${SRV}/caddy" || { bad "no reverse_proxy found"; r=1; }
result "the Caddyfile and the app snippets proxy only to 127.0.0.1" "${r}"

r=0
# Every LAN site (Homepage in the Caddyfile, caddy/apps/*) starts with "import novrin_private"; a site
# is a top-level line ending in "{" that is not the global options block or a (snippet).
for f in "${SRV}/caddy/Caddyfile" "${SRV}"/caddy/apps/*.caddyfile; do
    while IFS= read -r hit; do bad "${f#"${SRV}/"}: ${hit}"; r=1; done < <(awk '
        site { if ($0 ~ /^[[:space:]]*(#|$)/) next; if ($0 != "\timport novrin_private") print "site at line " site " does not start with import novrin_private"; site = 0; next }
        /^[^[:space:]#(].*\{$/ && $0 != "{" { site = NR; n++ }
        END { if (n == 0) print "no site found" }' "${f}")
done
grep -q '^(novrin_private) {$' "${SRV}/caddy/Caddyfile" || { bad "Caddyfile: no (novrin_private) snippet"; r=1; }
while IFS= read -r hit; do bad "${hit#"${SRV}/"}: a public site must not import novrin_private"; r=1; done \
    < <(grep -n 'novrin_private' "${SRV}"/caddy/public/*.caddyfile)
result "every LAN site starts with import novrin_private; no public site imports it" "${r}"

# Apps whose first visitor would become their admin are never left open: Portainer gets its admin from
# a file made by prepare; Syncthing (no login until one is set), Dozzle and Netdata sit behind the web
# password and stay private.
r=0
PQ="${Q}/novrin-portainer.container"
pfile="$(sed -n 's/^Exec=.*--admin-password-file \([^ ]*\).*$/\1/p' "${PQ}")"
[[ -n "${pfile}" ]] || { bad "novrin-portainer.container: Exec= does not pass --admin-password-file"; r=1; }
grep -qxF "Volume=/var/lib/novrin-server/secrets/portainer-admin:${pfile:-?}:ro" "${PQ}" \
    || { bad "novrin-portainer.container: secrets/portainer-admin is not mounted read-only at ${pfile:-?}"; r=1; }
# shellcheck disable=SC2016 # literal ${SECRETS}
grep -qF '${SECRETS}/portainer-admin' "${SRV}/prepare.d/portainer.sh" 2>/dev/null \
    || { bad "prepare.d/portainer.sh does not write secrets/portainer-admin"; r=1; }
for id in syncthing dozzle netdata; do
    f="${SRV}/caddy/apps/${id}.caddyfile"
    # shellcheck disable=SC2016 # literal {$NOVRIN_WEB_HASH}
    awk '/^\timport novrin_private$/ { p = 1 } /^\tbasic_auth \{$/ { b = 1; next } b && /^\t\tadmin \{\$NOVRIN_WEB_HASH\}$/ { a = 1 } b && /^\t\}$/ { b = 0 }
         END { exit !(p && a) }' "${f}" \
        || { bad "caddy/apps/${id}.caddyfile: no import novrin_private, or no basic_auth with admin {\$NOVRIN_WEB_HASH}"; r=1; }
done
result "first visitor is never admin: Portainer's admin comes from a file; Syncthing, Dozzle, Netdata ask for the web password" "${r}"

python3 - "${SRV}/firewalld/novrin-server-lan.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
p = ET.parse(sys.argv[1]).getroot()
ing = [e.get("name") for e in p.findall("ingress-zone")]
eg = [e.get("name") for e in p.findall("egress-zone")]
ok = p.tag == "policy" and ing == ["novrin-home"] and eg == ["HOST"]
if not ok:
    print(f"     root {p.tag}, ingress {ing}, egress {eg}")
sys.exit(0 if ok else 1)
PY
result "firewalld policy parses, from novrin-home (ingress) to HOST (egress) only" $?

r=0
README="${SRV}/README.md"
if [[ ! -f "${README}" ]]; then bad "README.md is missing"; r=1; else
    for id in "${IDS[@]}"; do
        ram="$(field "${id}" 5)"
        n="$(grep -cE "^\| \`${id}\` \|" "${README}")"
        if [[ "${n}" -ne 1 ]]; then bad "README.md: ${n} table rows for ${id}, not 1"; r=1; continue; fi
        grep -E "^\| \`${id}\` \|" "${README}" | grep -qF -- "| ${ram} |" || { bad "README.md: the ${id} row does not say \"${ram}\""; r=1; }
    done
    n="$(grep -cE "^\\| \`[a-z0-9]+\` \\|" "${README}")"
    [[ "${n}" -eq "${#IDS[@]}" ]] || { bad "README.md: ${n} app rows, apps.tsv has ${#IDS[@]}"; r=1; }
fi
result "README.md has one row per app with its RAM from apps.tsv" "${r}"

# expose and dns53 publish on the Tailscale and VPN addresses, which may not exist yet at boot.
SYSCTL="${SRV}/config/sysctl/60-novrin-server.conf"
grep -qx 'net.ipv4.ip_nonlocal_bind = 1' "${SYSCTL}" && grep -qx 'net.ipv6.ip_nonlocal_bind = 1' "${SYSCTL}" \
    && grep -qF "put \"\${SERVER}/config/sysctl/60-novrin-server.conf\" /usr/lib/sysctl.d/60-novrin-server.conf" \
        "${SRV}/../../../image/build_files/server.sh"
result "the Server image may bind not-yet-local addresses (Tailscale, VPN) for expose and dns53" $?

# --- novrin-server in a temporary root -----------------------------------------------------------------
STUBS="${WORK}/bin"; CALLS="${WORK}/calls.log"; OUT="${WORK}/out"; ERR="${WORK}/err"
mkdir -p "${STUBS}"
cat > "${STUBS}/stub" <<'STUB'
#!/usr/bin/env bash
# Records every call; answers the few that novrin-server reads.
me="$(basename "$0")"
echo "${me} $*" >> "${CALLS}"
# What curl reads from stdin (--data-binary @-) goes to calls.log.stdin.
if [[ "${me}" == curl && " $* " == *" @- "* ]]; then cat > "${CALLS}.stdin"; fi
case "${me} $1" in
    "systemctl is-enabled")
        u="${*: -1}"
        if [[ " ${STUB_MASKED:-} " == *" ${u} "* ]]; then echo masked; exit 1; fi
        echo enabled ;;
    "systemctl is-active")  # STUB_CADDY_ACTIVE=1: Caddy runs
        if [[ "${*: -1}" == caddy.service && -n "${STUB_CADDY_ACTIVE:-}" ]]; then echo active; exit 0; fi
        echo inactive; exit 3 ;;
    "systemctl reload")  # Caddy refuses its config while the site of STUB_BAD_SITE is in place (a port it may not bind)
        [[ -z "${STUB_BAD_SITE:-}" || ! -f "${NOVRIN_SERVER_ROOT}/etc/novrin-server/caddy/${STUB_BAD_SITE}.caddyfile" ]] || exit 1 ;;
    "systemctl start")  # what systemd would do first: the quadlet's ExecStartPre
        q="${NOVRIN_SERVER_ROOT}/usr/share/containers/systemd/${2%.service}.container"
        pre="$(sed -n 's|^ExecStartPre=/usr/bin/novrin-server ||p' "${q}" 2>/dev/null)"
        # shellcheck disable=SC2086 # "prepare <id>"
        [[ -z "${pre}" ]] || "${NS_BIN}" ${pre} ;;
    "caddy hash-password") cat > /dev/null; echo "fake-bcrypt-hash-for-tests" ;;
    "ip -4")
        echo "1: lo    inet 127.0.0.1/8 scope host lo"
        echo "2: wlp1s0    inet 192.168.50.20/24 brd 192.168.50.255 scope global dynamic wlp1s0"
        echo "3: podman0    inet 10.88.0.1/16 brd 10.88.255.255 scope global podman0"
        echo "4: eth9    inet 0.0.0.0/0 scope global eth9"
        echo "5: wg0    inet 10.66.0.1/24 scope global wg0" ;;
    "tailscale ip") echo 100.101.102.103 ;;
    "ip -6")  # ip -6 -o addr show scope global
        echo "2: wlp1s0    inet6 2001:db8:1:0:abcd::1/64 scope global dynamic noprefixroute \\       valid_lft 86000sec"
        echo "2: wlp1s0    inet6 2001:DB8:1::5/64 scope global temporary dynamic \\       valid_lft 86000sec"
        echo "2: wlp1s0    inet6 fd12:3456::1/64 scope global noprefixroute \\       valid_lft forever"
        echo "3: eth1    inet6 2001:0db8:00a2:0010::7/64 scope global dynamic \\       valid_lft 86000sec"
        echo "4: tailscale0    inet6 fd7a:115c:a1e0::1/128 scope global \\       valid_lft forever"
        echo "5: wg0    inet6 2001:db8:66::1/64 scope global \\       valid_lft forever"
        echo "6: podman0    inet6 2001:db8:88::1/64 scope global \\       valid_lft forever"
        echo "7: veth0@if2    inet6 2001:db8:99::1/64 scope global \\       valid_lft forever"
        echo "8: waydroid0    inet6 2001:db8:77::1/64 scope global \\       valid_lft forever"
        echo "9: enp2s0    inet6 2a02:8070::/64 scope global \\       valid_lft forever" ;;
esac
exit 0
STUB
chmod +x "${STUBS}/stub"
for s in systemctl podman firewall-cmd caddy tailscale chcon ip curl pkexec chown; do ln -s stub "${STUBS}/${s}"; done
export PATH="${STUBS}:${PATH}" CALLS NS_BIN="${BIN}"

mkroot() {  # mkroot DIR: the files build_files/server.sh installs, at the same paths under DIR
    mkdir -p "$1/usr/share/novrin-server/caddy" "$1/usr/share/containers/systemd"
    cp "${CATALOG}" "$1/usr/share/novrin-server/apps.tsv"
    cp -r "${SRV}/prepare.d" "${SRV}/config" "$1/usr/share/novrin-server/"
    local d; for d in commands.d hooks.d; do [[ -d "${SRV}/${d}" ]] && cp -r "${SRV}/${d}" "$1/usr/share/novrin-server/"; done
    mkdir -p "$1/usr/lib/systemd/system"
    [[ -d "${SRV}/systemd" ]] && find "${SRV}/systemd" -maxdepth 1 -type f \( -name "*.service" -o -name "*.timer" \) -exec cp -t "$1/usr/lib/systemd/system/" {} +
    cp -r "${SRV}/caddy/Caddyfile" "${SRV}/caddy/apps" "$1/usr/share/novrin-server/caddy/"
    cp -r "${Q}"/. "$1/usr/share/containers/systemd/"
}
ns() { : > "${CALLS}"; "${BIN}" "$@" > "${OUT}" 2> "${ERR}"; }  # run novrin-server; calls.log holds its calls
called() { grep -qE "$1" "${CALLS}"; }
T="${WORK}/root"; mkroot "${T}"; export NOVRIN_SERVER_ROOT="${T}"
D="${T}/etc/containers/systemd/novrin-postgres.container.d"
ENV="${T}/var/lib/novrin-server/secrets/postgres.env"
PIMG="$(sed -n 's/^Image=//p' "${Q}/novrin-postgres.container")"

ns enable postgres; rc=$?
[[ ${rc} -eq 0 ]] && printf '[Install]\nWantedBy=multi-user.target\n' | cmp -s - <(grep -v '^#' "${D}/50-novrin-enable.conf")
result "enable postgres: the enable drop-in has [Install] WantedBy=multi-user.target" $?
printf '[Container]\nImage=%s\nAutoUpdate=registry\n' "${PIMG%@sha256:*}" | cmp -s - <(grep -v '^#' "${D}/40-novrin-autoupdate.conf")
result "enable postgres: the auto-update drop-in follows ${PIMG%@sha256:*} (no digest)" $?
pw="$(sed -n 's/^POSTGRES_PASSWORD=//p' "${ENV}" 2>/dev/null)"
[[ "${pw}" =~ ^[A-Za-z0-9]{32}$ && "$(stat -c %a "${ENV}")" == 600 && "$(stat -c %a "${T}/var/lib/novrin-server/secrets")" == 700 ]] \
    && called '^systemctl daemon-reload' && called '^systemctl start novrin-postgres.service'
result "enable postgres: started, and its start made a 32-character password in secrets/postgres.env (0600)" $?
ns prepare postgres && [[ "$(sed -n 's/^POSTGRES_PASSWORD=//p' "${ENV}")" == "${pw}" && "$(grep -c . "${ENV}")" -eq 1 ]]
result "a second prepare postgres keeps the same password" $?

# Units that start together (Immich's three) each run prepare: they take turns, or two would make
# different passwords for the same database.
LOCK="${T}/var/lib/novrin-server/.prepare.lock"; ORDER="${WORK}/prepare-order"; : > "${ORDER}"
# shellcheck disable=SC2016 # $1 is expanded by the inner sh
flock "${LOCK}" sh -c 'sleep 2; echo other >> "$1"' sh "${ORDER}" & lockpid=$!
sleep 0.5
ns prepare postgres; rc=$?; echo this >> "${ORDER}"
wait "${lockpid}"
[[ ${rc} -eq 0 && "$(tr '\n' ' ' < "${ORDER}")" == "other this " ]]
result "prepare waits for another prepare to finish (one at a time)" $?

CENV="${T}/var/lib/novrin-server/caddy.env"
ns prepare caddy && grep -qx 'NOVRIN_LAN6_PREFIXES=2001:db8:1:0::/64 2001:db8:a2:10::/64 2a02:8070:0:0::/64' "${CENV}"
result "prepare caddy: the global IPv6 /64s of the LAN interfaces (not Tailscale, wg, podman, veth, waydroid, ULAs)" $?

# R51-2: prepare caddy puts back the site of every app that is on: ntfy (on by default, never enabled),
# Vaultwarden (enabled, its site missing), and refreshes a stale copy; an app that is off gets none.
T6="${WORK}/root6"; mkroot "${T6}"
mkdir -p "${T6}/etc/containers/systemd/novrin-vaultwarden.container.d" "${T6}/etc/novrin-server/caddy"
: > "${T6}/etc/containers/systemd/novrin-vaultwarden.container.d/50-novrin-enable.conf"
echo '# not in the catalog' > "${T6}/usr/share/novrin-server/caddy/apps/stray.caddyfile"
NOVRIN_SERVER_ROOT="${T6}" ns prepare caddy; rc=$?
[[ ${rc} -eq 0 ]] && cmp -s "${SRV}/caddy/apps/ntfy.caddyfile" "${T6}/etc/novrin-server/caddy/ntfy.caddyfile" \
    && cmp -s "${SRV}/caddy/apps/vaultwarden.caddyfile" "${T6}/etc/novrin-server/caddy/vaultwarden.caddyfile" \
    && [[ ! -e "${T6}/etc/novrin-server/caddy/adminer.caddyfile" && ! -e "${T6}/etc/novrin-server/caddy/stray.caddyfile" ]]
result "prepare caddy puts back the sites of apps that are on (ntfy by default, Vaultwarden enabled), none for apps that are off or unknown" $?
echo stale > "${T6}/etc/novrin-server/caddy/ntfy.caddyfile"
NOVRIN_SERVER_ROOT="${T6}" ns prepare caddy
cmp -s "${SRV}/caddy/apps/ntfy.caddyfile" "${T6}/etc/novrin-server/caddy/ntfy.caddyfile"
result "prepare caddy refreshes a stale copy of an app's site" $?

F2B="${T}/etc/fail2ban"
ns enable fail2ban && called '^systemctl enable --now fail2ban.service$' \
    && cmp -s "${SRV}/config/fail2ban/jail.d/novrin.local" "${F2B}/jail.d/novrin.local" \
    && [[ -f "${F2B}/filter.d/novrin-caddy-auth.conf" && -f "${F2B}/filter.d/novrin-vaultwarden.conf" ]]
result "enable fail2ban: the jails and filters are in /etc/fail2ban before it starts" $?
ns disable fail2ban && called '^systemctl disable --now fail2ban.service$' \
    && [[ ! -e "${F2B}/jail.d/novrin.local" && ! -e "${F2B}/filter.d/novrin-caddy-auth.conf" ]]
result "disable fail2ban: stopped, its jail and filters gone" $?
# The novrin-server-lan policy (priority -1) runs before novrin-home's rules: a ban only in the zone
# would let 80 and 443 through, so every ban also goes into that policy.
A="${SRV}/config/fail2ban/action.d/novrin-firewalld.conf"
grep -qx 'banaction = novrin-firewalld' "${SRV}/config/fail2ban/jail.d/novrin.local" \
    && [[ "$(grep -c -- '--policy=novrin-server-lan --add-rich-rule=' "${A}")" -eq 1 \
       && "$(grep -c -- '--policy=novrin-server-lan --remove-rich-rule=' "${A}")" -eq 1 ]] \
    && ns enable fail2ban && [[ -f "${F2B}/action.d/novrin-firewalld.conf" ]] && ns disable fail2ban \
    && [[ ! -e "${F2B}/action.d/novrin-firewalld.conf" ]]
result "fail2ban bans in the zone and in the novrin-server-lan policy; enable and disable carry the action" $?

FSEC="${T}/var/lib/novrin-server/secrets/forgejo.env"; FENV="${T}/var/lib/novrin-server/forgejo.env"
ns prepare forgejo; fs1="$(cat "${FSEC}" 2>/dev/null)"
[[ "$(sed -n 's/^FORGEJO__security__SECRET_KEY=//p' "${FSEC}" 2>/dev/null)" =~ ^[A-Za-z0-9]{64}$ \
    && "$(sed -n 's/^FORGEJO__security__INTERNAL_TOKEN=//p' "${FSEC}")" =~ ^[A-Za-z0-9]{64}$ \
    && "$(stat -c %a "${FSEC}")" == 600 ]] && called '^chown 1000:1000 .*/var/lib/novrin-server/forgejo$' \
    && grep -qx 'FORGEJO__server__ROOT_URL=https://.*:8410/' "${FENV}" && ! grep -qi 'secret\|token' "${FENV}"
result "prepare forgejo: SECRET_KEY and INTERNAL_TOKEN in secrets/forgejo.env (0600), settings apart, data owned by 1000" $?
ns prepare forgejo && [[ "$(cat "${FSEC}")" == "${fs1}" && "$(stat -c %a "${FSEC}")" == 600 && "$(grep -c . "${FSEC}")" -eq 2 ]]
result "a second prepare forgejo keeps the same secrets (0600)" $?

PENV="${T}/var/lib/novrin-server/secrets/portainer.env"; PADM="${T}/var/lib/novrin-server/secrets/portainer-admin"
ns prepare portainer; pa1="$(cat "${PADM}" 2>/dev/null)"
[[ -s "${PADM}" && "${pa1}" == "$(sed -n 's/^ADMIN_PASSWORD=//p' "${PENV}" 2>/dev/null)" && "$(wc -c < "${PADM}")" -eq "${#pa1}" \
    && "$(stat -c %a "${PADM}")" == 600 && "$(stat -c %a "${PENV}")" == 600 ]] && called '^chown root:root .*/secrets/\.portainer-admin\.' \
    && ! compgen -G "${T}/var/lib/novrin-server/secrets/.portainer-admin.*" > /dev/null
result "prepare portainer: secrets/portainer-admin (0600, root, no newline) holds ADMIN_PASSWORD from secrets/portainer.env" $?
ns prepare portainer && [[ "$(cat "${PADM}")" == "${pa1}" && "$(stat -c %a "${PADM}")" == 600 ]]
result "a second prepare portainer keeps the same admin password (0600)" $?

GENV="${T}/var/lib/novrin-server/secrets/garage.env"; GTOML="${T}/var/lib/novrin-server/garage/garage.toml"
ns prepare garage; gs1="$(cat "${GENV}" 2>/dev/null)"
rpc="$(sed -n 's/^RPC_SECRET=//p' "${GENV}" 2>/dev/null)"
[[ "${rpc}" =~ ^[0-9a-f]{64}$ && -n "$(sed -n 's/^ADMIN_TOKEN=//p' "${GENV}")" && -n "$(sed -n 's/^METRICS_TOKEN=//p' "${GENV}")" ]] \
    && grep -qxF "rpc_secret = \"${rpc}\"" "${GTOML}" && ! grep -q '@[A-Z_]*@' "${GTOML}" \
    && [[ "$(stat -c %a "${GENV}")" == 600 && "$(stat -c %a "${GTOML}")" == 600 ]]
result "prepare garage: a 64-hex RPC secret and both tokens in secrets/garage.env, rendered into garage.toml (both 0600)" $?
ns prepare garage && [[ "$(cat "${GENV}")" == "${gs1}" && "$(stat -c %a "${GENV}")" == 600 && "$(stat -c %a "${GTOML}")" == 600 ]]
result "a second prepare garage keeps the same secrets, still 0600" $?

ns rustdesk key; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'no RustDesk key yet' "${ERR}"
result "rustdesk key before the first start says there is no key yet" $?
mkdir -p "${T}/var/lib/novrin-server/rustdesk"; echo 'FAKEPUBLICKEYforTests=' > "${T}/var/lib/novrin-server/rustdesk/id_ed25519.pub"
ns rustdesk key && grep -qE '^Key: +FAKEPUBLICKEYforTests=$' "${OUT}" && grep -qE "^ID server: +$(uname -n | cut -d. -f1)\.local" "${OUT}"
result "rustdesk key prints the server's public key and the ID server name" $?

ns pin postgres && [[ ! -e "${D}/40-novrin-autoupdate.conf" && -f "${T}/etc/novrin-server/pinned/postgres" && -f "${D}/50-novrin-enable.conf" ]]
result "pin postgres: the auto-update drop-in goes, the pinned marker is made, it stays on" $?
ns enable postgres && [[ ! -e "${D}/40-novrin-autoupdate.conf" ]]
result "enable postgres while pinned writes no auto-update drop-in" $?
ns unpin postgres && [[ -f "${D}/40-novrin-autoupdate.conf" && ! -e "${T}/etc/novrin-server/pinned/postgres" ]] \
    && grep -qx "Image=${PIMG%@sha256:*}" "${D}/40-novrin-autoupdate.conf"
result "unpin postgres: the auto-update drop-in is back, the marker gone" $?

ns disable postgres && [[ ! -e "${D}/50-novrin-enable.conf" && ! -e "${D}/40-novrin-autoupdate.conf" ]] \
    && [[ -d "${T}/var/lib/novrin-server/postgres/data" && -f "${ENV}" ]] && called '^systemctl stop novrin-postgres.service'
result "disable postgres: stopped, drop-ins removed, /var/lib/novrin-server/postgres and its secret kept" $?

if [[ ${#MISSING[@]} -gt 0 ]]; then
    id="${MISSING[0]}"; u="$(units_of "${id}" | head -n 1)"
    ns enable "${id}"; rc=$?
    [[ ${rc} -ne 0 ]] && grep -q 'not available yet' "${ERR}" && ! called '^systemctl (start|daemon-reload)' \
        && [[ ! -e "${T}/etc/containers/systemd/$(quadlet_of "${u}").d" ]]
    result "enable ${id} (no quadlet yet) fails with \"not available yet\" and changes nothing" $?
else
    echo "skip every container app has its quadlets: no \"not available yet\" case"
fi

ns enable adminer; ns funnel on adminer < /dev/null; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'not published' "${ERR}" && ! called '^tailscale'
result "funnel on adminer without --yes (no terminal) refuses and never calls tailscale" $?
ns funnel on adminer --yes && called "^tailscale funnel --bg --https=443 http://127.0.0.1:$(field adminer 7)$"
result "funnel on adminer --yes publishes 127.0.0.1:$(field adminer 7)" $?

T2="${WORK}/root-adguard"; mkroot "${T2}"
printf '[Container]\nImage=docker.io/adguard/adguardhome:latest\n' > "${T2}/usr/share/containers/systemd/novrin-adguard.container"
C="${T2}/etc/containers/systemd/novrin-adguard.container.d/60-dns53.conf"
STUB_MASKED=wg-quick@wg0.service NOVRIN_SERVER_ROOT="${T2}" ns dns53 on; rc=$?
[[ ${rc} -eq 0 ]] && ! grep -q '0\.0\.0\.0' "${C}" && ! grep -qE 'PublishPort=(127\.|10\.|192\.168\.)' "${C}" \
    && grep -qx 'PublishPort=100.101.102.103:53:53/udp' "${C}" && grep -qx 'PublishPort=100.101.102.103:53:53/tcp' "${C}" \
    && ! called '^firewall-cmd'
result "dns53 on (VPN off): port 53 on the Tailscale address only, never a LAN address or 0.0.0.0" $?
NOVRIN_SERVER_ROOT="${T2}" ns dns53 on; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'PublishPort=10.66.0.1:53:53/udp' "${C}" && grep -qx 'PublishPort=100.101.102.103:53:53/udp' "${C}" \
    && ! grep -qE 'PublishPort=(192\.168\.|0\.0\.0\.0)' "${C}"
result "dns53 on (VPN on): Tailscale and 10.66.0.1, still no LAN address" $?
STUB_MASKED=wg-quick@wg0.service NOVRIN_SERVER_ROOT="${T2}" ns dns53 on --lan; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'PublishPort=192.168.50.20:53:53/udp' "${C}" && grep -qx 'PublishPort=100.101.102.103:53:53/tcp' "${C}" \
    && ! grep -qE 'PublishPort=(0\.0\.0\.0|10\.)' "${C}" && grep -q "home network's address" "${ERR}"
result "dns53 on --lan: adds the LAN address with a warning, never 0.0.0.0 or another interface" $?

mkdir -p "${T}/var/lib/novrin-server/secrets"; printf 'NTFY_TOKEN=tk_testtesttesttesttesttesttestt\n' > "${T}/var/lib/novrin-server/secrets/ntfy.env"
STUB_MASKED=novrin-ntfy.service ns notify x y; rc=$?
[[ ${rc} -eq 0 ]] && ! grep -v '^systemctl is-enabled' "${CALLS}" | grep -q .
result "notify x y with ntfy off exits 0 and calls nothing (not curl)" $?
ns notify x y && called '^curl .*http://127\.0\.0\.1:13020/novrin-alerts' && ! grep -q tk_ "${CALLS}"
result "notify x y with ntfy on posts to novrin-alerts, the token never on a command line" $?
rm -f "${CALLS}.stdin"; echo 'not-for-ntfy' > "${T}/etc/hostname"
ns notify x "@${T}/etc/hostname" && cmp -s <(printf '%s' "@${T}/etc/hostname") "${CALLS}.stdin" \
    && ! grep -q not-for-ntfy "${CALLS}" "${CALLS}.stdin"
result "notify x @<file>: curl gets the message as text on stdin, never the file it names" $?

# prepare runs as root in folders that a container or service user owns: a symlink planted there
# (at a file it writes, or at the old temp name) is replaced, never written through or chmodded.
OUTSIDE="${WORK}/outside"; printf 'precious\n' > "${OUTSIDE}"; chmod 0644 "${OUTSIDE}"
outside_intact() { [[ "$(cat "${OUTSIDE}")" == precious && "$(stat -c %a "${OUTSIDE}")" == 644 ]]; }
VD="${T}/var/lib/novrin-server/valkey/data"; mkdir -p "${VD}"
ln -sfn "${OUTSIDE}" "${VD}/valkey.conf"; ln -sfn "${OUTSIDE}" "${VD}/valkey.conf.new"
ns prepare valkey; rc=$?
vpw="$(sed -n 's/^VALKEY_PASSWORD=//p' "${T}/var/lib/novrin-server/secrets/valkey.env")"
[[ ${rc} -eq 0 && -n "${vpw}" && -f "${VD}/valkey.conf" && ! -L "${VD}/valkey.conf" && "$(stat -c %a "${VD}/valkey.conf")" == 600 ]] \
    && grep -qx "requirepass ${vpw}" "${VD}/valkey.conf" && outside_intact
result "prepare valkey: symlinks at valkey.conf and valkey.conf.new are not followed; the conf is a 0600 file" $?
MC="${T}/var/lib/novrin-server/mosquitto/config"; mkdir -p "${MC}"
for f in passwd.plain mosquitto.conf entry.sh; do ln -sfn "${OUTSIDE}" "${MC}/${f}"; done
ns prepare mosquitto; rc=$?
mpw="$(sed -n 's/^MQTT_PASSWORD=//p' "${T}/var/lib/novrin-server/secrets/mosquitto.env")"
[[ ${rc} -eq 0 && -n "${mpw}" && -f "${MC}/passwd.plain" && ! -L "${MC}/passwd.plain" && "$(stat -c %a "${MC}/passwd.plain")" == 600 ]] \
    && [[ "$(cat "${MC}/passwd.plain")" == "novrin:${mpw}" && ! -L "${MC}/mosquitto.conf" ]] \
    && cmp -s "${SRV}/config/mosquitto/mosquitto.conf" "${MC}/mosquitto.conf" && outside_intact
result "prepare mosquitto: symlinks at passwd.plain and the config files are not followed" $?
ND="${T}/var/lib/novrin-server/netdata/config"; OUTDIR="${WORK}/outside-dir"; mkdir -p "${ND}" "${OUTDIR}"
ln -sfn "${OUTDIR}" "${ND}/cloud.d"
ns prepare netdata; rc=$?
[[ ${rc} -ne 0 && -z "$(ls -A "${OUTDIR}")" ]] && grep -q 'is a symlink' "${ERR}"
result "prepare netdata: a symlink in place of the cloud.d folder stops it; nothing is written there" $?

# A hook stops at its first failing command: enable refuses even when the hook's last command succeeds.
T3="${WORK}/root-hook"; mkroot "${T3}"
cat > "${T3}/usr/share/novrin-server/hooks.d/adminer.sh" <<'HOOK'
# shellcheck shell=bash
hook_pre_enable() { false; touch "${STATE}/hook-went-on"; true; }
HOOK
NOVRIN_SERVER_ROOT="${T3}" ns enable adminer; rc=$?
[[ ${rc} -ne 0 && ! -e "${T3}/var/lib/novrin-server/hook-went-on" ]] && grep -q 'was not turned on' "${ERR}" \
    && ! called '^systemctl (start|unmask|daemon-reload)'
result "enable adminer: a hook whose middle command fails (last one succeeds) stops the enable" $?

# R45-15: enable loads the app's Caddy site at once, and a site Caddy cannot load is taken out again, so
# Caddy keeps its other sites now and still starts at the next boot.
T4="${WORK}/root-site"; mkroot "${T4}"; SITE="${T4}/etc/novrin-server/caddy/adminer.caddyfile"
STUB_CADDY_ACTIVE=1 NOVRIN_SERVER_ROOT="${T4}" ns enable adminer; rc=$?
[[ ${rc} -eq 0 && -f "${SITE}" ]] && called '^systemctl reload caddy.service$'
result "enable adminer with Caddy running: its site is in place and Caddy reloads it" $?
NOVRIN_SERVER_ROOT="${T4}" ns disable adminer > /dev/null 2>&1
STUB_CADDY_ACTIVE=1 STUB_BAD_SITE=adminer NOVRIN_SERVER_ROOT="${T4}" ns enable adminer; rc=$?
[[ ${rc} -ne 0 && ! -e "${SITE}" ]] && grep -q 'Caddy could not load the site of' "${ERR}" \
    && called '^systemctl reload caddy.service$' && called '^systemctl try-reload-or-restart caddy.service$'
result "enable adminer when Caddy cannot load its site: the site is taken out again, Caddy reloads without it, enable fails" $?
NOVRIN_SERVER_ROOT="${T4}" ns enable adminer; rc=$?
[[ ${rc} -eq 0 && -f "${SITE}" ]] && ! called '^systemctl reload caddy'
result "enable adminer with Caddy stopped: the site is in place for Caddy's next start, no reload" $?

mkdir -p "${T}/etc/novrin-server/pinned"; touch "${T}/etc/novrin-server/pinned/mariadb"
ns list; rc=$?
r=0; for id in "${IDS[@]}"; do grep -qE "^${id} " "${OUT}" || r=1; done
[[ ${rc} -eq 0 && ${r} -eq 0 && ! -s "${ERR}" ]] && ! called '^pkexec'
result "list works as a non-root user and shows every app" $?
grep -qE '^postgres .* off +shipped ' "${OUT}" && grep -qE '^adminer .* on +auto ' "${OUT}" \
    && grep -qE '^mariadb .* off +pinned ' "${OUT}" \
    && { [[ ${#MISSING[@]} -eq 0 ]] || grep -qE "^${MISSING[0]} .* soon " "${OUT}"; }
result "list: on/off, \"soon\" without quadlets; pinned only with the marker, auto only with the drop-in" $?

if [[ ${EUID} -ne 0 ]]; then
    ( unset NOVRIN_SERVER_ROOT; ns funnel off ); rc=$?
    [[ ${rc} -eq 0 ]] && called '^pkexec /usr/bin/novrin-server funnel off$' && ! called '^tailscale'
    result "without NOVRIN_SERVER_ROOT a non-root user is re-run through pkexec" $?
else
    echo "skip running as root: the pkexec re-run is not tested"
fi

# --- quadlet dry run (Notify=healthy needs podman 5 or newer) -------------------------------------------
QL=/usr/libexec/podman/quadlet
major="$(PATH="${PATH#"${STUBS}:"}" podman --version 2>/dev/null | sed -n 's/^podman version \([0-9]*\).*/\1/p')"
if [[ -x "${QL}" && "${major:-0}" -ge 5 ]]; then
    mkdir -p "${WORK}/quadlets"; cp -r "${Q}"/. "${WORK}/quadlets/"
    QUADLET_UNIT_DIRS="${WORK}/quadlets" "${QL}" -dryrun > "${WORK}/dryrun.out" 2> "${WORK}/dryrun.err"; rc=$?
    [[ ${rc} -eq 0 ]] || sed 's/^/     /' "${WORK}/dryrun.err"
    result "quadlet -dryrun (podman ${major}) converts every quadlet without errors" "${rc}"
else
    echo "skip quadlet dry run: needs ${QL} and podman 5 or newer (found: ${major:-no podman})"
fi

# R44-32: Homepage's services.yaml has a Novrin Server Control tile right after Cockpit's.
T5="${WORK}/root-homepage"; mkroot "${T5}"
mkdir -p "${T5}/var/lib/novrin-server"; echo 'NOVRIN_SERVER_NAME=atlas.local' > "${T5}/var/lib/novrin-server/caddy.env"
NOVRIN_SERVER_ROOT="${T5}" ns disable adminer
SVC="${T5}/var/lib/novrin-server/homepage/config/services.yaml"
grep -A3 -xF '    - "Cockpit (web admin)":' "${SVC}" 2>/dev/null | grep -qxF '        href: "https://atlas.local:9090/"' \
    && grep -A6 -xF '    - "Cockpit (web admin)":' "${SVC}" | sed -n '4,6p' | cmp -s - <(printf '%s\n' '    - "Novrin Server Control":' \
        '        href: "https://atlas.local:9090/novrin-server"' '        description: "Every app and setting, with switches"') \
    && [[ "$(grep -cxF '    - "Novrin Server Control":' "${SVC}")" -eq 1 ]]
result "Homepage: a Novrin Server Control tile (https://<server name>:9090/novrin-server) right after Cockpit's" $?

# R41: Caddy's and fail2ban's /var/lib folders are made at boot (an installed Novrin keeps its own
# /var), and server.sh fails the build if a Server package's /var folder has no tmpfiles rule.
TMPF="${SRV}/tmpfiles/novrin-server.conf"
grep -qxF 'd /var/lib/caddy 0750 caddy caddy -' "${TMPF}" && grep -qxF 'd /var/lib/fail2ban 0755 root root -' "${TMPF}"
result "Caddy's and fail2ban's /var/lib folders are made at boot" $?
grep -qF 'which no tmpfiles rule makes at boot' "${SRV}/../../../image/build_files/server.sh"
result "server.sh checks every Server package's /var folder has a tmpfiles rule" $?

echo "novrin-server: ${pass} passed, ${fail} failed"
exit $(( fail > 0 ))
