// Novrin Server's Cockpit page: the novrin-server commands it runs, built and checked here (R44-20).
// Pure: no DOM, no cockpit. The page loads it as window.NovrinCommands; node tests require() it.
// Each builder checks its input, then returns {action, target, argv, superuser, input}:
// argv for cockpit.spawn, superuser "require" (the command needs root) or "try" (it does not),
// input for stdin or null. Secrets (passwords, tokens) only ever go in input, never in argv.
(function (root, factory) {
    "use strict";
    if (typeof module === "object" && module.exports) module.exports = factory();
    else root.NovrinCommands = factory();
}(typeof self !== "undefined" ? self : this, function () {
    "use strict";
    const CLI = "novrin-server";

    // --- validators: each returns the value to use, or throws -----------------------------------
    function str(v, what) {
        if (typeof v !== "string" || v === "") throw new Error(`${what}: empty`);
        return v;
    }
    function match(re, max, what) {
        return (v) => {
            str(v, what);
            if (v.length > max) throw new Error(`${what}: longer than ${max} characters`);
            if (!re.test(v)) throw new Error(`${what}: "${v}" is not allowed`);
            return v;
        };
    }
    // ^[a-z0-9-]+$, but never a leading "-" (it would read as an option).
    const appId = match(/^[a-z0-9][a-z0-9-]*$/, 64, "app id");
    const name = match(/^[a-z_][a-z0-9_-]{0,31}$/, 32, "name");
    // The VPN's own rule (vpn_name_ok in vpn.sh): wider than a Samba user name.
    const vpnName = match(/^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}$/, 32, "device name");
    const duckSub = match(/^[a-z0-9][a-z0-9-]*$/, 63, "DuckDNS name");
    const uuid = match(/^[0-9A-Fa-f][0-9A-Fa-f-]{3,35}$/, 36, "disk UUID");
    const snapshot = match(/^(latest|[0-9a-f]{8,64})$/, 64, "snapshot");
    const size = match(/^[1-9][0-9]*(K|M|G|T|KB|MB|GB|TB|KiB|MiB|GiB|TiB)?$/, 16, "capacity");
    const bucketRe = /^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/;
    function bucket(v) {
        match(bucketRe, 63, "bucket")(v);
        if (v.includes("..")) throw new Error(`bucket: "${v}" is not allowed`);
        return v;
    }
    const labelRe = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;
    function hostname(v) {
        str(v, "name");
        if (v.length > 253) throw new Error("name: longer than 253 characters");
        const labels = v.split(".");
        if (labels.length < 2 || !labels.every((l) => labelRe.test(l)))
            throw new Error(`name: "${v}" is not a host name such as home.example.com`);
        return v;
    }
    function ipv4(v) {
        const parts = v.split(".");
        return parts.length === 4 && parts.every((p) => /^(0|[1-9][0-9]{0,2})$/.test(p) && Number(p) <= 255);
    }
    function ipv6(v) {
        if (v.length > 45 || !/^[0-9A-Fa-f:.]+$/.test(v)) return false;
        let groups = 8, s = v;
        if (s.includes(".")) return false;  // no IPv4 tail (::ffff:192.0.2.1): the CLI (bans.sh) refuses it too
        const halves = s.split("::");
        if (halves.length > 2) return false;
        const count = (h) => (h === "" ? [] : h.split(":"));
        const left = count(halves[0]), right = halves.length === 2 ? count(halves[1]) : [];
        if (![...left, ...right].every((g) => /^[0-9A-Fa-f]{1,4}$/.test(g))) return false;
        const n = left.length + right.length;
        return halves.length === 2 ? n < groups : n === groups;
    }
    function ip(v) {
        str(v, "address");
        if (!ipv4(v) && !ipv6(v)) throw new Error(`address: "${v}" is not an IPv4 or IPv6 address`);
        return v;
    }
    function restUrl(v) {
        str(v, "address");
        if (v.length > 2048) throw new Error("address: longer than 2048 characters");
        // No user:password@ in the address: those go on stdin, never in argv.
        if (!/^https?:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?(\/[A-Za-z0-9._~\/-]*)?$/.test(v) || v.includes(".."))
            throw new Error(`address: "${v}" is not an http(s) address such as https://nas.local:8000/novrin`);
        return v;
    }
    function sftpTarget(v) {
        str(v, "target");
        if (v.length > 512) throw new Error("target: longer than 512 characters");
        if (!/^[a-z_][a-z0-9_-]{0,31}@[A-Za-z0-9.-]+:\/[A-Za-z0-9._\/-]*$/.test(v) || v.includes(".."))
            throw new Error(`target: "${v}" is not user@host:/path`);
        return v;
    }
    // A secret is one line on stdin: no line break, not empty, bounded.
    function secret(v, what) {
        str(v, what);
        if (v.length > 1024) throw new Error(`${what}: longer than 1024 characters`);
        if (/[\r\n\0]/.test(v)) throw new Error(`${what}: a line break is not allowed`);
        return v;
    }
    const porkbunKey = (v, what) => {  // never quoted in the error: it is a secret
        if (typeof v !== "string" || !/^[!-~]{8,200}$/.test(v)) throw new Error(`${what}: not a Porkbun ${what}`);
        return v;
    };
    const duckToken = (v) => {
        secret(v, "token");
        if (!/^[A-Za-z0-9-]{1,128}$/.test(v)) throw new Error("token: not a DuckDNS token");
        return v;
    };
    function onOff(v) {
        if (v !== "on" && v !== "off") throw new Error(`state: "${v}" is not on or off`);
        return v;
    }

    // --- builders -----------------------------------------------------------------------------
    const cmd = (action, target, argv, superuser, input) =>
        ({ action, target: target || "", argv: [CLI, ...argv], superuser, input: input == null ? null : input });
    const root = (action, target, argv, input) => cmd(action, target, argv, "require", input);
    const user = (action, target, argv) => cmd(action, target, argv, "try", null);

    const build = {
        // R44-41: in the local window (no network there) a link opens in the person's own browser,
        // as the person, never as root: xdg-open with an http(s) address only.
        openLink: (url) => {
            const u = safeHttpUrl(url);
            if (!u) throw new Error(`link: "${String(url).slice(0, 80)}" is not an http(s) address`);
            return { action: "openLink", target: u, argv: ["xdg-open", u], superuser: null, input: null };
        },
        list: () => user("list", "", ["list", "--json"]),
        overview: () => user("overview", "", ["overview", "--json"]),
        enableDryRun: (id) => user("enableDryRun", appId(id), ["enable", id, "--dry-run", "--json"]),
        enable: (id) => root("enable", appId(id), ["enable", id]),
        disable: (id) => root("disable", appId(id), ["disable", id]),
        bansList: () => root("bansList", "", ["bans", "list", "--json"]),
        unban: (addr) => root("unban", ip(addr), ["bans", "unban", addr]),
        sambaList: () => root("sambaList", "", ["samba-user", "list", "--json"]),
        sambaAdd: (u, password) => root("sambaAdd", name(u), ["samba-user", "add", u], secret(password, "password") + "\n"),
        sambaRemove: (u) => root("sambaRemove", name(u), ["samba-user", "remove", u]),
        vpnAddDevice: (d) => root("vpnAddDevice", vpnName(d), ["vpn", "add-device", d, "--json"]),
        vpnRemoveDevice: (d) => root("vpnRemoveDevice", vpnName(d), ["vpn", "remove-device", d]),
        vpnStatus: () => user("vpnStatus", "", ["vpn", "status"]),
        vpnList: () => root("vpnList", "", ["vpn", "list", "--json"]),
        backupNow: () => root("backupNow", "", ["backup", "now"]),
        backupStatus: () => root("backupStatus", "", ["backup", "status"]),
        backupSetupUsb: (diskUuid) => (diskUuid
            ? root("backupSetupUsb", uuid(diskUuid), ["backup", "setup", "usb", diskUuid])
            : root("backupSetupUsb", "", ["backup", "setup", "usb"])),
        backupSetupRest: (url, restUser, password) => root("backupSetupRest", restUrl(url), ["backup", "setup", "rest", url],
            secret(restUser, "user") + "\n" + secret(password, "password") + "\n"),
        backupSetupSftp: (target) => root("backupSetupSftp", sftpTarget(target), ["backup", "setup", "sftp", target]),
        restoreDryRun: (id, snap) => root("restoreDryRun", appId(id),
            ["restore", id, ...(snap ? ["--snapshot", snapshot(snap)] : [])]),
        restore: (id, snap) => root("restore", appId(id),
            ["restore", id, ...(snap ? ["--snapshot", snapshot(snap)] : []), "--yes"]),
        publicName: (host) => root("publicName", hostname(host), ["public-name", host]),
        publicNameClear: () => root("publicNameClear", "this server", ["public-name", "clear"]),
        publicNameShow: () => root("publicNameShow", "", ["public-name", "show"]),
        duckdns: (sub, token) => root("duckdns", duckSub(sub), ["duckdns", sub], duckToken(token) + "\n"),
        duckdnsOff: () => root("duckdnsOff", "this server", ["duckdns", "off"]),
        duckdnsStatus: () => root("duckdnsStatus", "", ["duckdns", "status"]),
        porkbun: (host, key, secretKey) => root("porkbun", hostname(host), ["porkbun", host],
            porkbunKey(key, "API key") + "\n" + porkbunKey(secretKey, "secret key") + "\n"),
        porkbunOff: () => root("porkbunOff", "this server", ["porkbun", "off"]),
        porkbunStatus: () => root("porkbunStatus", "", ["porkbun", "status"]),
        expose: (id, state) => root("expose", appId(id), ["expose", id, onOff(state)]),
        exposeList: () => root("exposeList", "", ["expose", "list"]),
        remoteOn: () => root("remoteOn", "", ["remote", "on"]),
        remoteOff: () => root("remoteOff", "", ["remote", "off"]),
        sshOn: () => root("sshOn", "this server", ["ssh", "on"]),
        sshOff: () => root("sshOff", "this server", ["ssh", "off"]),
        sshStatus: () => user("sshStatus", "", ["ssh", "status"]),
        exitNodeOn: () => root("exitNodeOn", "this server", ["exit-node", "on"]),
        exitNodeOff: () => root("exitNodeOff", "this server", ["exit-node", "off"]),
        exitNodeStatus: () => user("exitNodeStatus", "", ["exit-node", "status"]),
        headscaleUserAdd: (u) => root("headscaleUserAdd", name(u), ["headscale", "user", "add", u]),
        headscaleKey: (u) => root("headscaleKey", name(u), ["headscale", "key", u]),
        headscaleApikey: () => root("headscaleApikey", "", ["headscale", "apikey"]),
        headscaleNodes: () => root("headscaleNodes", "", ["headscale", "nodes"]),
        garageInit: (capacity, buckets) => {
            const b = (buckets || []).map(bucket);
            return root("garageInit", b.join(" "), ["garage", "init", ...(capacity ? ["--capacity", size(capacity)] : []), ...b]);
        },
        reachCheck: () => root("reachCheck", "", ["reach-check"]),
        homeNetworkOn: () => root("homeNetworkOn", "", ["home-network", "on"]),
        autoupdateStatus: () => user("autoupdateStatus", "", ["autoupdate", "status"]),
        autoupdateNow: () => root("autoupdateNow", "this server", ["autoupdate", "now"]),
        pin: (id) => root("pin", appId(id), ["pin", id]),
        unpin: (id) => root("unpin", appId(id), ["unpin", id]),
        ca: () => user("ca", "", ["ca"]),
    };

    // Actions that change or remove something the person may want back: one confirm dialog first.
    const DESTRUCTIVE = new Set(["disable", "restore", "vpnRemoveDevice", "sambaRemove", "unban", "sshOff",
        "publicNameClear", "duckdnsOff", "porkbunOff", "exitNodeOff", "remoteOff", "autoupdateNow",
        "publicName", "expose", "duckdns", "porkbun", "backupSetupUsb", "backupSetupRest", "backupSetupSftp"]);
    // What the confirm dialog calls each of them.
    const LABELS = {
        disable: "Turn off app",
        restore: "Restore app from backup (replaces its data)",
        vpnRemoveDevice: "Remove VPN device",
        sambaRemove: "Remove file-sharing user",
        unban: "Unban address",
        sshOff: "Turn off SSH",
        publicNameClear: "Clear public name",
        duckdnsOff: "Turn off DuckDNS",
        porkbunOff: "Turn off Porkbun updates (deletes the stored key)",
        exitNodeOff: "Turn off exit node",
        remoteOff: "Turn off remote access",
        autoupdateNow: "Update all apps now",
        publicName: "Change public name (replaces the current one)",
        expose: "Put app on the internet",
        duckdns: "Set DuckDNS (replaces the stored token)",
        porkbun: "Set Porkbun name (replaces the stored key and the public name)",
        backupSetupUsb: "Set backup to a USB drive (replaces the backup target)",
        backupSetupRest: "Set backup to a rest-server (replaces the backup target)",
        backupSetupSftp: "Set backup to an SFTP server (replaces the backup target)",
    };

    // --- parsers ------------------------------------------------------------------------------
    // key=value lines; other lines (blank, prose) are skipped. The first "=" splits.
    function parseKV(text) {
        const out = {};
        for (const line of String(text).split("\n")) {
            const m = /^\s*([A-Za-z0-9_.-]+)=(.*)$/.exec(line);
            if (m) out[m[1]] = m[2].trim();
        }
        return out;
    }
    // reach-check: key=value lines, a blank line, then prose.
    function parseReach(text) {
        const t = String(text).replace(/\r\n/g, "\n");
        const at = t.search(/\n[ \t]*\n/);
        const head = at < 0 ? t : t.slice(0, at);
        const prose = at < 0 ? "" : t.slice(at).trim();
        return { checks: parseKV(head), prose };
    }
    function parseJSON(text, what) {
        let v;
        try {
            v = JSON.parse(text);
        } catch (e) {
            throw new Error(`${what}: the output is not JSON (${e.message})`);
        }
        if (v === null || typeof v !== "object") throw new Error(`${what}: the output is not a JSON object`);
        return v;
    }
    function needArray(v, key, what) {
        if (!Array.isArray(v[key])) throw new Error(`${what}: no "${key}" list in the output`);
        return v;
    }
    const parse = {
        list: (t) => needArray(parseJSON(t, "novrin-server list"), "apps", "novrin-server list"),
        dryRun: (t) => {
            const v = parseJSON(t, "novrin-server enable --dry-run");
            if (!Array.isArray(v.pulls)) v.pulls = [];
            if (!Array.isArray(v.already_on)) v.already_on = [];
            return v;
        },
        overview: (t) => parseJSON(t, "novrin-server overview"),
        bans: (t) => needArray(parseJSON(t, "novrin-server bans list"), "jails", "novrin-server bans list"),
        sambaUsers: (t) => needArray(parseJSON(t, "novrin-server samba-user list"), "users", "novrin-server samba-user list"),
        vpnDevice: (t) => {
            const v = parseJSON(t, "novrin-server vpn add-device");
            if (typeof v.conf !== "string" || typeof v.conf_text !== "string" || typeof v.qr_svg !== "string")
                throw new Error("novrin-server vpn add-device: no conf, conf_text or qr_svg in the output");
            return v;
        },
        vpnDevices: (t) => needArray(parseJSON(t, "novrin-server vpn list"), "devices", "novrin-server vpn list"),
    };

    // An app's address as a link target: http(s) only (never javascript: or data:), else null.
    function safeHttpUrl(v) {
        if (typeof v !== "string" || v.length > 2048) return null;
        return /^https?:\/\/[^\s"'<>\\]+$/i.test(v) ? v : null;
    }
    // Where a device downloads the HTTPS root (R43-3): overview's ca.url, else the server name's.
    function caLink(overview) {
        const ca = overview && overview.ca;
        if (ca && typeof ca.url === "string" && /^https:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?\/novrin-ca\.crt$/.test(ca.url))
            return ca.url;
        const host = overview && overview.server_name;
        if (typeof host !== "string" || !/^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$/.test(host)) return null;
        return `https://${host.includes(".") ? host : host + ".local"}/novrin-ca.crt`;
    }

    // R45-14: the sections bar's keys. Left and Right step to the next item (wrapping round), Home and
    // End jump to the ends; any other key, or no item focused, is not the bar's (-1).
    function nextIndex(key, i, n) {
        if (!(Number.isInteger(n) && n > 0 && Number.isInteger(i) && i >= 0 && i < n)) return -1;
        if (key === "ArrowRight") return (i + 1) % n;
        if (key === "ArrowLeft") return (i - 1 + n) % n;
        if (key === "Home") return 0;
        if (key === "End") return n - 1;
        return -1;
    }

    // R44-41: "Novrin Server Control" on the server opens the page through cockpit-desktop, which serves
    // it at http://127.0.0.90 in a private network namespace as the logged-in person (no login page).
    const LOCAL_WINDOW_HOST = "127.0.0.90";
    const isLocalWindow = (hostname) => hostname === LOCAL_WINDOW_HOST;

    return {
        isLocalWindow, LOCAL_WINDOW_HOST, nextIndex,
        build, DESTRUCTIVE, LABELS, parseKV, parseReach, parseJSON, parse, safeHttpUrl, caLink,
        validate: { appId, name, duckSub, ip, hostname, restUrl, sftpTarget, uuid, snapshot, size, bucket, secret },
    };
}));
