# shellcheck shell=bash
# novrin-server reach-check: can the internet reach this machine? Reads the router over UPnP
# (upnpc), the public IPv4 that Tailscale's STUN servers see (tailscale netcheck) and the public
# name's DNS. It cannot test the router's port forwards from outside.
#:   novrin-server reach-check [--notify]    can the internet reach this machine (CGNAT, DNS, router
#:                                           forwards)? --notify: alert through ntfy when not
# shellcheck source=/dev/null # commands.d/public-name.sh: public_name_set, public_name_readable
source "${SHARE}/commands.d/public-name.sh"
REACH_IPV4_RE='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
reach_private() {  # reach_private IP: RFC 1918 or the CGNAT range 100.64.0.0/10
    local a b
    IFS=. read -r a b _ _ <<< "$1"
    a=$((10#${a})) b=$((10#${b}))
    (( a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127) ))
}
cmd_main() {
    local notify=0 name wan pub cgnat dns target forwards port fw problems=() line
    case "$*" in
        "") ;;
        --notify) notify=1 ;;
        *) usage ;;
    esac
    public_name_readable
    name="$(env_get caddy NOVRIN_PUBLIC_NAME)"
    wan="$(upnpc -s 2>/dev/null | sed -n 's/^ExternalIPAddress = //p' | head -n 1 || true)"
    [[ "${wan}" =~ ${REACH_IPV4_RE} ]] || wan=unknown
    pub="$(tailscale netcheck --format=json 2>/dev/null | grep -oE '"GlobalV4": *"[0-9.]+' | grep -oE '[0-9.]+$' | head -n 1 || true)"
    [[ "${pub}" =~ ${REACH_IPV4_RE} ]] || pub=unknown

    if [[ "${wan}" != unknown ]] && reach_private "${wan}"; then cgnat=yes
    elif [[ "${wan}" != unknown && "${pub}" != unknown && "${wan}" != "${pub}" ]]; then cgnat=yes
    elif [[ "${wan}" == unknown && "${pub}" == unknown ]]; then cgnat=unknown
    else cgnat=no
    fi

    target="${pub}"
    [[ "${target}" != unknown ]] || target="${wan}"
    if [[ -z "${name}" ]]; then dns="unset"
    elif [[ "${target}" == unknown ]]; then dns=unknown
    elif getent ahostsv4 "${name}" 2>/dev/null | awk '{ print $1 }' | grep -qxF "${target}"; then dns=ok
    else dns=mismatch
    fi

    lan_network
    forwards="$(upnpc -l 2>/dev/null || true)"
    echo "public_name=${name:-unset}"
    echo "router_wan=${wan}"
    echo "public_ip=${pub}"
    echo "cgnat=${cgnat}"
    echo "dns=${dns}"
    echo "home_network=${LAN_STATE}"
    for port in 443/tcp 3478/udp 51820/udp; do
        if grep -qiE "^ *[0-9]+ +${port#*/} +${port%/*}->" <<< "${forwards}"; then fw=upnp-mapped; else fw=unknown; fi
        echo "forward.${port}=${fw}"
    done

    echo
    case "${cgnat}" in
        yes)
            problems+=("this network is behind CGNAT")
            echo "This network is behind CGNAT (carrier-grade NAT): your provider shares one public address between"
            echo "many customers, so no port forward can reach this machine. Headscale and the VPN cannot be reached"
            echo "from outside. Free ways round it: use Tailscale's free plan (the stock Tailscale app, logged in to"
            echo "Tailscale, needs no open ports), or ask your provider for a public IPv4 address." ;;
        no)
            echo "Not behind CGNAT. On the router, forward 443/tcp, 3478/udp and 51820/udp to this machine's LAN"
            echo "address, and give it a name (novrin-server duckdns <subdomain>, free)." ;;
        *)
            problems+=("the public address could not be found")
            echo "The router's and the public address are both unknown (UPnP off, no answer from Tailscale's STUN)." ;;
    esac
    case "${dns}" in
        mismatch) problems+=("${name} does not point at ${target}")
                  echo "${name} does not resolve to ${target}: update its DNS record (DuckDNS updates every 5 minutes)." ;;
        unset) problems+=("no public name"); echo "No public name: novrin-server public-name <name>, or novrin-server duckdns <subdomain>." ;;
        unknown) problems+=("the public name could not be checked") ;;
    esac
    if [[ "${LAN_STATE}" == public ]]; then  # R52-1: the port forwards end at a firewall that drops them
        problems+=("the firewall treats ${LAN_NAME} as a public network and blocks the VPN")
        warn_public_network "the VPN and your apps"
        echo
    fi
    echo "Port forwards cannot be tested from inside: check from a phone on mobile data (Wi-Fi off)."

    if (( notify && ${#problems[@]} > 0 )); then
        line="$(IFS=';'; echo "${problems[*]}")"
        cmd_notify "Novrin Server is not reachable from outside" "${line//;/; }. Run: novrin-server reach-check"
    fi
    return 0
}
