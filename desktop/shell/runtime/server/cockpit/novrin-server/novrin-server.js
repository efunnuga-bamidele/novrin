// Novrin Server in Cockpit (R44-21): drives the novrin-server CLI through cockpit.spawn.
// Commands are built and checked by commands.js; every command runs through act(), which asks
// first for the destructive ones. Command output is only ever shown with textContent.
(function () {
    "use strict";
    const C = window.NovrinCommands;
    const B = C.build;
    const $ = (sel, root) => (root || document).querySelector(sel);
    const $$ = (sel, root) => Array.from((root || document).querySelectorAll(sel));

    // An element with text and children; strings become text nodes, never markup.
    function el(tag, props, ...kids) {
        const e = document.createElement(tag);
        for (const [k, v] of Object.entries(props || {})) {
            if (v == null || v === false) continue;
            if (k === "text") e.textContent = v;
            else if (k === "class") e.className = v;
            else if (k === "on") for (const [ev, f] of Object.entries(v)) e.addEventListener(ev, f);
            else e.setAttribute(k, v === true ? "" : v);
        }
        for (const kid of kids.flat()) if (kid != null) e.append(kid);
        return e;
    }
    const clear = (e) => { e.replaceChildren(); return e; };
    const fmt = (v) => {
        if (v == null) return "-";
        if (typeof v === "boolean") return v ? "on" : "off";
        if (Array.isArray(v)) return v.length ? v.map(fmt).join(", ") : "none";
        if (typeof v === "object") return Object.entries(v).map(([k, x]) => `${k}: ${fmt(x)}`).join(", ");
        return String(v);
    };

    const LOCAL = C.isLocalWindow(window.location.hostname);
    function message(e) {
        if (e && e.problem === "access-denied")
            return LOCAL
                ? "This needs administrative access: press \u201cTurn on administrative access\u201d at the top and enter your password."
                : "This needs administrative access: turn it on at the top of Cockpit, then try again.";
        if (e && e.problem === "not-found") return "novrin-server is not installed on this machine.";
        return ((e && (e.message || e.problem)) || String(e)).trim();
    }
    // The error line of a card, form or panel: shows stderr as text, or hides.
    function showErr(scope, e) {
        const p = $(".err", scope);
        if (!p) return;
        p.textContent = e ? message(e) : "";
        p.hidden = !e;
    }
    function showOut(scope, text) {
        const pre = $("pre.out:not([id])", scope) || $("pre.out", scope);
        pre.textContent = text.trim() || "Done.";
        pre.hidden = false;
    }

    // --- running commands -----------------------------------------------------------------------
    function run(cmd) {
        const proc = cockpit.spawn(cmd.argv, { superuser: cmd.superuser, err: "message" });
        if (cmd.input !== null) proc.input(cmd.input);
        return proc;
    }
    // The one way the page runs a command: destructive actions are confirmed first (null if not).
    async function act(cmd) {
        if (C.DESTRUCTIVE.has(cmd.action)) {
            const ok = await ask({ title: C.LABELS[cmd.action], target: cmd.target, okLabel: C.LABELS[cmd.action], danger: true });
            if (!ok) return null;
        }
        return run(cmd);
    }
    // Disables the button while fn runs; errors land in scope's error line.
    async function busy(button, scope, fn) {
        if (button) button.disabled = true;
        showErr(scope, null);
        try {
            return await fn();
        } catch (e) {
            showErr(scope, e);
            return null;
        } finally {
            if (button) button.disabled = false;
        }
    }

    // --- the one confirm dialog -----------------------------------------------------------------
    function ask({ title, target, detail, okLabel, danger }) {
        const dlg = $("#confirm");
        $("#confirm-title").textContent = title;
        $("#confirm-target").textContent = target || "";
        $("#confirm-detail").textContent = detail || (danger ? "This cannot be undone from here." : "");
        const ok = $("#confirm-ok");
        ok.textContent = okLabel || "Continue";
        ok.classList.toggle("danger", !!danger);
        dlg.returnValue = "";
        return new Promise((resolve) => {
            dlg.addEventListener("close", () => resolve(dlg.returnValue === "ok"), { once: true });
            dlg.showModal();
        });
    }

    // --- apps -----------------------------------------------------------------------------------
    let appsPromise = null;
    const appName = (id, apps) => ((apps || []).find((a) => a.id === id) || { name: id }).name;
    function loadAppList() {
        appsPromise = act(B.list()).then(C.parse.list).then((v) => v.apps);
        appsPromise.then(fillAppSelects, () => {});
        return appsPromise;
    }
    const apps = () => appsPromise || loadAppList();
    function fillAppSelects(list) {
        for (const sel of $$(".app-select")) {
            const keep = sel.value;
            clear(sel).append(...list.filter((a) => !a.soon).map((a) => el("option", { value: a.id, text: `${a.name} (${a.id})` })));
            if (keep) sel.value = keep;
        }
    }
    function appStatus(a) {
        if (a.soon) return ["Coming soon", "soon"];
        if (!a.on) return ["Off", "off"];
        const down = (a.units || []).filter((u) => u.active !== "active");
        if (!down.length) return ["Running", "ok"];
        return [down.map((u) => `${u.name}: ${u.active}`).join(", "), "warn"];
    }
    function appRow(a, list) {
        const [status, cls] = appStatus(a);
        const sw = el("input", { type: "checkbox", role: "switch", class: "switch", "aria-label": `${a.name} on`, disabled: a.soon });
        sw.checked = !!a.on;
        const href = a.on ? C.safeHttpUrl(a.address) : null;
        const row = el("li", { class: "row app" },
            el("div", { class: "info" },
                el("strong", { text: a.name }),
                el("span", { class: "sub", text: [a.category, a.description].filter(Boolean).join(" · ") })),
            el("div", { class: "meta" },
                el("span", { class: `badge ${cls}`, text: status }),
                a.ram ? el("span", { class: "sub", text: `RAM ${a.ram}` }) : null,
                a.address ? el("span", { class: "sub addr", text: a.address }) : null),
            el("div", { class: "actions" },
                href ? el("a", { class: "btn ghost", href, target: "_blank", rel: "noopener noreferrer", text: "Open" }) : null,
                el("label", { class: "switch-wrap" }, sw)));
        const errLine = el("p", { class: "err", role: "alert", hidden: true });
        row.append(errLine);
        sw.addEventListener("change", () => busy(sw, row, async () => {
            row.classList.add("working");
            try {
                if (sw.checked) await turnOn(a, list);
                else await turnOff(a);
            } finally {
                row.classList.remove("working");
                await loadApps();
            }
        }));
        return row;
    }
    async function turnOn(a, list) {
        const dry = C.parse.dryRun(await act(B.enableDryRun(a.id)));
        const also = dry.pulls.length ? `This also turns on: ${dry.pulls.map((id) => appName(id, list)).join(", ")}` : "";
        const ok = await ask({ title: `Turn on ${a.name}?`, target: also, okLabel: dry.pulls.length ? "Turn them on" : "Turn on" });
        if (!ok) return;
        await act(B.enable(a.id));
    }
    async function turnOff(a) {
        await act(B.disable(a.id));
    }
    async function loadApps() {
        const panel = $("#p-apps");
        const list = await busy(null, panel, loadAppList);
        if (!list) return;
        clear($("#apps-list")).append(...list.map((a) => appRow(a, list)));
    }

    // --- overview and trust -----------------------------------------------------------------------
    async function overview() {
        const ov = C.parse.overview(await act(B.overview()));
        if (typeof ov.server_name === "string") $("#server-name").textContent = ov.server_name;
        homeNetwork(ov.home_network);
        return ov;
    }
    // R52-1: Shield's firewall drops what other devices send while it treats this network as public.
    let homeNet = null;
    function homeNetwork(hn) {
        homeNet = hn && hn.state === "public" ? hn : null;
        $("#home-net").hidden = !homeNet;
        if (!homeNet) return;
        $("#home-net-on").hidden = !!homeNet.open;
        $("#home-net-text").textContent = `The firewall treats \u201c${fmt(homeNet.connection)}\u201d as a public network, so it blocks your apps and the VPN for other devices. Tailscale still works. `
            + (homeNet.open ? "This Wi-Fi has no strong password, so it should stay public." : "If this is your home network, say so here.");
    }
    function wireHomeNetwork() {
        $("#home-net-on").addEventListener("click", (e) => busy(e.currentTarget, $("#home-net"), async () => {
            const ok = await ask({
                title: "Is this your home network?", target: fmt(homeNet && homeNet.connection), okLabel: "Yes, this is home",
                detail: "Every device on this network can then reach your apps, the VPN, SSH when it is on, and any program that listens on port 1025 or higher. Other networks stay as they are. To undo: sudo novrin-server home-network off",
            });
            if (!ok) return;
            await act(B.homeNetworkOn());
            await loadOverview();
        }));
    }
    async function loadOverview() {
        const panel = $("#p-overview");
        const ov = await busy(null, panel, overview);
        if (!ov) return;
        const rows = [
            ["Server name", ov.server_name],
            ["Remote access", ov.remote && (ov.remote.on ? `on, ${fmt(ov.remote.url)}` : "off")],
            ["Public name", ov.public_name],
            ["This network", ov.home_network && ({ home: "home, other devices can connect", public: "public, other devices are blocked" }[ov.home_network.state] || "unknown")],
            ["SSH", ov.ssh && ov.ssh.on],
            ["Exit node", ov.exit_node && ov.exit_node.on],
            ["VPN", ov.vpn && (ov.vpn.enabled ? `on, port ${fmt(ov.vpn.port)}, ${fmt(ov.vpn.endpoint)}, ${fmt(ov.vpn.devices)} devices` : "off")],
            ["Backups", ov.backup && [
                `to ${fmt(ov.backup.targets)}`,
                `last good ${ov.backup.last_ok ? new Date(ov.backup.last_ok * 1000).toLocaleString() : "never"}`,
                ov.backup.stale ? "out of date" : null].filter(Boolean).join(", ")],
            ["Automatic updates", ov.autoupdate],
            ["HTTPS root", ov.ca && (ov.ca.present ? ov.ca.fingerprint : "not made yet")],
        ];
        clear($("#overview-kv")).append(...rows.flatMap(([k, v]) => [el("dt", { text: k }), el("dd", { text: fmt(v) })]));
    }
    async function loadTrust() {
        const panel = $("#p-trust");
        const ov = await busy(null, panel, overview);
        if (!ov) return;
        const ca = ov.ca;
        $("#ca-fingerprint").textContent = ca && ca.present ? fmt(ca.fingerprint) : "Caddy has not made its root yet (it does on its first start).";
        const link = $("#ca-link");
        const href = ca && ca.present ? C.caLink(ov) : null;
        link.hidden = !href;
        if (href) link.href = href;
    }

    // --- backups ----------------------------------------------------------------------------------
    async function loadBackups() {
        const panel = $("#p-backups");
        apps();
        const out = await busy(null, panel, () => act(B.backupStatus()));
        if (out != null) $("#backup-status").textContent = out.trim();
    }
    const withScheme = (v) => (v && !/^[a-z]+:/i.test(v) ? `https://${v}` : v);  // the address field's placeholder has none
    function wireBackups() {
        const card = $("#backup-now").parentElement;
        $("#backup-now").addEventListener("click", (e) => busy(e.currentTarget, card, async () => {
            const out = await act(B.backupNow());
            if (out != null) $("#backup-status").textContent = out.trim();
        }));
        const setup = $("#backup-setup");
        const kind = setup.elements.kind;
        const showKind = () => $$("[data-kind]", setup).forEach((l) => { l.hidden = l.dataset.kind !== kind.value; });
        kind.addEventListener("change", showKind);
        showKind();
        setup.addEventListener("submit", (e) => {
            e.preventDefault();
            const f = setup.elements;
            busy(e.submitter, setup, async () => {
                const cmd = kind.value === "usb" ? B.backupSetupUsb(f.uuid.value.trim())
                    : kind.value === "rest" ? B.backupSetupRest(withScheme(f.url.value.trim()), f.user.value, f.password.value)
                        : B.backupSetupSftp(f.target.value.trim());
                const out = await act(cmd);
                f.password.value = "";
                if (out != null) showOut(setup, out);
            });
        });
        const restore = $("#restore");
        const go = $("#restore-go");
        let checked = null;
        restore.addEventListener("input", () => { checked = null; go.disabled = true; });
        restore.addEventListener("submit", (e) => {
            e.preventDefault();
            const f = restore.elements;
            busy(e.submitter, restore, async () => {
                const app = f.app.value, snap = f.snapshot.value.trim();
                const out = await act(B.restoreDryRun(app, snap));
                showOut(restore, out);
                checked = { app, snap };
                go.disabled = false;
            });
        });
        go.addEventListener("click", () => {
            if (!checked) return;
            const { app, snap } = checked;
            busy(go, restore, async () => {
                const out = await act(B.restore(app, snap));
                if (out != null) { showOut(restore, out); checked = null; }
            }).then(() => { go.disabled = !checked; });
        });
    }

    // --- VPN ----------------------------------------------------------------------------------------
    function kvList(dl, obj) {
        const entries = Object.entries(obj);
        clear(dl).append(...(entries.length ? entries.flatMap(([k, v]) => [el("dt", { text: k }), el("dd", { text: v })])
            : [el("dd", { text: "Nothing to show." })]));
    }
    async function loadVpn() {
        const panel = $("#p-vpn");
        const out = await busy(null, panel, () => act(B.vpnStatus()));
        if (out == null) return;
        kvList($("#vpn-status"), C.parseKV(out));
        const v = await busy(null, panel, async () => C.parse.vpnDevices(await act(B.vpnList())));
        if (!v) return;
        const ul = clear($("#vpn-devices"));
        if (!v.devices.length) ul.append(el("li", { class: "row sub", text: "No devices yet." }));
        for (const d of v.devices) {
            const b = el("button", { type: "button", class: "btn danger", text: "Remove" });
            b.addEventListener("click", () => busy(b, panel, async () => {
                if (await act(B.vpnRemoveDevice(d.name)) != null) await loadVpn();
            }));
            const addrs = el("code", { text: [d.ipv4, d.ipv6].filter((a) => typeof a === "string").join(" ") });
            ul.append(el("li", { class: "row" }, el("span", null, el("strong", { text: d.name }), " ", addrs), b));
        }
    }
    let blobUrls = [];
    function wireVpn() {
        const add = $("#vpn-add");
        add.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, add, async () => {
                const dev = C.parse.vpnDevice(await act(B.vpnAddDevice(add.elements.name.value.trim())));
                blobUrls.forEach((u) => URL.revokeObjectURL(u));
                const qr = URL.createObjectURL(new Blob([dev.qr_svg], { type: "image/svg+xml" }));
                const conf = URL.createObjectURL(new Blob([dev.conf_text], { type: "text/plain" }));
                blobUrls = [qr, conf];
                $("#vpn-qr-img").src = qr;
                const link = $("#vpn-conf-link");
                link.href = conf;
                link.download = `${dev.name}.conf`;
                // R44-41: the local window's downloads land in cockpit-desktop's temporary HOME and vanish
                // with it; the CLI has already saved the person's own copy, so name that file instead.
                link.hidden = LOCAL;
                const saved = $("#vpn-conf-saved");
                saved.textContent = `Saved on this computer: ${dev.conf}`;
                saved.hidden = !LOCAL;
                $("#vpn-conf").textContent = dev.conf_text;
                $("#vpn-qr").hidden = false;
                add.elements.name.value = "";
                await loadVpn();
            });
        });
        const remove = $("#vpn-remove");
        remove.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, remove, async () => {
                const out = await act(B.vpnRemoveDevice(remove.elements.name.value.trim()));
                if (out == null) return;
                showOut(remove, out);
                remove.elements.name.value = "";
                await loadVpn();
            });
        });
    }

    // --- public name and DuckDNS ------------------------------------------------------------------
    async function loadNames() {
        const panel = $("#p-names");
        await busy(null, $("#public-name"), async () => { $("#public-name-show").textContent = (await act(B.publicNameShow())).trim(); });
        await busy(null, $("#duckdns"), async () => { $("#duckdns-status").textContent = (await act(B.duckdnsStatus())).trim(); });
        await busy(null, $("#remote"), async () => {
            const r = (await overview()).remote;
            // null: the overview could not read the setting (no administrative access), not "off".
            $("#remote-state").textContent = r == null ? "Unknown (needs administrative access)" : r.on ? `On: ${r.url}` : "Off";
        });
        // Last: it asks Porkbun, which can take a while.
        await busy(null, $("#porkbun"), async () => { $("#porkbun-status").textContent = (await act(B.porkbunStatus())).trim(); });
        return panel;
    }
    function wireRemote() {
        const card = $("#remote");
        for (const [id, build] of [["#remote-on", B.remoteOn], ["#remote-off", B.remoteOff]])
            $(id).addEventListener("click", (e) => busy(e.currentTarget, card, async () => {
                try {
                    const out = await act(build());
                    if (out != null) showOut(card, out);
                } finally {
                    loadNames();  // a failed "remote on" has still set the name: show the state either way
                }
            }));
    }
    function wireNames() {
        const pn = $("#public-name");
        pn.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, pn, async () => {
                await act(B.publicName(pn.elements.name.value.trim().toLowerCase()));
                pn.elements.name.value = "";
                await loadNames();
            });
        });
        $("#public-name-clear").addEventListener("click", (e) => busy(e.currentTarget, pn, async () => {
            if (await act(B.publicNameClear()) != null) await loadNames();
        }));
        const dd = $("#duckdns");
        dd.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, dd, async () => {
                const cmd = B.duckdns(dd.elements.sub.value.trim().toLowerCase(), dd.elements.token.value.trim());
                dd.elements.token.value = "";
                await act(cmd);
                await loadNames();
            });
        });
        $("#duckdns-off").addEventListener("click", (e) => busy(e.currentTarget, dd, async () => {
            if (await act(B.duckdnsOff()) != null) await loadNames();
        }));
        const pb = $("#porkbun");
        pb.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, pb, async () => {
                const f = pb.elements;
                const cmd = B.porkbun(f.namedItem("name").value.trim().toLowerCase(), f.key.value.trim(), f.secret.value.trim());
                f.key.value = ""; f.secret.value = "";
                await act(cmd);
                await loadNames();
            });
        });
        $("#porkbun-off").addEventListener("click", (e) => busy(e.currentTarget, pb, async () => {
            if (await act(B.porkbunOff()) != null) await loadNames();
        }));
    }

    // --- expose -------------------------------------------------------------------------------------
    async function loadExpose() {
        const form = $("#expose");
        apps();
        const out = await busy(null, form, () => act(B.exposeList()));
        if (out != null) $("#expose-list").textContent = out.trim() || "No app is exposed.";
    }
    function wireExpose() {
        const form = $("#expose");
        form.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, form, async () => {
                await act(B.expose(form.elements.app.value, e.submitter.value));
                await loadExpose();
            });
        });
    }

    // --- security -----------------------------------------------------------------------------------
    async function loadSecurity() {
        const panel = $("#p-security");
        const bans = await busy(null, panel.firstElementChild, async () => C.parse.bans(await act(B.bansList())));
        if (bans) {
            const box = clear($("#bans"));
            if (!bans.jails.some((j) => (j.banned || []).length)) box.append(el("p", { class: "sub", text: "No address is banned." }));
            for (const j of bans.jails) {
                if (!(j.banned || []).length) continue;
                box.append(el("h3", { text: j.name }), el("ul", { class: "rows" }, j.banned.map((ip) => {
                    const row = el("li", { class: "row" }, el("code", { text: ip }));
                    const b = el("button", { type: "button", class: "btn danger", text: "Unban" });
                    b.addEventListener("click", () => busy(b, panel.firstElementChild, async () => {
                        if (await act(B.unban(ip)) != null) await loadSecurity();
                    }));
                    row.append(b);
                    return row;
                })));
            }
        }
        await loadSsh();
    }
    async function loadSsh() {
        const out = await busy(null, $("#ssh"), () => act(B.sshStatus()));
        if (out != null) $("#ssh-status").textContent = out.trim();
    }
    function wireSecurity() {
        for (const [id, build] of [["#ssh-on", B.sshOn], ["#ssh-off", B.sshOff]])
            $(id).addEventListener("click", (e) => busy(e.currentTarget, $("#ssh"), async () => {
                if (await act(build()) != null) await loadSsh();
            }));
    }

    // --- Samba --------------------------------------------------------------------------------------
    async function loadSamba() {
        const card = $("#p-samba").firstElementChild;
        const v = await busy(null, card, async () => C.parse.sambaUsers(await act(B.sambaList())));
        if (!v) return;
        const ul = clear($("#samba-users"));
        if (!v.users.length) ul.append(el("li", { class: "row sub", text: "No users yet." }));
        for (const u of v.users) {
            const b = el("button", { type: "button", class: "btn danger", text: "Remove" });
            b.addEventListener("click", () => busy(b, card, async () => {
                if (await act(B.sambaRemove(u)) != null) await loadSamba();
            }));
            ul.append(el("li", { class: "row" }, el("span", { text: u }), b));
        }
    }
    function wireSamba() {
        const form = $("#samba-add");
        form.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, form, async () => {
                const cmd = B.sambaAdd(form.elements.user.value.trim(), form.elements.password.value);
                form.elements.password.value = "";
                await act(cmd);
                form.elements.user.value = "";
                await loadSamba();
            });
        });
    }

    // --- Headscale, Garage, exit node, reach check ----------------------------------------------------
    async function loadHeadscale() {
        const card = $("#p-headscale").firstElementChild;
        const out = await busy(null, card, () => act(B.headscaleNodes()));
        if (out != null) $("#headscale-nodes").textContent = out.trim() || "No nodes yet.";
    }
    function wireHeadscale() {
        const form = $("#headscale-user");
        form.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, form, async () => {
                const u = form.elements.user.value.trim();
                showOut(form, await act(e.submitter.value === "key" ? B.headscaleKey(u) : B.headscaleUserAdd(u)));
            });
        });
        $("#headscale-apikey").addEventListener("click", (e) => busy(e.currentTarget, form, async () => {
            showOut(form, await act(B.headscaleApikey()));
        }));
    }
    function wireGarage() {
        const form = $("#garage");
        form.addEventListener("submit", (e) => {
            e.preventDefault();
            busy(e.submitter, form, async () => {
                const buckets = form.elements.buckets.value.trim().split(/\s+/).filter(Boolean);
                showOut(form, await act(B.garageInit(form.elements.capacity.value.trim(), buckets)));
            });
        });
    }
    async function loadExitNode() {
        const card = $("#p-exitnode").firstElementChild;
        const out = await busy(null, card, () => act(B.exitNodeStatus()));
        if (out != null) $("#exitnode-status").textContent = out.trim();
    }
    function wireExitNode() {
        const card = $("#p-exitnode").firstElementChild;
        for (const [id, build] of [["#exitnode-on", B.exitNodeOn], ["#exitnode-off", B.exitNodeOff]])
            $(id).addEventListener("click", (e) => busy(e.currentTarget, card, async () => {
                if (await act(build()) != null) await loadExitNode();
            }));
    }
    async function loadReach() {
        const card = $("#p-reach").firstElementChild;
        const button = $("[data-refresh=reach]");
        $("#reach-prose").textContent = "Checking…";
        const out = await busy(button, card, () => act(B.reachCheck()));
        if (out == null) { $("#reach-prose").textContent = ""; return; }
        const r = C.parseReach(out);
        clear($("#reach-checks")).append(...Object.entries(r.checks).flatMap(([k, v]) => [
            el("dt", { text: k }),
            el("dd", { class: /^(ok|yes|pass)/i.test(v) ? "good" : /^(fail|no|error)/i.test(v) ? "bad" : null, text: v })]));
        $("#reach-prose").textContent = r.prose;
    }

    // --- updates ------------------------------------------------------------------------------------
    async function loadUpdates() {
        const card = $("#p-updates").firstElementChild;
        const out = await busy(null, card, () => act(B.autoupdateStatus()));
        if (out != null) $("#autoupdate-status").textContent = out.trim();
        const list = await busy(null, card, loadAppList);
        if (!list) return;
        const ul = clear($("#pins"));
        for (const a of list.filter((x) => x.image === "pinned" || x.image === "auto")) {
            const pinned = a.image === "pinned";
            const b = el("button", { type: "button", class: "btn ghost", text: pinned ? "Unpin" : "Pin" });
            b.addEventListener("click", () => busy(b, card, async () => {
                await act(pinned ? B.unpin(a.id) : B.pin(a.id));
                await loadUpdates();
            }));
            ul.append(el("li", { class: "row" },
                el("div", { class: "info" }, el("strong", { text: a.name }),
                    el("span", { class: "sub", text: pinned ? "Pinned: stays on its shipped image" : "Follows its tag nightly" })), b));
        }
        if (!ul.children.length) ul.append(el("li", { class: "row sub", text: "No app can be pinned." }));
    }
    function wireUpdates() {
        const card = $("#p-updates").firstElementChild;
        $("#autoupdate-now").addEventListener("click", (e) => busy(e.currentTarget, card, async () => {
            const out = await act(B.autoupdateNow());
            if (out != null) $("#autoupdate-status").textContent = out.trim();
        }));
    }

    // --- panels: each loads the first time it is opened; Refresh loads it again -------------------
    const loaders = {
        apps: loadApps, overview: loadOverview, backups: loadBackups, vpn: loadVpn, names: loadNames,
        expose: loadExpose, security: loadSecurity, samba: loadSamba, headscale: loadHeadscale,
        garage: async () => {}, exitnode: loadExitNode, reach: loadReach, updates: loadUpdates, trust: loadTrust,
    };
    const loaded = new Set();
    // R45-14: the sections bar across the top. Its items scroll sideways when the window is narrow;
    // the current one is kept in view, and the edges fade where more items are hidden.
    const navScroll = $("#nav-scroll");
    const navItems = $$("#topbar [data-panel]");
    const calm = window.matchMedia("(prefers-reduced-motion: reduce)");
    function reveal(b) {
        const r = b.getBoundingClientRect(), s = navScroll.getBoundingClientRect(), pad = 28;
        const dx = r.left < s.left + pad ? r.left - s.left - pad : r.right > s.right - pad ? r.right - s.right + pad : 0;
        if (dx) navScroll.scrollBy({ left: dx, behavior: calm.matches ? "auto" : "smooth" });  // sideways only, never the shell
    }
    function fades() {
        const max = navScroll.scrollWidth - navScroll.clientWidth;
        navScroll.classList.toggle("more-left", navScroll.scrollLeft > 1);
        navScroll.classList.toggle("more-right", navScroll.scrollLeft < max - 1);
    }
    navScroll.addEventListener("scroll", fades, { passive: true });
    const fit = new ResizeObserver(fades);  // the bar or its items change size: a window resize, fonts arriving
    for (const e of [navScroll, ...$$("#nav-scroll .nav-items")]) fit.observe(e);
    function show(name) {
        if (!(name in loaders)) name = "apps";
        for (const b of navItems) {
            if (b.dataset.panel === name) { b.setAttribute("aria-current", "page"); reveal(b); }
            else b.removeAttribute("aria-current");
        }
        for (const p of $$("section.panel")) p.hidden = p.dataset.panel !== name;
        if (!loaded.has(name)) {
            loaded.add(name);
            loaders[name]();
        }
    }
    // Left and Right step between the items (wrapping), Home and End jump; Tab passes through.
    $("#topbar").addEventListener("keydown", (ev) => {
        const j = C.nextIndex(ev.key, navItems.indexOf(document.activeElement), navItems.length);
        if (j < 0) return;
        ev.preventDefault();
        navItems[j].focus({ preventScroll: true });
        reveal(navItems[j]);
    });
    for (const b of navItems) b.addEventListener("click", () => show(b.dataset.panel));
    for (const b of $$("[data-refresh]")) {
        if (b.dataset.refresh !== "reach") b.addEventListener("click", () => loaders[b.dataset.refresh]());
        else b.addEventListener("click", loadReach);
    }
    // R44-41: the local window (cockpit-desktop). Links leave through xdg-open, as the window has no
    // network; administrative access is asked for through the system's password prompt (pkexec).
    function wireLocal() {
        if (!LOCAL) return;
        document.addEventListener("click", (ev) => {
            const a = ev.target instanceof Element ? ev.target.closest("a[href]") : null;
            const href = a ? a.getAttribute("href") : "";
            if (!/^https?:/i.test(href)) return;
            ev.preventDefault();
            Promise.resolve(act(B.openLink(href))).catch(() => {});
        });
        const bar = $("#admin-bar");
        const su = cockpit.dbus(null, { bus: "internal" }).proxy("cockpit.Superuser", "/superuser");
        const sync = () => { bar.hidden = !su.valid || su.Current !== "none"; };
        su.wait(sync);
        su.addEventListener("changed", sync);
        $("#admin-on").addEventListener("click", (ev) => busy(ev.currentTarget, bar, async () => {
            if (!(su.Bridges || []).includes("pkexec"))
                throw new Error("This window cannot ask for administrative access here; run sudo novrin-server in a terminal instead.");
            await su.Start("pkexec");
            window.location.reload();
        }));
    }

    wireLocal();
    wireHomeNetwork();
    wireBackups();
    wireVpn();
    wireNames();
    wireRemote();
    wireExpose();
    wireSecurity();
    wireSamba();
    wireHeadscale();
    wireGarage();
    wireExitNode();
    wireUpdates();
    show("apps");
    overview().catch(() => {});  // the server's name and the home-network notice, on every panel
    fades();
}());
