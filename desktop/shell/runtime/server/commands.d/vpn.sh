# shellcheck shell=bash
# commands.d/vpn.sh: Novrin Server's own WireGuard VPN (wg0, 10.66.0.0/24 and a private IPv6 /64).
# Sourced by novrin-server, which provides the helpers. "status" runs as any user; the rest needs root.
#:   novrin-server vpn status               enabled, port, endpoint and number of devices (any user)
#:   novrin-server vpn enable | disable     the VPN server on or off (keys and devices are kept)
#:   novrin-server vpn add-device <name> [--json]  a new device: its config file, and a QR code (--json: as SVG)
#:   novrin-server vpn remove-device <name> revoke a device
#:   novrin-server vpn list [--json]        the devices and their addresses (--json: {"devices":[{name, ipv4, ipv6}]})

VPN_DIR="${STATE}/wireguard"
VPN_CONF="${ROOT}/etc/wireguard/wg0.conf"
VPN_UNIT=wg-quick@wg0.service
VPN_PORT=51820
VPN_SYSCTL="${ROOT}/etc/sysctl.d/60-novrin-vpn.conf"
VPN_RESOLVED="${ROOT}/etc/systemd/resolved.conf.d/60-novrin-vpn.conf"
VPN_DNS53="${ETC_QUADLETS}/novrin-adguard.container.d/60-dns53.conf"  # written by "novrin-server dns53 on"

vpn_fail() { echo "$*" >&2; exit 1; }  # the desktop VPN app reads this one line
vpn_on() { systemctl is-enabled --quiet "${VPN_UNIT}" 2>/dev/null; }
vpn_name_ok() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}$ ]]; }
vpn_ula() { kv_get "${VPN_DIR}/server.env" ULA_PREFIX; }

vpn_dirs() {  # the state folder and its private parts; the server's keys and prefix, made once
    local d b
    mkdir -p "${VPN_DIR}"; chmod 0755 "${VPN_DIR}"
    for d in keys peers clients; do mkdir -p "${VPN_DIR}/${d}"; chmod 0700 "${VPN_DIR}/${d}"; done
    [[ -f "${VPN_DIR}/devices.list" ]] || : > "${VPN_DIR}/devices.list"
    chmod 0644 "${VPN_DIR}/devices.list"
    if [[ -z "$(vpn_ula)" ]]; then  # RFC 4193: fd + a random 40-bit global ID, subnet 66
        read -ra b < <(od -An -N5 -tu1 /dev/urandom)
        kv_put "${VPN_DIR}/server.env" ULA_PREFIX \
            "$(printf 'fd%02x:%x:%x:66::' "${b[0]}" $((b[1] * 256 + b[2])) $((b[3] * 256 + b[4])))"
    fi
    if [[ ! -s "${VPN_DIR}/keys/server.key" ]]; then
        (umask 077; wg genkey > "${VPN_DIR}/keys/server.key")
        wg pubkey < "${VPN_DIR}/keys/server.key" > "${VPN_DIR}/keys/server.pub"
    fi
}

vpn_endpoint() {  # the public name, cached world-readable for "status" (caddy.env is 0600)
    local p; p="$(env_get caddy NOVRIN_PUBLIC_NAME 2>/dev/null || true)"
    if [[ -n "${p}" ]]; then printf '%s\n' "${p}" > "${VPN_DIR}/endpoint"; chmod 0644 "${VPN_DIR}/endpoint"
    else rm -f "${VPN_DIR}/endpoint"; fi
    echo "${p}"
}

vpn_render() {  # /etc/wireguard/wg0.conf from the server key and peers/*.env
    local ula f tmp name
    ula="$(vpn_ula)"
    mkdir -p "$(dirname "${VPN_CONF}")"; chmod 0700 "$(dirname "${VPN_CONF}")"
    tmp="$(umask 077; mktemp "${VPN_CONF}.XXXXXX")"
    {
        echo "# Written by novrin-server vpn; changes are overwritten. Devices: novrin-server vpn add-device."
        echo "[Interface]"
        echo "Address = 10.66.0.1/24, ${ula}1/64"
        echo "ListenPort = ${VPN_PORT}"
        echo "PrivateKey = $(cat "${VPN_DIR}/keys/server.key")"
        while IFS= read -r name; do
            f="${VPN_DIR}/peers/${name}.env"
            [[ -n "${name}" && -f "${f}" ]] || continue
            echo
            echo "[Peer]"
            echo "# ${name}"
            echo "PublicKey = $(kv_get "${f}" PUBLIC_KEY)"
            echo "PresharedKey = $(kv_get "${f}" PRESHARED_KEY)"
            echo "AllowedIPs = 10.66.0.$(kv_get "${f}" N)/32, ${ula}$(kv_get "${f}" N)/128"
        done < "${VPN_DIR}/devices.list"
    } > "${tmp}"
    chmod 0600 "${tmp}"; mv -f "${tmp}" "${VPN_CONF}"
}

vpn_sync() {  # apply wg0.conf to the running interface without dropping the other devices
    systemctl is-active --quiet "${VPN_UNIT}" 2>/dev/null || return 0
    wg syncconf wg0 <(wg-quick strip wg0)
}

vpn_resolved() {  # systemd-resolved answers DNS on the VPN addresses, unless AdGuard (dns53) does
    local ula
    if grep -qs '10\.66\.0\.1' "${VPN_DNS53}"; then
        [[ -f "${VPN_RESOLVED}" ]] || return 0
        rm -f "${VPN_RESOLVED}"
    else
        [[ ! -f "${VPN_RESOLVED}" ]] || return 0
        ula="$(vpn_ula)"
        mkdir -p "$(dirname "${VPN_RESOLVED}")"
        {
            printf '%s\n' "# Written by novrin-server vpn: VPN devices use this machine's DNS." "[Resolve]" \
                "DNSStubListenerExtra=10.66.0.1"
            if [[ -n "${ula}" ]]; then echo "DNSStubListenerExtra=${ula}1"; fi
        } > "${VPN_RESOLVED}"
    fi
    systemctl restart systemd-resolved.service || echo "novrin-server: systemd-resolved did not restart" >&2
}

vpn_status() {
    local n=0 e="" pub t f name
    [[ -f "${VPN_DIR}/devices.list" ]] && n="$(grep -c . "${VPN_DIR}/devices.list" || true)"
    [[ -s "${VPN_DIR}/endpoint" ]] && e="$(head -n 1 "${VPN_DIR}/endpoint"):${VPN_PORT}"
    if vpn_on; then echo "enabled=yes"; else echo "enabled=no"; fi
    echo "port=${VPN_PORT}"
    echo "endpoint=${e}"
    echo "devices=${n}"
    [[ "${EUID}" -eq 0 ]] || return 0
    while read -r pub t; do
        for f in "${VPN_DIR}"/peers/*.env; do
            [[ -f "${f}" && "$(kv_get "${f}" PUBLIC_KEY)" == "${pub}" ]] || continue
            name="$(basename "${f}" .env)"
            if [[ "${t}" == 0 ]]; then t=never; fi
            echo "peer.${name}.handshake=${t}"
        done
    done < <(wg show wg0 latest-handshakes 2>/dev/null || true)
}

vpn_enable() {
    local e
    vpn_dirs
    e="$(vpn_endpoint)"
    vpn_render
    firewall_service add wireguard
    mkdir -p "$(dirname "${VPN_SYSCTL}")"
    printf '%s\n' "# Written by novrin-server vpn enable: VPN devices reach the internet through this machine." \
        "net.ipv4.ip_forward = 1" "net.ipv6.conf.all.forwarding = 1" > "${VPN_SYSCTL}"
    sysctl -q -p "${VPN_SYSCTL}" || echo "novrin-server: forwarding was not switched on" >&2
    vpn_resolved
    systemctl enable --now "${VPN_UNIT}"
    refresh_homepage
    echo "The VPN server is on (UDP ${VPN_PORT}, endpoint ${e:-not set: your LAN address})."
    echo "On your router, forward UDP ${VPN_PORT} to this machine. Add a device: novrin-server vpn add-device <name>"
    lan_network; warn_public_network "the VPN"
}

vpn_disable() {
    systemctl disable --now "${VPN_UNIT}" || true
    firewall_service remove wireguard
    if [[ -f "${VPN_RESOLVED}" ]]; then
        rm -f "${VPN_RESOLVED}"
        systemctl restart systemd-resolved.service || echo "novrin-server: systemd-resolved did not restart" >&2
    fi
    rm -f "${VPN_SYSCTL}"  # the live ip_forward stays: container networking needs it too
    refresh_homepage
    echo "The VPN server is off. Its keys and devices stay in /var/lib/novrin-server/wireguard."
}

vpn_user() {  # the desktop user who asked (pkexec or sudo): their passwd line
    local uid="${PKEXEC_UID:-${SUDO_UID:-}}"
    [[ -n "${uid}" && "${uid}" != 0 ]] || return 0
    getent passwd "${uid}" || true
}

vpn_user_copy() {  # vpn_user_copy USER DIR FILE SRC: SRC to FILE in DIR as USER (0600, folders 0700), quietly
    (
        umask 077
        runuser -u "$1" -- mkdir -p "$2" \
            && runuser -u "$1" -- chmod 0700 "$(dirname "$2")" "$2" \
            && runuser -u "$1" -- tee "$3" < "$4" > /dev/null \
            && runuser -u "$1" -- chmod 0600 "$3"
    ) 2> /dev/null
}

vpn_add() {  # vpn_add NAME [--json]
    local name="$1" json="${2:-}" n f used e ula priv pub psk client pw user home dir out svg
    vpn_name_ok "${name}" || vpn_fail "invalid name"
    need_root
    vpn_on || vpn_fail "vpn is not enabled"
    vpn_dirs
    grep -qxF -- "${name}" "${VPN_DIR}/devices.list" && vpn_fail "device ${name} exists"
    used=" "
    for f in "${VPN_DIR}"/peers/*.env; do
        if [[ -f "${f}" ]]; then used+="$(kv_get "${f}" N) "; fi
    done
    for ((n = 2; n <= 254; n++)); do [[ "${used}" == *" ${n} "* ]] || break; done
    [[ ${n} -le 254 ]] || vpn_fail "no free address"
    e="$(vpn_endpoint)"
    if [[ -z "${e}" ]]; then
        e="$(lan_ipv4 | head -n 1)"
        [[ -n "${e}" ]] || vpn_fail "no public name and no LAN address"
        echo "novrin-server: no public name is set; ${name} uses ${e}, which works on your home network only" >&2
    fi
    ula="$(vpn_ula)"
    priv="$(wg genkey)"; pub="$(wg pubkey <<< "${priv}")"; psk="$(wg genpsk)"
    kv_put "${VPN_DIR}/peers/${name}.env" N "${n}"
    kv_put "${VPN_DIR}/peers/${name}.env" PUBLIC_KEY "${pub}"
    kv_put "${VPN_DIR}/peers/${name}.env" PRESHARED_KEY "${psk}"
    client="${VPN_DIR}/clients/${name}.conf"
    (umask 077; printf '%s\n' "[Interface]" "PrivateKey = ${priv}" "Address = 10.66.0.${n}/32, ${ula}${n}/128" \
        "DNS = 10.66.0.1, ${ula}1" "" "[Peer]" "PublicKey = $(cat "${VPN_DIR}/keys/server.pub")" \
        "PresharedKey = ${psk}" "Endpoint = ${e}:${VPN_PORT}" "AllowedIPs = 0.0.0.0/0, ::/0" \
        "PersistentKeepalive = 25" > "${client}")
    out="${client}"
    pw="$(vpn_user)"
    if [[ -n "${pw}" ]]; then  # a copy the user owns, written as that user, before the peer goes live
        user="${pw%%:*}"; home="$(cut -d: -f6 <<< "${pw}")"
        dir="${home}/.local/share/novrin-server/wireguard"
        out="${dir}/${name}.conf"
        if ! vpn_user_copy "${user}" "${dir}" "${out}" "${client}"; then
            rm -f "${VPN_DIR}/peers/${name}.env" "${client}"  # nothing of the device is left behind
            vpn_fail "could not write the device file"
        fi
    fi
    echo "${name}" >> "${VPN_DIR}/devices.list"
    vpn_render
    vpn_sync
    if [[ "${json}" == --json ]]; then  # the SVG and conf_text hold the device's key: only ever on stdout, through a pipe or a file
        svg="$(qrencode -t SVG -o - < "${client}")" || vpn_fail "could not make the QR code; the device file is ${out}"
        printf '%s' "${svg}" | jq -Rsc --arg name "${name}" --arg conf "${out}" --rawfile conf_text "${client}" '{name: $name, conf: $conf, conf_text: $conf_text, qr_svg: .}'
        return
    fi
    echo "conf=${out}"
    if [ -t 2 ]; then qrencode -t ansiutf8 < "${client}" >&2; fi
}

vpn_remove() {
    local name="$1" tmp
    vpn_name_ok "${name}" || vpn_fail "invalid name"
    need_root
    grep -qxsF -- "${name}" "${VPN_DIR}/devices.list" || vpn_fail "device ${name} does not exist"
    tmp="$(mktemp "${VPN_DIR}/devices.list.XXXXXX")"
    grep -vxF -- "${name}" "${VPN_DIR}/devices.list" > "${tmp}" || true
    chmod 0644 "${tmp}"; mv -f "${tmp}" "${VPN_DIR}/devices.list"
    rm -f "${VPN_DIR}/peers/${name}.env" "${VPN_DIR}/clients/${name}.conf"
    if [[ -s "${VPN_DIR}/keys/server.key" ]]; then vpn_render; vpn_sync; fi
    echo "${name} is removed: it can no longer connect."
}

vpn_rows() {  # each device's name, IPv4 and IPv6 address, tab-separated; never a key
    local name f ula n
    ula="$(vpn_ula)"
    [[ -f "${VPN_DIR}/devices.list" ]] || return 0
    while IFS= read -r name; do
        f="${VPN_DIR}/peers/${name}.env"
        [[ -f "${f}" ]] || continue
        n="$(kv_get "${f}" N)"
        printf '%s\t10.66.0.%s\t%s%s\n' "${name}" "${n}" "${ula}" "${n}"
    done < "${VPN_DIR}/devices.list"
}

vpn_list() {  # vpn_list [--json]
    local name v4 v6
    if [[ "${1:-}" == --json ]]; then
        vpn_rows | jq -Rnc '{devices: [inputs | split("\t") | {name: .[0], ipv4: .[1], ipv6: .[2]}]}'
        return
    fi
    while IFS=$'\t' read -r name v4 v6; do
        printf '%-32s %-12s %s\n' "${name}" "${v4}" "${v6}"
    done < <(vpn_rows)
}

cmd_main() {
    case "${1:-}" in
        status) [[ $# -eq 1 ]] || usage; vpn_status ;;
        enable) [[ $# -eq 1 ]] || usage; need_root; vpn_enable ;;
        disable) [[ $# -eq 1 ]] || usage; need_root; vpn_disable ;;
        add-device) [[ $# -eq 2 || ($# -eq 3 && "$3" == --json) ]] || usage; vpn_add "$2" "${3:-}" ;;
        remove-device) [[ $# -eq 2 ]] || usage; vpn_remove "$2" ;;
        list) [[ $# -eq 1 || ($# -eq 2 && "$2" == --json) ]] || usage; need_root; vpn_list "${2:-}" ;;
        *) usage ;;
    esac
}
