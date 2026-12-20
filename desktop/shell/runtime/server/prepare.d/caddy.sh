# shellcheck shell=bash
# Caddy (runs as root through "+" in the caddy.service drop-in): the LAN name and the web login
# (user admin) for apps without a login of their own. The hash goes in on stdin.
[[ -n "$(env_get caddy NOVRIN_SERVER_NAME)" ]] || env_put caddy NOVRIN_SERVER_NAME "$(server_name)"
secret_put caddy WEB_PASSWORD
if [[ -z "$(env_get caddy NOVRIN_WEB_HASH)" ]]; then
    env_put caddy NOVRIN_WEB_HASH "$(secret_get caddy WEB_PASSWORD | caddy hash-password)"
fi
mkdir -p "${ETC}/caddy"
# R51-2: the site of every app that is on, fresh from the image, on each Caddy start. A default-on app
# (ntfy) never runs "enable", so its site was never put in place; a site taken out once (a port Caddy
# could not bind before R45-15) never came back; and an image update never refreshed a copied site.
site_ids="$(app_ids)"
for site in "${SHARE}"/caddy/apps/*.caddyfile; do
    [[ -f "${site}" ]] || continue
    site_id="$(basename "${site}" .caddyfile)"
    grep -qxF -- "${site_id}" <<< "${site_ids}" || continue  # app() would exit, and Caddy not start
    app "${site_id}"
    if { ! is_container || available; } && is_on; then cp -f "${site}" "${ETC}/caddy/${site_id}.caddyfile"; fi
done
# The global IPv6 /64s of the LAN interfaces, for the Caddyfile's novrin_private: a LAN browser may
# reach <host>.local on its global IPv6 address. Found again on every start (the ISP can change the
# prefix: "systemctl restart caddy" after that). ULAs (fc00::/7) are allowed in the Caddyfile already.
lan6="$(ip -6 -o addr show scope global 2>/dev/null | awk '
    $2 ~ /^(lo|tailscale|wg|podman|veth|waydroid)/ || $3 != "inet6" { next }
    {
        a = tolower($4); sub(/\/.*/, "", a)
        if (a ~ /^f[cd]/) next
        l = a; r = ""
        if ((i = index(a, "::")) > 0) { l = substr(a, 1, i - 1); r = substr(a, i + 2) }
        nl = (l == "") ? 0 : split(l, L, ":"); nr = (r == "") ? 0 : split(r, R, ":")
        for (k = 1; k <= 8; k++) H[k] = "0"
        for (k = 1; k <= nl; k++) H[k] = L[k]
        for (k = 1; k <= nr; k++) H[8 - nr + k] = R[k]
        for (k = 1; k <= 4; k++) { sub(/^0+/, "", H[k]); if (H[k] == "") H[k] = "0" }
        print H[1] ":" H[2] ":" H[3] ":" H[4] "::/64"
    }' | sort -u | paste -sd ' ' -)"
if [[ -n "${lan6}" ]]; then env_put caddy NOVRIN_LAN6_PREFIXES "${lan6}"; else env_del caddy NOVRIN_LAN6_PREFIXES; fi
