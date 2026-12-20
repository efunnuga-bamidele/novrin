#!/usr/bin/env bash
# Tests for Novrin Server's home network check (R52-1): the warning when Shield's firewall treats this
# network as public (enable vpn, enable <app>, reach-check, overview), and "novrin-server home-network".
# Runs in a temporary root with stubs for nmcli, firewall-cmd and the rest; no real connection is touched.
# Usage: bash tools/tests/test-novrin-server-home-network.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRV="$(cd "${HERE}/../../desktop/shell/runtime/server" && pwd)"
BIN="${SRV}/bin/novrin-server"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass=0; fail=0
result() { if [[ "$2" -eq 0 ]]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }

STUBS="${WORK}/bin"; CALLS="${WORK}/calls.log"; OUT="${WORK}/out"; ERR="${WORK}/err"; ZONES="${WORK}/zones"
mkdir -p "${STUBS}" "${ZONES}"
cat > "${STUBS}/stub" <<'STUB'
#!/usr/bin/env bash
# Records every call. LINKS: nmcli's active connections (uuid:type:device). ${ZONES}/<device> holds each
# device's zone; "nmcli connection modify" moves wlan0 there, unless STUCK is set. KEYMGMT: the Wi-Fi's security.
me="$(basename "$0")"
echo "${me} $*" >> "${CALLS}"
case "${me} $*" in
    "nmcli -t -f UUID,TYPE,DEVICE connection show --active") [[ -z "${LINKS:-}" ]] || printf '%s\n' ${LINKS} ;;
    "nmcli -e no -g connection.id connection show "*) echo "My Home: 5G" ;;
    "nmcli -e no -g 802-11-wireless-security.key-mgmt connection show "*) echo "${KEYMGMT-wpa-psk}" ;;
    "nmcli connection modify "*) [[ -n "${STUCK:-}" ]] || echo "${*: -1}" > "${ZONES}/wlan0" ;;
    "firewall-cmd --get-zone-of-interface="*) cat "${ZONES}/${1#*=}" 2>/dev/null || { echo "no zone" >&2; exit 2; } ;;
    "ip -4 route show default") echo "default via 192.168.1.1 dev ${ROUTE:-wlan0} proto dhcp metric 600" ;;
    "wg genkey"|"wg pubkey"|"wg genpsk") echo "fake-key" ;;
    "systemctl is-enabled"*) exit 1 ;;
    "systemctl is-active"*) echo inactive; exit 3 ;;
    "curl "*) cat > /dev/null ;;
esac
exit 0
STUB
chmod +x "${STUBS}/stub"
for s in nmcli firewall-cmd ip systemctl wg wg-quick sysctl podman curl upnpc tailscale getent sleep; do ln -s stub "${STUBS}/${s}"; done
export PATH="${STUBS}:${PATH}" CALLS ZONES

T="${WORK}/root"; export NOVRIN_SERVER_ROOT="${T}"
mkdir -p "${T}/usr/share/novrin-server" "${T}/usr/share/containers/systemd"
cp "${SRV}/apps.tsv" "${T}/usr/share/novrin-server/"
cp -r "${SRV}/commands.d" "${SRV}/config" "${SRV}/prepare.d" "${T}/usr/share/novrin-server/"
cp -r "${SRV}/quadlets"/. "${T}/usr/share/containers/systemd/"
ns() { : > "${CALLS}"; "${BIN}" "$@" > "${OUT}" 2> "${ERR}"; }
called() { grep -qE -- "$1" "${CALLS}"; }
warned() { grep -qF 'WARNING: Shield'"'"'s firewall treats "My Home: 5G" as a public network' "${OUT}"; }
zone() { echo "$2" > "${ZONES}/$1"; }
export LINKS="u-wifi:802-11-wireless:wlan0 u-ts:tun:tailscale0 u-wg:wireguard:wg0"
zone tailscale0 trusted; zone wg0 novrin-vpn

zone wlan0 novrin-public
ns enable vpn; rc=$?
[[ ${rc} -eq 0 ]] && grep -q '^The VPN server is on' "${OUT}" && warned && grep -qF 'sudo novrin-server home-network on' "${OUT}"
result "enable vpn on a public network: on, with a warning that names the network and the fix" $?
ns enable uptimekuma; rc=$?
[[ ${rc} -eq 0 ]] && warned && grep -q 'blocks Uptime Kuma for every' "${OUT}"
result "enable <app> on a public network warns" $?
ns enable postgres; rc=$?
[[ ${rc} -eq 0 ]] && ! warned
result "enable postgres (this machine only) does not warn" $?
ns reach-check --notify; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'home_network=public' "${OUT}" && warned
result "reach-check on a public network: home_network=public and the warning" $?
ns overview --json; jq -e '.home_network == {state: "public", connection: "My Home: 5G", open: false}' "${OUT}" > /dev/null
result "overview --json: home_network is public, with the network's name" $?
! called 'connection modify'
result "warning never changes a connection" $?

ns home-network; rc=$?
[[ ${rc} -eq 0 ]] && grep -qx 'state=public' "${OUT}" && grep -qx 'connection=My Home: 5G' "${OUT}" && ! called 'connection modify'
result "home-network status: state and connection, changes nothing" $?
KEYMGMT="" ns home-network on; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'without a password' "${ERR}" && ! called 'connection modify'
result "home-network on refuses Wi-Fi without a password" $?
KEYMGMT=owe ns home-network status
grep -q 'should stay public' "${OUT}" && ! grep -q 'home-network on' "${OUT}"
result "on open Wi-Fi the warning does not offer to make it home" $?
STUCK=1 ns home-network on; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'still has wlan0 in another zone' "${ERR}"
result "home-network on fails when the firewall does not follow" $?
ns home-network on; rc=$?
[[ ${rc} -eq 0 ]] && called '^nmcli connection modify u-wifi connection.zone novrin-home$' \
    && [[ "$(grep -c 'connection modify' "${CALLS}")" -eq 1 ]] && ! called 'set-default-zone' && grep -q 'port 1025 or higher' "${OUT}"
result "home-network on changes this connection only, not the default zone, and says what it opens" $?

ns enable vpn; ! warned; a=$?
ns enable uptimekuma; ! warned; b=$?
ns reach-check; grep -qx 'home_network=home' "${OUT}" && ! warned; c=$?
[[ "${a}${b}${c}" == 000 ]]
result "on a home network nothing warns" $?
ns home-network on; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'already a home network' "${OUT}" && ! called 'connection modify'
result "home-network on twice changes nothing" $?
ns home-network off; rc=$?
[[ ${rc} -eq 0 && "$(cat "${ZONES}/wlan0")" == novrin-public ]]
result "home-network off makes it public again" $?

zone eth0 novrin-home
LINKS="u-wifi:802-11-wireless:wlan0 u-eth:802-3-ethernet:eth0" ns enable vpn; ! warned
result "a wired home network beside public Wi-Fi: no warning" $?
zone wlan0 FedoraWorkstation
ns enable vpn; ! warned; a=$?
ns home-network on; rc=$?
[[ "${a}" -eq 0 && ${rc} -ne 0 ]] && ! called 'connection modify'
result "a zone of the owner's own: no warning, and home-network on leaves it alone" $?
LINKS="" ns enable vpn; rc=$?; ! warned && [[ ${rc} -eq 0 ]]; a=$?
LINKS="" ns home-network on; rc=$?
[[ "${a}" -eq 0 && ${rc} -ne 0 ]] && grep -q 'no wired or Wi-Fi network' "${ERR}"
result "no network: enable still works, home-network on says so" $?

echo "${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
