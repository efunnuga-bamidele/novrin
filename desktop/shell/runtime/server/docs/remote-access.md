# Remote access

## Headscale and Headplane: your own Tailscale server

**Headscale** is a self-hosted coordination server for Tailscale: your devices sign in to this
machine instead of to Tailscale's servers, and the tailnet (its users, devices and keys) is yours.
**Headplane** is its web UI, on `https://<host>.local:8417/`. Both are off by default.

Only two ports face the internet, and only while Headscale is on:

| Port | What answers | Why |
|------|--------------|-----|
| 443/tcp | Caddy, on your public name, with a Let's Encrypt certificate | Devices sign in and keep in touch; the DERP relay runs over it |
| 3478/udp | Headscale's STUN | Helps devices behind NAT find a direct path |

Headscale's own API, metrics and gRPC listen on 127.0.0.1 only; Headplane is LAN and Tailscale only.
Headscale relays only through its own DERP relay (Tailscale's public relays are off; the line to
turn them on is in `/usr/share/novrin-server/config/headscale/config.yaml`).

### Setting it up

1. **A public name** that points at your home's public address:
   `sudo novrin-server public-name <your.domain>`, or a free DuckDNS name with
   `sudo novrin-server duckdns <sub>` (gives `<sub>.duckdns.org`).
2. **Router port forwards** to this machine's LAN address: TCP 443 and UDP 3478. Nothing else.
   Caddy gets its certificate over 443 (TLS-ALPN), so port 80 need not be forwarded.
3. **Turn it on**: `sudo novrin-server enable headscale`. It refuses without a public name. Turning
   it on adds the public Caddy site and opens 3478/udp; `disable headscale` removes both.
4. **A user and a key**: `sudo novrin-server headscale user add <name>`, then
   `sudo novrin-server headscale key <name>` (reusable, valid 90 days). The key is shown once and
   not stored.
5. **Optional, the web UI**: `sudo novrin-server enable headplane`, then log in on
   `https://<host>.local:8417/` with a key from `sudo novrin-server headscale apikey` (90 days).

### Joining devices

`sudo novrin-server headscale join-help` prints these steps with your public name filled in.

- **Linux**: `sudo tailscale up --login-server https://<public name>` (add `--authkey <key>` to skip
  the browser step).
- **Android**: in the official Tailscale app, Settings > Accounts > the three-dot menu > Use an
  alternate server, then enter `https://<public name>`.
- **iPad and iPhone**: in the official Tailscale app, the account icon > Log in..., then the options
  menu > Use custom coordination server, then enter `https://<public name>`.
- **Windows**: in a terminal, `tailscale login --login-server https://<public name>`.

When the sign-in page shows a `headscale nodes register ...` command, run it on this machine as
`sudo podman exec novrin-headscale headscale nodes register ...`.

The stock Tailscale client works with either Tailscale's servers or Headscale, one at a time. To
move a device over: `tailscale logout`, then `tailscale up --login-server https://<public name>`.
To go back, `tailscale logout` and `tailscale up` without `--login-server`.

**Exit node**: on the device, `tailscale up --login-server https://<public name> --advertise-exit-node`;
then here, `sudo novrin-server headscale nodes` for its ID and
`sudo novrin-server headscale approve-exit <id>`.

### What is and is not watched

Headscale itself does not log the client's address when a pre-auth key is wrong, so there is
nothing of its own to match. Pre-auth and API keys are long random strings and expire after 90
days. Requests to Headscale's API that are refused (401 or 403) are in Caddy's access log
(`/var/log/caddy/access.log`), which fail2ban watches.

**fail2ban** turns on by itself when you set a public name (or `sudo novrin-server enable
fail2ban`). After 5 failed logins in 10 minutes it bans the address for an hour: SSH, the web
login of the apps behind Caddy's password (Zigbee2MQTT, Dozzle), 401/403 answers on Headscale's
public site, and Vaultwarden. Tailscale (100.64.0.0/10) and the VPN (10.66.0.0/24) are never
banned; the home LAN is not exempt, so a compromised device at home is banned too.
`sudo fail2ban-client status <jail>` lists the bans; `sudo fail2ban-client unban <address>` lifts one.

**The apps stay LAN-only.** Forwarding 443 lets the internet reach Caddy, but every app site (and
Homepage) cuts the connection for any client outside the LAN, Tailscale and the VPN, whatever name
it asks for. Only Headscale's public site answers. A LAN browser on IPv6 is let in by your global
IPv6 prefix, which Caddy reads at each start: after your ISP changes that prefix, run
`sudo systemctl restart caddy`, or reboot.

## Public name, your own domain and DuckDNS

Headscale, the VPN and any public Caddy site need a name that points at your network's public
address.

- **Your own domain**: point an A record at your public address, then
  `sudo novrin-server public-name home.example.org`. `novrin-server public-name show` prints it.
- **Your own domain at Porkbun**, when your address at home changes: at porkbun.com, switch on **API
  Access** in the details of that one domain, then make a key at porkbun.com/account/api. Limit it to
  the domain and to the permission `dns`, but **not** to IP addresses, because yours changes. Then
  `sudo novrin-server porkbun home.example.org` asks for the API key and the secret key without
  showing them, tries them, makes the A record if there is none and sets the public name.
  `novrin-porkbun.timer` then corrects that one record every 5 minutes; it changes no other record
  and deletes none. `sudo novrin-server porkbun status` shows how it is going; after 3 hours of trouble
  an alert goes out through ntfy, then one a day. `sudo novrin-server porkbun off` stops it and deletes
  the key here; delete it at Porkbun too. The key is in
  `/var/lib/novrin-server/secrets/porkbun.json` (root only). Whoever steals it can point the domain
  elsewhere, so delete it at Porkbun if you suspect that.
- **Other names in the same domain** need no updater: make them a CNAME to this name at Porkbun.
- **No domain (free)**: make an account at duckdns.org, add a subdomain, then
  `sudo novrin-server duckdns <subdomain>`. It asks for the DuckDNS token (shown at the top of
  duckdns.org); the token is not shown as you type and is never put on a command line. It is kept
  only in `/var/lib/novrin-server/secrets/duckdns.curl` (root only). The name becomes
  `<subdomain>.duckdns.org`, and `novrin-duckdns.timer` tells DuckDNS your current address every 5
  minutes. `novrin-server duckdns status` shows whether the timer is on and the last successful
  update; a refused update sends an alert through ntfy.
- **Both**: DuckDNS and Porkbun can be on together. They update different names, so when one is down the
  other still leads home. The one set last is the public name; `sudo novrin-server public-name <name>`
  chooses. A VPN profile holds one name, so give a device a second profile for the other.
- With a commercial VPN on, this machine's public address is the VPN's, and both names would point
  there. Keep it off on the server.
- `sudo novrin-server duckdns off` stops the updates and deletes the token file. The public name
  stays until `sudo novrin-server public-name clear`, which refuses while Headscale is on (its
  public site needs the name).

## Reach check

`novrin-server reach-check` reports whether the internet can reach this machine:

- `router_wan`: the address the router says it has (UPnP; `unknown` when UPnP is off).
- `public_ip`: the address Tailscale's STUN servers see.
- `cgnat`: `yes` when the router's address is private (100.64.0.0/10, 10/8, 172.16/12,
  192.168/16) or differs from the public one. CGNAT (carrier-grade NAT) means your provider shares
  one public address between many customers: no port forward can reach this machine, so Headscale
  and the VPN cannot be reached from outside. Free ways round it: Tailscale's free plan (the stock
  Tailscale app, logged in to Tailscale, needs no open ports), or ask your provider for a public
  IPv4 address.
- `dns`: whether the public name resolves to the public address (`ok`, `mismatch`, `unset`).
- `home_network`: `public` means Shield's firewall blocks other devices on this network, and with them
  every port forward. At home, run `sudo novrin-server home-network on`.
- `forward.443/tcp`, `forward.3478/udp`, `forward.51820/udp`: `upnp-mapped` when the router lists
  a UPnP mapping, else `unknown`. When there is no CGNAT, forward these three ports on the router
  to this machine's LAN address. They cannot be tested from inside your network: check from a phone
  on mobile data with Wi-Fi off.

Setting a public name switches on a weekly check (`novrin-reach-check.timer`) that alerts through
ntfy when the network is behind CGNAT, the name does not point at your address, or the firewall
treats the network as public.

## Exit node

`sudo novrin-server exit-node on` lets your devices send their internet traffic through this
machine (off by default). It switches on IP forwarding (`/etc/sysctl.d/60-novrin-exit-node.conf`)
and advertises the exit node; then approve it, in Tailscale's admin console (the machine's menu >
Edit route settings > Use as exit node) or, with Headscale, with
`sudo novrin-server headscale approve-exit <node-id>`. `sudo novrin-server exit-node off` stops
advertising; forwarding stays on until the next boot, as the containers need it.
`novrin-server exit-node status` shows the advertised state.

**A commercial VPN on the server** (Proton, Mullvad and the like) conflicts with all of this: it
takes over the routes and DNS that the tailnet and the exit node rely on. Run such a VPN on the
devices instead, or use this machine as their exit node.

## fail2ban (`fail2ban`): ban repeated bad logins

- What it does: bans an address for an hour after 5 failed logins in 10 minutes, for SSH, the web
  login Caddy puts in front of apps, and Vaultwarden. The LAN is not exempt.
- On and off: `novrin-server enable fail2ban`; it also turns on by itself with
  `novrin-server public-name`.
- RAM: about 40 MB.
