# shellcheck shell=bash
# novrin-server porkbun: a name in your own domain at Porkbun, kept pointing at this machine's public
# address by novrin-porkbun.timer. The work is done by libexec/novrin-porkbun-dns, which reads the API
# key from the terminal (or stdin) and keeps it only in secrets/porkbun.json (0600). DuckDNS may stay
# on beside it: the two update different names, so either one still leads home when the other is down.
#:   novrin-server porkbun <name> | off | status
#:                                           a name in your own domain at Porkbun (home.example.org),
#:                                           updated every 5 minutes (asks for the API key; root) | stop | show
# shellcheck source=/dev/null # commands.d/public-name.sh: public_name_set
source "${SHARE}/commands.d/public-name.sh"
PORKBUN_DNS="${ROOT}/usr/libexec/novrin-server/novrin-porkbun-dns"
cmd_main() {
    [[ $# -eq 1 ]] || usage
    case "$1" in
        update)  # the service does it, not root: it owns the note of how the last run went
            need_root
            [[ -f "${SECRETS}/porkbun.json" ]] || die "Porkbun is off (novrin-server porkbun <name>)"
            systemctl start novrin-porkbun.service || die "the update failed: journalctl -u novrin-porkbun -n 20"
            echo "Asked for an update. How it went: novrin-server porkbun status" ;;
        off|status)
            need_root
            "${PORKBUN_DNS}" "$1" || exit 1
            [[ "$1" != off ]] || echo "The public name stays; change it with: novrin-server public-name <name>" ;;
        ""|-*) usage ;;
        *)
            need_root
            secrets_dir
            "${PORKBUN_DNS}" set-key "$1" || exit 1
            public_name_set "$1" ;;
    esac
}
