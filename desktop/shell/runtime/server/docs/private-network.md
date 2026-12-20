# Private network

Two ways to reach Novrin Server from outside your home: Tailscale (on by default, nothing to set up on
the router) and the server's own WireGuard VPN, described here.

## VPN server (WireGuard)

Your phone or laptop connects straight to this machine over WireGuard, without an outside service.
Connected devices reach the same apps as on your home network (the web apps, SSH, remote desktop and
the apps' own ports), use this machine's DNS (Shield's Quad9 resolver, or AdGuard Home when
`novrin-server dns53 on` is in use), and browse the internet through your home connection.

### Turn it on

```
sudo novrin-server enable vpn       # or: sudo novrin-server vpn enable
```

This listens on UDP 51820, opens that port in the firewall and switches on IP forwarding. Each device
gets an address in 10.66.0.0/24 and in a private IPv6 range made for this machine.

### The router: forward 51820/udp

In your router's settings, forward **UDP port 51820** to this machine's LAN address. Without that,
the VPN works on your home network only. Give the machine a fixed LAN address (a DHCP reservation in
the router) so the forward keeps pointing at it.

### Your Wi-Fi must be a home network

Shield's firewall has two modes. On a public network it drops everything other devices send,
including the VPN and whatever your router forwards. `novrin-server` warns when that is so (when you
turn on the VPN or an app, in `novrin-server reach-check`, and on the Novrin Server page in Cockpit).
While this machine is on your home network, run:

```
sudo novrin-server home-network on
```

This marks only the network you are on now; every other network keeps Shield's mode. Devices on it
can then reach your apps, the VPN, SSH when it is on, and any program that listens on port 1025 or
higher. Wi-Fi without a password is refused. `novrin-server home-network status` shows the state, and
`sudo novrin-server home-network off` makes the network public again.

### The endpoint is your public name

Devices connect to the server's public name (`NOVRIN_PUBLIC_NAME` in
`/var/lib/novrin-server/caddy.env`, a dynamic DNS name that follows your home's IP address), on port
51820. Set it before you add devices: without it, a new device gets the machine's LAN address and
works only at home. If you set or change the name later, remove and add the devices again.

### Add a device

```
sudo novrin-server vpn add-device phone
```

Names use letters, digits, `_`, `.` and `-` (up to 32). The command prints where it saved the
device's config file (in `~/.local/share/novrin-server/wireguard/`, readable by you only) and, in a
terminal, shows a QR code.

- **Phone or tablet:** install the official WireGuard app (App Store or Google Play), tap +, and
  scan the QR code.
- **Laptop or PC:** install WireGuard from wireguard.com (Windows, macOS) or your distribution
  (`wireguard-tools` on Linux), and import the `.conf` file.

The file holds the device's private key: treat it like a password and delete it once imported.

Other commands: `novrin-server vpn status` (any user), `sudo novrin-server vpn list`,
`sudo novrin-server vpn remove-device phone` (the device can no longer connect) and
`sudo novrin-server vpn disable` (the keys and devices are kept for next time).

### A commercial VPN on the server conflicts with this

Do not run a commercial VPN (NordVPN, Surfshark, Proton VPN and the like) on the server while the VPN
server is on. It takes over the machine's routes and DNS, so replies to your devices leave through the
commercial tunnel instead of your home connection and the connection fails. On the server, turn the
commercial VPN off; on a device, use one VPN at a time.

## SSH

    novrin-server ssh on        # refuses until ~/.ssh/authorized_keys holds a key
    novrin-server ssh status    # on or off, and how many keys
    novrin-server ssh off

SSH accepts keys only: no passwords, no root login, three tries, 30 seconds to log in
(`/etc/ssh/sshd_config.d/40-novrin-server.conf`). It answers only Tailscale (100.64.0.0/10,
fd7a:115c:a1e0::/48), the VPN (10.66.0.0/24) and this machine; a LAN address is turned away even with
a valid key. **Threat closed:** password guessing. A key cannot be guessed, and nobody on the LAN or
the internet gets to try.

`ssh-copy-id` cannot work while SSH is off, so add the key by hand: on the phone or laptop run
`cat ~/.ssh/id_ed25519.pub` (make one first with `ssh-keygen -t ed25519`) and paste that line into
`~/.ssh/authorized_keys` on this machine (folder mode 700, file mode 600). Then connect with
`ssh <you>@<this machine's Tailscale name>`, or `ssh <you>@10.66.0.1` over the VPN.

## Remote desktop

Turn on KDE's remote desktop (krdp) in **System Settings → Remote Desktop** and set its user and
password there. Connect with any RDP app (Windows Remote Desktop, Remmina, the mobile RDP apps) to
`<this machine>.<your tailnet>.ts.net` over Tailscale or `10.66.0.1` over the VPN.
**Threat closed:** remote desktop exposed on the LAN. The Novrin Server LAN policy rejects 3389
(TCP and UDP) from the home network before Shield's zone would open it, so only Tailscale and the
VPN reach it.

## Your databases from anywhere

PostgreSQL, MariaDB, Valkey, MongoDB and Supabase's pooler listen on 127.0.0.1 only. To use one from
your other devices:

    novrin-server expose postgres on    # or mariadb, valkey, mongodb, supabase
    novrin-server expose list
    novrin-server connect postgres      # the connection string
    novrin-server expose postgres off

`expose` publishes the port on this machine's Tailscale address and, when the VPN is on, on
10.66.0.1; never on a LAN address (Supabase: the pooler's 15432 session and 16543 transaction ports,
through `/var/lib/novrin-server/supabase/docker-compose.override.yml`). Tailscale keeps a device's
address for as long as it stays in the tailnet; if it changes, or you turn the VPN on or off, run
`expose ... on` again. **Threat closed:** a database open to the LAN or the internet. A published
port bypasses firewalld, so binding to the tailnet and VPN addresses is what keeps everyone else out.
On the tailnet and the VPN the database password is all that protects it.

`novrin-server connect` prints, for every app that is on (or just the one you name):
`postgresql://`, `mysql://`, `redis://`, `mongodb://...?authSource=admin`, `mqtt://` (Mosquitto
already answers Tailscale and the VPN on 1883), and Supabase's API URL, anon key and pooler strings.
The host is this machine's MagicDNS name, else its Tailscale address. Passwords appear only on a
terminal or with `--secrets`; through a pipe or into a log you get `<password>` (`--no-secrets`
forces that).
