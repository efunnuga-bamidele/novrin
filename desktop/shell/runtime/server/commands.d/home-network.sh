# shellcheck shell=bash
# novrin-server home-network (R52-1): whether Shield's firewall lets this network's devices reach the
# server. Shield's public zone drops everything, and only novrin-home takes the server's LAN policy.
# This changes one connection's own zone; Shield's mode for every other network stays as it is.
#:   novrin-server home-network [status]     does the firewall treat this network as home or as public
#:   novrin-server home-network on | off     treat the network this machine is on now as your home
#:                                           network (its devices reach your apps and the VPN) | as public
hn_set() {  # hn_set ZONE: LAN_NAME's own zone, now and from now on; fails unless the firewall follows
    local i
    nmcli connection modify "${LAN_UUID}" connection.zone "$1" || die "could not change the connection \"${LAN_NAME}\""
    for i in 1 2 3 4 5 6; do
        [[ "$(firewall-cmd --get-zone-of-interface="${LAN_DEV}" 2>/dev/null)" != "$1" ]] || return 0
        [[ "${i}" == 6 ]] || sleep 1
    done
    die "\"${LAN_NAME}\" was set to ${1}, but the firewall still has ${LAN_DEV} in another zone: disconnect and connect again, then check novrin-server home-network status"
}
cmd_main() {
    [[ $# -le 1 ]] || usage
    case "${1:-status}" in status) ;; on|off) need_root ;; *) usage ;; esac
    lan_network
    if [[ "${1:-status}" == status ]]; then
        printf '%s\n' "state=${LAN_STATE}" "connection=${LAN_NAME}" "device=${LAN_DEV}" "zone=${LAN_ZONE}"
        warn_public_network "your apps and the VPN"
        return 0
    fi
    [[ -n "${LAN_UUID}" ]] || die "no wired or Wi-Fi network is connected"
    case "$1:${LAN_STATE}" in
        on:home) echo "\"${LAN_NAME}\" is already a home network."; return 0 ;;
        off:public) echo "\"${LAN_NAME}\" is already treated as public."; return 0 ;;
        *:unknown) die "\"${LAN_NAME}\" is in the firewall zone \"${LAN_ZONE:-none}\", which is not one of Shield's two. Nothing was changed." ;;
    esac
    if [[ "$1" == on ]]; then
        [[ "${LAN_OPEN}" == no ]] || die "\"${LAN_NAME}\" is Wi-Fi without a password (or with one that is easy to break), so anyone nearby could reach this machine. It stays public. Nothing was changed."
        hn_set "${HOME_ZONE}"
        echo "\"${LAN_NAME}\" is now your home network: its devices can reach your apps, the VPN, SSH when it is on,"
        echo "and any program that listens on port 1025 or higher. Other networks are not changed."
        echo "To undo: sudo novrin-server home-network off"
    else
        hn_set "${PUBLIC_ZONE}"
        echo "\"${LAN_NAME}\" is treated as public again: its devices cannot reach this machine. Tailscale still works."
    fi
}
