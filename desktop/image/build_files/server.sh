# shellcheck shell=bash
# Novrin Server (R38-1): the everyday desktop plus a self-hosting stack. Sourced by build.sh only
# when NOVRIN_EDITION=server, after the Shield RPM (its novrin-home zone is the policy's ingress) and
# after assert_line is defined; runs under build.sh's set -ouex pipefail and uses its put helpers.
# The runtime files come from desktop/shell/runtime/server (its README lists the apps).
SERVER="${RUNTIME}/server"

# --- Fedora packages, installed so that nothing already in the image changes ---------------------
# Their new dependencies may come in; an upgrade or removal of anything already installed fails.
SERVER_RPMS=(cockpit cockpit-podman cockpit-storaged cockpit-networkmanager cockpit-files docker-cli docker-compose caddy borgmatic
    fail2ban-server fail2ban-firewalld qrencode nss-tools jq policycoreutils)
for p in restic samba podman tailscale netavark wireguard-tools miniupnpc; do
    rpm -q "${p}" >/dev/null || { echo "${p} is not in the image: Novrin Server expects it from the desktop" >&2; exit 1; }
done
rpm -qa --qf '%{NAME}\n' | sort -u > /tmp/rpms-before
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > /tmp/nevra-before
printf '%s\n' "${SERVER_RPMS[@]}" | sort -u > /tmp/rpms-wanted
SERVER_EXCLUDE="$(comm -23 /tmp/rpms-before /tmp/rpms-wanted | paste -sd,)"
dnf -y install --setopt=install_weak_deps=False --setopt=exclude="${SERVER_EXCLUDE}" "${SERVER_RPMS[@]}"
rpm -qa --qf '%{NAME}\n' | sort -u > /tmp/rpms-after
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > /tmp/nevra-after
comm -23 /tmp/nevra-before /tmp/nevra-after > /tmp/nevra-lost
if [[ -s /tmp/nevra-lost ]]; then
    echo "installing the Novrin Server packages changed packages that were already in the image:" >&2
    cat /tmp/nevra-lost >&2
    exit 1
fi
echo "Novrin Server added these packages:" >&2
comm -13 /tmp/rpms-before /tmp/rpms-after >&2
rpm -q "${SERVER_RPMS[@]}" >/dev/null || { echo "a Novrin Server package is missing after the install" >&2; exit 1; }
rm -rf /tmp/rpms-* /tmp/nevra-* /run/dnf

# Docker compatibility: Fedora's docker CLI and docker-compose talk to Podman's root API through
# Docker's socket path (tmpfiles link). Not podman-docker: it requires the exact podman build (6.2.1
# while Aurora's image has 6.2.0), and nothing already installed may change.
put "${SERVER}/docker/novrin-docker.tmpfiles.conf" /usr/lib/tmpfiles.d/novrin-docker.conf
put "${SERVER}/config/sysctl/60-novrin-server.conf" /usr/lib/sysctl.d/60-novrin-server.conf

# R44-50: SELinux lets Caddy (httpd_t) reach tailscaled's socket for the *.ts.net certificates, and
# nothing more (selinux/novrin-tailscale.cil: /run/tailscale gets a type of its own).
semodule -i "${SERVER}/selinux/novrin-tailscale.cil"
put "${SERVER}/selinux/novrin-tailscale.cil" /usr/share/novrin-server/selinux/novrin-tailscale.cil  # to load again by hand (README)
semodule -l | grep -qx novrin-tailscale || { echo "the novrin-tailscale SELinux module is not installed" >&2; exit 1; }
matchpathcon /run/tailscale/tailscaled.sock | grep -q ':novrin_tailscale_run_t:' \
    || { echo "/run/tailscale is not labelled novrin_tailscale_run_t" >&2; exit 1; }
# R45-15: the catalog's Caddy ports 8400-8439 are http_port_t, so Caddy (httpd_t) may bind them
# (selinux/novrin-ports.cil: two portcon lines, no allow rule).
semodule -i "${SERVER}/selinux/novrin-ports.cil"
put "${SERVER}/selinux/novrin-ports.cil" /usr/share/novrin-server/selinux/novrin-ports.cil  # to load again by hand (README)
semodule -l | grep -qx novrin-ports || { echo "the novrin-ports SELinux module is not installed" >&2; exit 1; }

# --- install: runtime files (every file of each folder, so new files are picked up) ------------
server_install_tree() {  # HOW FROM TO [FIND-ARGS...]: each file find selects in FROM, same relative path in TO
    local how="$1" from="$2" to="$3" src n=0
    shift 3
    while IFS= read -r -d '' src; do
        "${how}" "${src}" "${to}/${src#"${from}/"}"
        n=$((n + 1))
    done < <(find "${from}" "$@" -type f -print0)
    [[ ${n} -gt 0 ]] || { echo "nothing to install from ${from}" >&2; exit 1; }
}
put_exec "${SERVER}/bin/novrin-server" /usr/bin/novrin-server
put "${SERVER}/apps.tsv" /usr/share/novrin-server/apps.tsv
server_install_tree put "${SERVER}/quadlets" /usr/share/containers/systemd -maxdepth 1
# Core apps follow their image tag from the first boot (nightly, see docs/updates.md): drop-ins that
# override the quadlet's digest-pinned Image=. "novrin-server pin <id>" masks one from /etc.
server_install_tree put "${SERVER}/quadlets" /usr/share/containers/systemd -mindepth 2 -path '*.container.d/*.conf'
server_install_tree put_exec "${SERVER}/prepare.d" /usr/share/novrin-server/prepare.d -maxdepth 1 -name '*.sh'
# Feature commands (novrin-server vpn, backup, ...) and the per-app guides; either folder may still be empty.
if compgen -G "${SERVER}/commands.d/*.sh" >/dev/null; then
    server_install_tree put "${SERVER}/commands.d" /usr/share/novrin-server/commands.d -maxdepth 1 -name '*.sh'
fi
if compgen -G "${SERVER}/hooks.d/*.sh" >/dev/null; then
    server_install_tree put "${SERVER}/hooks.d" /usr/share/novrin-server/hooks.d -maxdepth 1 -name '*.sh'
fi
if compgen -G "${SERVER}/docs/*.md" >/dev/null; then
    server_install_tree put "${SERVER}/docs" /usr/share/doc/novrin-server/docs -maxdepth 1 -name '*.md'
fi
server_install_tree put "${SERVER}/config" /usr/share/novrin-server/config
put "${SERVER}/caddy/Caddyfile" /usr/share/novrin-server/caddy/Caddyfile
server_install_tree put "${SERVER}/caddy/apps" /usr/share/novrin-server/caddy/apps -maxdepth 1 -name '*.caddyfile'
server_install_tree put "${SERVER}/caddy/public" /usr/share/novrin-server/caddy/public -maxdepth 1 -name '*.caddyfile'
# R44-23: the Novrin Server page in Cockpit (https://<host>:9090/novrin-server), every file 0644.
server_install_tree put "${SERVER}/cockpit/novrin-server" /usr/share/cockpit/novrin-server -maxdepth 1
for f in manifest.json index.html; do
    [[ -f "/usr/share/cockpit/novrin-server/${f}" ]] || { echo "the Cockpit page's ${f} is not installed" >&2; exit 1; }
done
# R45-13: Cockpit's branding for this OS (os-release ID=aurora): "Novrin Server" and the Novrin mark on the
# login page, in place of fedora's "${NAME} ${VARIANT}" ("Novrin Development build").
server_install_tree put "${SERVER}/cockpit/branding/aurora" /usr/share/cockpit/branding/aurora -maxdepth 1
for f in branding.css logo.png brand-large.png apple-touch-icon.png favicon.ico; do
    [[ -f "/usr/share/cockpit/branding/aurora/${f}" ]] || { echo "Cockpit's Novrin branding ${f} is not installed" >&2; exit 1; }
done
grep -qF 'Novrin <b>Server</b>' /usr/share/cockpit/branding/aurora/branding.css \
    || { echo "Cockpit's Novrin branding does not say Novrin Server" >&2; exit 1; }
# R44-31: its launcher (novrin-web-app server-control) and icon, in the Novrin icon sets and hicolor.
put "${SERVER}/applications/org.novrin.server-control.desktop" /usr/share/applications/org.novrin.server-control.desktop
for theme in Novrin NovrinDark hicolor; do
    put "${SERVER}/icons/org.novrin.server-control.svg" "/usr/share/icons/${theme}/scalable/apps/org.novrin.server-control.svg"
    gtk-update-icon-cache -f "/usr/share/icons/${theme}" 2>/dev/null || true
done
assert_line /usr/share/applications/org.novrin.server-control.desktop 'Exec=/usr/libexec/novrin-server/novrin-server-control'
assert_line /usr/share/applications/org.novrin.server-control.desktop 'Icon=org.novrin.server-control'
put "${SERVER}/systemd/caddy-novrin-server.conf" /usr/lib/systemd/system/caddy.service.d/50-novrin-server.conf
server_install_tree put "${SERVER}/systemd" /usr/lib/systemd/system -maxdepth 1 \( -name '*.service' -o -name '*.timer' -o -name '*.target' -o -name '*.path' \)
put "${SERVER}/firewalld/novrin-server-lan.xml" /usr/lib/firewalld/policies/novrin-server-lan.xml
put "${SERVER}/firewalld/zones/novrin-vpn.xml" /usr/lib/firewalld/zones/novrin-vpn.xml
put "${SERVER}/firewalld/policies/novrin-vpn-out.xml" /usr/lib/firewalld/policies/novrin-vpn-out.xml
put "${SERVER}/systemd/podman-auto-update.timer.d/50-novrin.conf" /usr/lib/systemd/system/podman-auto-update.timer.d/50-novrin.conf
put "${SERVER}/systemd/podman-auto-update.service.d/50-novrin.conf" /usr/lib/systemd/system/podman-auto-update.service.d/50-novrin.conf
put "${SERVER}/systemd/wg-quick@wg0.service.d/50-novrin-alert.conf" /usr/lib/systemd/system/wg-quick@wg0.service.d/50-novrin-alert.conf
put "${SERVER}/tmpfiles/novrin-server.conf" /usr/lib/tmpfiles.d/novrin-server.conf
# R41: every folder a Server package owns under /var/{lib,log,cache,spool} is made at boot by some
# tmpfiles rule, since an installed Novrin keeps its own /var and never gets the image's.
# The rules are read into a file first: piped straight into grep -q, pipefail would fail the check
# whenever grep stops early (SIGPIPE), rule or no rule.
systemd-tmpfiles --cat-config > /tmp/novrin-tmpfiles-all
for pkg in "${SERVER_RPMS[@]}"; do
    while IFS= read -r dir; do
        [[ -d "${dir}" ]] || continue
        grep -qE "^[dDvqQ][^[:space:]]*[[:space:]]+${dir}[[:space:]]" /tmp/novrin-tmpfiles-all \
            || { echo "${pkg} owns ${dir}, which no tmpfiles rule makes at boot" >&2; exit 1; }
    done < <(rpm -ql "${pkg}" | grep -E '^/var/(lib|log|cache|spool)/[^/]+$')
done
rm -f /tmp/novrin-tmpfiles-all
# SSH: keys only, Tailscale/VPN/localhost only ("novrin-server ssh on" starts sshd). Fedora reads only
# /etc/ssh/sshd_config.d; 40- sorts before 50-redhat.conf and sshd keeps the first value it reads.
put "${SERVER}/config/ssh/40-novrin-server.conf" /etc/ssh/sshd_config.d/40-novrin-server.conf
put "${SERVER}/README.md" /usr/share/doc/novrin-server/README.md
# --- install: end ---------------------------------------------------------------------------------

# --- PocketBase: one static binary, pinned by version and by the SHA-256 that the release's
# checksums.txt gives for pocketbase_<version>_linux_amd64.zip. Run as novrin-pocketbase (sysusers.d).
readonly POCKETBASE_VERSION=0.40.6
readonly POCKETBASE_SHA256=0e1f609158ed945f809f8a02ae012aa0427129c66ebb63c1aee76f2c0309373f
readonly POCKETBASE_ZIP="pocketbase_${POCKETBASE_VERSION}_linux_amd64.zip"
mkdir -p /tmp/novrin-pocketbase
curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o "/tmp/novrin-pocketbase/${POCKETBASE_ZIP}" \
    "https://github.com/pocketbase/pocketbase/releases/download/v${POCKETBASE_VERSION}/${POCKETBASE_ZIP}"
[[ "$(sha256_of "/tmp/novrin-pocketbase/${POCKETBASE_ZIP}")" == "${POCKETBASE_SHA256}" ]] \
    || { echo "${POCKETBASE_ZIP}: the download does not match its pinned SHA-256" >&2; exit 1; }
python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("pocketbase", sys.argv[2])' \
    "/tmp/novrin-pocketbase/${POCKETBASE_ZIP}" /tmp/novrin-pocketbase/out
install -D -m 0755 /tmp/novrin-pocketbase/out/pocketbase /usr/libexec/novrin-server/pocketbase
[[ "$(/usr/libexec/novrin-server/pocketbase --version)" == "pocketbase version ${POCKETBASE_VERSION}" ]] \
    || { echo "/usr/libexec/novrin-server/pocketbase is not PocketBase ${POCKETBASE_VERSION}" >&2; exit 1; }
rm -rf /tmp/novrin-pocketbase
put "${SERVER}/config/pocketbase/novrin-pocketbase.sysusers" /usr/lib/sysusers.d/novrin-pocketbase.conf
put "${SERVER}/config/forgejorunner/novrin-runner.sysusers" /usr/lib/sysusers.d/novrin-runner.conf
put "${SERVER}/config/porkbun/novrin-porkbun.sysusers" /usr/lib/sysusers.d/novrin-porkbun.conf
# R54-2: systemd-sysusers skips a line it cannot read with only a warning, and the service then has no user.
for u in novrin-pocketbase novrin-runner novrin-porkbun; do
    out="$(systemd-sysusers --dry-run "/usr/lib/sysusers.d/${u}.conf" 2>&1 || true)"
    if [[ "${out}" == *"${u}.conf:"* ]]; then  # "<file>:<line>: <why>"
        echo "sysusers.d/${u}.conf is not valid: ${out}" >&2; exit 1
    fi
done

# --- The core runs at boot. Quadlet units (Homepage) are generated and enable themselves through
# their own [Install] section; they are never systemctl-enabled.
# podman-auto-update.timer: containers follow their tag nightly at 04:00 (its drop-in above).
# novrin-ca-trust (R43-1): Caddy's public root into the system trust store, at boot and when it changes.
# novrin-cockpit-cert (R44-40): Cockpit on 9090 carries a certificate signed by that root, renewed when due.
systemctl enable cockpit.socket podman.socket caddy.service podman-auto-update.timer novrin-cockpit-cert.timer novrin-ca-trust.path novrin-ca-trust.service
for unit in cockpit.socket podman.socket caddy.service tailscaled.service podman-auto-update.timer novrin-cockpit-cert.timer novrin-ca-trust.path novrin-ca-trust.service; do
    systemctl is-enabled "${unit}" >/dev/null || { echo "${unit} not enabled" >&2; exit 1; }
done
# novrin-ca-trust-user (R43-2): each person's NSS database (Chrome, Brave) trusts that anchor too, at
# login and when it changes. User units, in their own folder so the system-unit install above skips them.
put_exec "${SERVER}/libexec/novrin-ca-trust-user" /usr/libexec/novrin-server/novrin-ca-trust-user
# R53-2: keeps the public name in your own domain at Porkbun on this home's address ("novrin-server porkbun").
put_exec "${SERVER}/libexec/novrin-porkbun-dns" /usr/libexec/novrin-server/novrin-porkbun-dns
# R44-41: Novrin Server Control's launcher and window (cockpit-desktop, Chrome --app).
put_exec "${SERVER}/libexec/novrin-server-control" /usr/libexec/novrin-server/novrin-server-control
put_exec "${SERVER}/libexec/novrin-server-control-window" /usr/libexec/novrin-server/novrin-server-control-window
test -x /usr/libexec/cockpit-desktop || { echo "cockpit-desktop is missing (cockpit-ws): Novrin Server Control needs it" >&2; exit 1; }
for unit in novrin-ca-trust-user.service novrin-ca-trust-user.path; do
    put "${SERVER}/systemd/user/${unit}" "/usr/lib/systemd/user/${unit}"
done
systemctl --global enable novrin-ca-trust-user.path novrin-ca-trust-user.service
test -x /usr/libexec/novrin-server/novrin-ca-trust-user \
    || { echo "novrin-ca-trust-user not installed" >&2; exit 1; }
for unit in novrin-ca-trust-user.path novrin-ca-trust-user.service; do
    test -L "/etc/systemd/user/default.target.wants/${unit}" || { echo "${unit} not enabled for every user" >&2; exit 1; }
done

# --- Firewall: Shield's zones are not touched; the LAN policy only adds from novrin-home to the host.
firewall-offline-cmd --check-config
firewall-offline-cmd --get-policies | tr ' ' '\n' | grep -qx novrin-server-lan \
    || { echo "firewalld policy novrin-server-lan missing" >&2; exit 1; }
[[ "$(firewall-offline-cmd --policy=novrin-server-lan --list-ingress-zones)" == novrin-home ]] \
    || { echo "novrin-server-lan must take traffic from novrin-home only" >&2; exit 1; }
[[ "$(firewall-offline-cmd --policy=novrin-server-lan --list-egress-zones)" == HOST ]] \
    || { echo "novrin-server-lan must lead to the host only" >&2; exit 1; }
# The VPN (novrin-server vpn): wg0 in its own zone, its traffic masqueraded out (never to the host).
[[ "$(firewall-offline-cmd --zone=novrin-vpn --list-interfaces)" == wg0 ]] \
    || { echo "firewalld zone novrin-vpn must hold wg0" >&2; exit 1; }
[[ "$(firewall-offline-cmd --policy=novrin-vpn-out --list-ingress-zones)" == novrin-vpn \
    && "$(firewall-offline-cmd --policy=novrin-vpn-out --list-egress-zones)" == ANY ]] \
    || { echo "novrin-vpn-out must lead from novrin-vpn to ANY" >&2; exit 1; }
# build.sh checked novrin-public before these packages' scriptlets ran: checked again after them.
[[ "$(firewall-offline-cmd --zone=novrin-public --get-target)" == DROP \
    && "$(firewall-offline-cmd --zone=novrin-public --list-services)" == dhcpv6-client \
    && -z "$(firewall-offline-cmd --zone=novrin-public --list-ports)" ]] \
    || { echo "novrin-public no longer drops everything but dhcpv6-client" >&2; exit 1; }

# --- No memory ceilings (R29-2: under R28's oomd a ceiling gets the app killed), images pinned.
! grep -rlE '^[[:space:]]*(MemoryHigh|MemoryMax|MemorySwapMax)[[:space:]]*=' \
    /usr/share/containers/systemd /usr/lib/systemd/system/caddy.service.d \
    || { echo "a Novrin Server unit sets a memory ceiling (files above)" >&2; exit 1; }
! grep -rhE --include='*.container' '^[[:space:]]*Image[[:space:]]*=' /usr/share/containers/systemd | grep -v '@sha256:' \
    || { echo "a Novrin Server image is not pinned by digest (lines above)" >&2; exit 1; }
grep -rqE --include='*.container' '^[[:space:]]*Image[[:space:]]*=' /usr/share/containers/systemd \
    || { echo "no Novrin Server container image found" >&2; exit 1; }

# --- Edition name: /usr/share/novrin/edition is written by build.sh from NOVRIN_EDITION.
sed -i -e 's/^PRETTY_NAME=.*/PRETTY_NAME="Novrin Server"/' -e 's/^VARIANT_ID=.*/VARIANT_ID=server/' /usr/lib/os-release
grep -q '^VARIANT_ID=' /usr/lib/os-release || echo 'VARIANT_ID=server' >> /usr/lib/os-release
assert_line /usr/lib/os-release 'PRETTY_NAME="Novrin Server"'
assert_line /usr/lib/os-release 'VARIANT_ID=server'
assert_line /usr/share/novrin/edition server
