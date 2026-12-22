#!/usr/bin/env python3
"""Tests for "novrin-server porkbun" and libexec/novrin-porkbun-dns, against a stand-in for Porkbun's API on localhost,
over https with a certificate made on the spot. No network needed.
Usage: python3 tools/tests/test-novrin-server-porkbun.py"""
import json
import os
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SERVER = Path(__file__).resolve().parents[2] / "desktop/shell/runtime/server"
TOOL = SERVER / "libexec/novrin-porkbun-dns"
NAME = "talk.example.org"
# Two resolvers that everybody knows: the addresses kept for examples do not count as public.
HOME, OLD = "1.1.1.1", "9.9.9.9"
API, SECRET = "pk1_fake0123456789", "sk1_fake9876543210"


def certificate(folder):
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "2",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost", "-keyout", folder / "key.pem",
                    "-out", folder / "cert.pem"], check=True, capture_output=True)


class Porkbun(ThreadingHTTPServer):
    def __init__(self, folder, port=0):
        super().__init__(("127.0.0.1", port), Handler)
        self.url = f"https://localhost:{self.server_port}/api/json/v3"
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(folder / "cert.pem", folder / "key.pem")
        self.socket = context.wrap_socket(self.socket, server_side=True)
        self.domains, self.scopes, self.allowed = ["example.org"], ["read", "dns"], ["example.org"]
        self.home, self.records = "1.1.1.1", []
        self.asked = []  # (path, body without the keys, were the keys in it?)
        self.instead = {}  # path: what to do there instead, with the handler
        self.lock = threading.Lock()

    def handle_error(self, *_):
        pass  # a client that hangs up, because it does not like the certificate or is tired of waiting

    def add(self, name, content, kind="A"):
        self.records.append({"id": str(100 + len(self.records)), "name": name, "type": kind, "content": content, "ttl": "600",
                             "prio": "0", "notes": ""})

    def writes(self):
        return [(path, body) for path, body, _ in self.asked if "/edit" in path or "/create" in path or "/delete" in path]

    def answer(self, path, body):
        """(status, answer)"""
        with self.lock:
            keys = body.pop("apikey", None), body.pop("secretapikey", None)
            self.asked.append((path, body, keys != (None, None)))
            if path == "/ip":
                return 200, {"status": "SUCCESS", "yourIp": self.home}
            if keys != (API, SECRET):
                return self.error("INVALID_API_KEYS_001", f"not a key: {keys}")  # a server that repeats it
            what = path.split("/")[1:]
            if what == ["ping"]:
                return 200, {"status": "SUCCESS", "yourIp": self.home, "credentialsValid": True, "scopes": self.scopes, "domains": self.allowed}
            if what == ["domain", "listAll"]:
                found = [{"domain": d, "apiAccess": 1} for d in self.domains if d == body.get("domain", d)]
                return 200, {"status": "SUCCESS", "count": len(found), "domains": found}
            if what[2] not in self.domains:
                return self.error("INVALID_DOMAIN", "Invalid domain.")
            if what[1] == "retrieveByNameType":
                name = ".".join((*what[4:], what[2]))
                return 200, {"status": "SUCCESS", "records": [r for r in self.records if (r["name"], r["type"]) == (name, what[3])]}
            if "dns" not in self.scopes:
                return self.error("INSUFFICIENT_SCOPE", "no", 403)
            if what[1] == "create":
                self.add(".".join(filter(None, (body["name"], what[2]))), body["content"], body["type"])
                return 200, {"status": "SUCCESS", "id": 1}
            if what[1] == "edit":
                for record in self.records:
                    if record["id"] == what[3]:
                        record.update(body, name=".".join(filter(None, (body["name"], what[2]))))
                        return 200, {"status": "SUCCESS"}
            return self.error("INVALID_RECORD_ID", "no such record")

    @staticmethod
    def error(code, message, status=400):
        return status, {"status": "ERROR", "code": code, "message": message}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        path = self.path.removeprefix("/api/json/v3")
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if path in self.server.instead:
            self.server.asked.append((path, {}, "apikey" in body))
            return self.server.instead[path](self)
        status, answer = self.server.answer(path, body)
        self.send(status, json.dumps(answer).encode())

    def send(self, status, data, **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class Dns(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.certs = Path(tmp.name)
        certificate(cls.certs)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        for folder in ("root/var/lib/novrin-server/secrets", "run", "bin"):
            (self.tmp / folder).mkdir(parents=True)
        self.key, self.last = self.tmp / "root/var/lib/novrin-server/secrets/porkbun.json", self.tmp / "run/last.json"
        self.calls = self.tmp / "calls"
        self.calls.write_text("")
        (self.tmp / "bin/systemctl").write_text(f'#!/bin/sh\necho "$*" >>"{self.calls}"\n[ "$1" != is-active ] || echo active\n')
        (self.tmp / "bin/systemctl").chmod(0o755)
        self.porkbun = self.fake()
        self.porkbun.add(NAME, OLD)
        self.neighbours()
        self.said = ""
        self.name(NAME)

    def tearDown(self):
        for secret in (API, SECRET):  # whatever a test does: never in an output, never in a list of arguments
            self.assertNotIn(secret, self.said + self.calls.read_text())

    def fake(self):
        server = Porkbun(self.certs)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def neighbours(self):
        for name, content, kind in (("example.org", OLD, "A"), ("vpn.example.org", OLD, "A"), (NAME, "hello", "TXT"),
                                    (NAME, "2606:4700:4700::1111", "AAAA"), ("a.talk.example.org", OLD, "A")):
            self.porkbun.add(name, content, kind)

    def name(self, name, domain="example.org"):
        self.asked_name = name
        self.key.write_text(json.dumps({"name": name, "domain": domain, "apikey": API, "secretapikey": SECRET}))

    def start(self, tool, *args, **env):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "CREDENTIALS_"))} | {
            "PATH": f"{self.tmp}/bin:{os.environ['PATH']}", "NOVRIN_SERVER_ROOT": f"{self.tmp}/root",
            "NOVRIN_PORKBUN_RUN": f"{self.tmp}/run", "NOVRIN_PORKBUN_API": self.porkbun.url, "SSL_CERT_FILE": f"{self.certs}/cert.pem"} | env
        return subprocess.Popen([TOOL if tool is None else tool, *args], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, start_new_session=True)

    def run_it(self, tool, *args, answer="", **env):
        process = self.start(tool, *args, **env)
        out, err = process.communicate(answer, timeout=60)
        self.said += out + err
        self.assertNotIn("Traceback", err)
        return process.returncode, out + err

    def update(self, **env):
        return self.run_it(None, "update", **env)

    def admin(self, *args, **kw):
        return self.run_it(None, *args, **kw)

    def refused(self, *words):
        """An update that changes nothing, says why, and does not fail yet."""
        before = json.dumps(self.porkbun.records)
        self.last.unlink(missing_ok=True)
        code, said = self.update()
        self.assertEqual(code, 0, said)
        for word in words:
            self.assertIn(word, said)
        self.assertEqual(self.porkbun.writes(), [])
        self.assertEqual(json.dumps(self.porkbun.records), before)
        self.assertIn("since", json.loads(self.last.read_text()))

    # The update

    def test_a_new_address_changes_this_record_and_no_other(self):
        others = json.dumps(self.porkbun.records[1:])
        code, said = self.update()
        self.assertEqual((code, self.porkbun.records[0]["content"]), (0, HOME), said)
        self.assertIn(HOME, said)
        self.assertEqual(self.porkbun.writes(), [("/dns/edit/example.org/100", {"name": "talk", "type": "A", "content": HOME})])
        self.assertEqual(json.dumps(self.porkbun.records[1:]), others)
        self.assertEqual(self.porkbun.records[0]["ttl"], "600")

    def test_the_same_address_writes_and_says_nothing(self):
        self.porkbun.records[0]["content"] = HOME
        self.assertEqual(self.update(), (0, ""))
        self.assertEqual(self.porkbun.writes(), [])
        self.assertEqual(json.loads(self.last.read_text())["address"], HOME)

    def test_the_question_for_the_address_has_no_key(self):
        self.update()
        self.assertEqual([keys for path, _, keys in self.porkbun.asked if path == "/ip"], [False])

    def test_a_name_on_the_domain_itself(self):
        self.name("example.org")
        self.assertEqual(self.update()[0], 0)
        self.assertEqual(self.porkbun.writes(), [("/dns/edit/example.org/101", {"name": "", "type": "A", "content": HOME})])

    def test_several_records_or_none(self):
        self.porkbun.add(NAME, HOME)
        self.refused("2 A records")
        self.porkbun.records = [r for r in self.porkbun.records if (r["name"], r["type"]) != (NAME, "A")]
        self.refused("no A record")

    def test_records_of_other_names_do_not_count(self):
        """Even if Porkbun answered with more than was asked for."""
        self.porkbun.records[0]["type"] = "CNAME"
        path = "/dns/retrieveByNameType/example.org/A/talk"
        everything = json.dumps({"status": "SUCCESS", "records": self.porkbun.records}).encode()
        self.porkbun.instead[path] = lambda handler: handler.send(200, everything)
        self.refused("no A record")

    def test_only_a_public_ipv4_address_counts(self):
        for address in ("192.168.1.20", "10.0.0.1", "100.64.0.1", "100.127.255.254", "127.0.0.1", "169.254.1.1", "0.0.0.0", "240.0.0.1",
                        "224.0.0.1", "255.255.255.255", "203.0.113.7", "2606:4700:4700::1111", "::ffff:1.1.1.1"):
            with self.subTest(address):
                self.porkbun.home = address
                self.refused("no public IPv4 address")
        for nonsense in ("", "home", None, 16843009, "1.1.1.1, 9.9.9.9", ["1.1.1.1"]):
            with self.subTest(nonsense):
                self.porkbun.home = nonsense
                self.refused("did not say")

    def test_a_wrong_key(self):
        self.key.write_text(self.key.read_text().replace(SECRET, "sk1_another"))
        self.refused("does not know this pair of keys")
        self.key.write_text("{")
        self.refused("cannot be read")

    def test_answers_that_make_no_sense(self):
        path = "/dns/retrieveByNameType/example.org/A/talk"
        for data in (b"", b"<html>", b"[]", b"null", b"[" * 100000, b'{"status": "SUCCESS"}', b'{"status": "SUCCESS", "records": [1]}',
                     b'{"status": "SUCCESS", "records": [{"id": "../1", "type": "A", "name": "talk.example.org", "content": "9.9.9.9"}]}'):
            with self.subTest(data[:80]):
                self.porkbun.instead[path] = lambda handler: handler.send(200, data)
                self.refused("makes no sense")
        self.porkbun.instead[path] = lambda handler: handler.send(503, b"busy")
        self.refused("503")
        repeats = json.dumps({"status": "ERROR", "code": f"KEY {SECRET}", "message": SECRET}).encode()
        self.porkbun.instead[path] = lambda handler: handler.send(400, repeats)
        self.refused("400, no code")

    def test_a_redirect_is_not_followed(self):
        elsewhere = self.fake()
        for status in (301, 302, 307, 308):
            with self.subTest(status):
                self.porkbun.instead["/dns/retrieveByNameType/example.org/A/talk"] = lambda handler: handler.send(
                    status, b"", Location=elsewhere.url + "/dns/retrieveByNameType/example.org/A/talk")
                self.refused("not followed")
        self.assertEqual(elsewhere.asked, [])

    def test_the_certificate_is_checked_and_http_is_not_used(self):
        for env, word in ((dict(SSL_CERT_FILE="/dev/null"), "no valid certificate"),
                          (dict(NOVRIN_PORKBUN_API=self.porkbun.url.replace("localhost", "127.0.0.1")), "no valid certificate"),
                          (dict(NOVRIN_PORKBUN_API=self.porkbun.url.replace("https", "http")), "only https")):
            with self.subTest(env):
                self.last.unlink(missing_ok=True)
                code, said = self.update(**env)
                self.assertEqual(code, 0)
                self.assertIn(word, said)
        self.assertEqual(self.porkbun.asked, [])

    def test_a_server_that_trickles_is_given_up(self):
        """Each byte comes in time, so only a limit for the whole run ends it."""
        def trickle(handler):
            handler.send_response(200)
            handler.send_header("Content-Length", "100000")
            handler.end_headers()
            for _ in range(100):
                handler.wfile.write(b" ")
                time.sleep(0.1)
        self.porkbun.instead["/ip"] = trickle
        script = TOOL
        quick = self.tmp / "bin/quick"
        text = script.read_text()
        self.assertIn("\nLIMIT = 45 ", text)
        quick.write_text(text.replace("\nLIMIT = 45 ", "\nLIMIT = 1 "))
        quick.chmod(0o755)
        began = time.monotonic()
        code, said = self.run_it(quick, "update")
        self.assertLess(time.monotonic() - began, 6)
        self.assertEqual(code, 0)
        self.assertIn("took too long", said)

    def test_a_name_lookup_that_hangs_is_given_up(self):
        """A real one hangs in C, where no signal handler runs; a sleep with the alarm held back stands for that."""
        slow = self.tmp / "bin/slow"
        text = TOOL.read_text().replace("\nLIMIT = 45 ", "\nLIMIT = 1 ")
        text = text.replace("\ndef main():", "\ndef hang(*_):\n    import signal\n    signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGALRM])\n    time.sleep(8)\n\n\nsocket = __import__('socket')\nsocket.getaddrinfo = hang\n\n\ndef main():")
        slow.write_text(text)
        slow.chmod(0o755)
        began = time.monotonic()
        code, said = self.run_it(slow, "update")
        self.assertLess(time.monotonic() - began, 6)
        self.assertEqual(code, 0)
        self.assertIn("took too long", said)
        self.assertIn("since", json.loads(self.last.read_text()))

    def test_status_in_trouble_still_tells_everything(self):
        self.porkbun.instead["/ip"] = lambda handler: handler.send(503, b"")
        self.update()
        code, said = self.admin("status")
        self.assertEqual(code, 0, said)
        for text in ("Not now:", "503", "Failing since", "Last success: none"):
            self.assertIn(text, said)

    def test_trouble_is_told_once_and_fails_after_hours(self):
        self.porkbun.instead["/ip"] = lambda handler: handler.send(503, b"")
        self.assertIn("Trying again", self.update()[1])
        self.assertEqual(self.update(), (0, ""))
        state = json.loads(self.last.read_text())
        self.last.write_text(json.dumps(state | {"since": time.time() - 4 * 3600}))
        code, said = self.update()
        self.assertEqual(code, 1)
        self.assertIn("has not been kept up to date since", said)
        self.assertEqual(self.update(), (0, ""))  # one alarm a day, not every 5 minutes
        state = json.loads(self.last.read_text())
        self.last.write_text(json.dumps(state | {"alarm": time.time() - 25 * 3600}))
        self.assertEqual(self.update()[0], 1)
        del self.porkbun.instead["/ip"]
        self.assertEqual(self.update()[0], 0)
        self.assertNotIn("since", json.loads(self.last.read_text()))
        self.assertEqual(self.porkbun.records[0]["content"], HOME)

    def test_two_at_once(self):
        runs = [self.start(None, "update") for _ in range(4)]
        for run in runs:
            out, err = run.communicate(timeout=60)
            self.said += out + err
            self.assertEqual((run.returncode, err), (0, ""))
        self.assertEqual([r["content"] for r in self.porkbun.records if (r["name"], r["type"]) == (NAME, "A")], [HOME])
        self.assertEqual([p.name for p in self.last.parent.iterdir()], ["last.json"])

    def test_the_key_comes_from_systemd_when_that_hands_it_over(self):
        given = self.tmp / "given"
        given.mkdir()
        self.key.rename(given / "porkbun.json")
        self.assertEqual(self.update(CREDENTIALS_DIRECTORY=str(given))[0], 0)
        self.assertEqual(self.porkbun.records[0]["content"], HOME)

    # the commands

    def set_key(self, answer=f"{API}\n{SECRET}\n"):
        self.key.unlink(missing_ok=True)
        code, said = self.admin("set-key", self.asked_name, answer=answer)
        self.assertEqual(self.key.exists(), code == 0, said)
        self.assertEqual("enable --now novrin-porkbun.timer" in self.calls.read_text(), code == 0)
        return code, said

    def test_set_key_stores_it_for_root_only_and_turns_the_timer_on(self):
        code, said = self.set_key()
        self.assertEqual(code, 0, said)
        self.assertEqual(stat.S_IMODE(self.key.stat().st_mode), 0o600)
        self.assertEqual(json.loads(self.key.read_text()), {"name": NAME, "domain": "example.org", "apikey": API, "secretapikey": SECRET})
        self.assertEqual(self.porkbun.writes(), [])  # the timer does that
        self.assertNotIn("more than it needs", said)

    def test_a_key_that_does_not_work_is_not_stored(self):
        self.assertIn("does not know this pair", self.set_key(answer=f"{SECRET}\n{API}\n")[1])
        self.assertIn("two keys are needed", self.set_key(answer=f"{API}\n")[1])
        self.porkbun.scopes = ["read"]
        self.assertIn("permission dns", self.set_key()[1])

    def test_a_key_that_may_do_everything_is_told(self):
        self.porkbun.scopes, self.porkbun.allowed = ["full"], ["all"]
        code, said = self.set_key()
        self.assertEqual(code, 0)
        self.assertIn("limit it to example.org", said)

    def test_a_missing_record_is_made_and_no_second_one(self):
        self.assertEqual(self.set_key()[0], 0)
        self.assertEqual(self.porkbun.writes(), [])
        del self.porkbun.records[0]
        self.calls.write_text("")
        self.assertEqual(self.set_key()[0], 0)
        self.assertEqual(self.porkbun.writes(), [("/dns/create/example.org", {"name": "talk", "type": "A", "content": HOME})])

    def test_a_name_that_is_none(self):
        for name in ("", "home", "Home.example.org", "a..org", "-x.example.org", "../x.org", "home.example.org\n", "a." * 127 + "org"):
            with self.subTest(name):
                self.asked_name = name
                self.assertIn("is not a name such as", self.set_key()[1])
        self.assertEqual(self.porkbun.asked, [])

    def test_the_test_settings_do_nothing_without_a_test_root(self):
        """On a real machine no variable may send the key elsewhere."""
        text = ("import runpy, sys; m = runpy.run_path(sys.argv[1]); print(m['API'], m['WHO'], m['KEY'], m['LAST'])")
        env = {"NOVRIN_PORKBUN_API": "https://localhost:1", "NOVRIN_PORKBUN_RUN": "/nowhere", "PATH": os.environ["PATH"]}
        out = subprocess.run([sys.executable, "-B", "-c", text, str(TOOL)], env=env, capture_output=True, text=True, check=True).stdout
        self.assertEqual(out.split(), ["https://api.porkbun.com/api/json/v3", "https://api-ipv4.porkbun.com/api/json/v3",
                                       "/var/lib/novrin-server/secrets/porkbun.json", "/run/novrin-porkbun/last.json"])

    def test_the_service_has_a_fixed_user(self):
        """DynamicUser= with RuntimeDirectory= needs a symlink in /run, and SELinux denies systemd that (R54-1)."""
        unit = (SERVER / "systemd/novrin-porkbun.service").read_text().splitlines()
        self.assertIn("User=novrin-porkbun", unit)
        self.assertFalse([line for line in unit if line.startswith("DynamicUser=")])
        self.assertIn("/usr/lib/sysusers.d/novrin-porkbun.conf", (SERVER.parents[2] / "image/build_files/server.sh").read_text())

    def test_the_system_users_have_a_name_that_sysusers_takes(self):
        """A colon in it, and the user is never made (R54-2)."""
        files = sorted(SERVER.glob("config/*/*.sysusers"))
        self.assertGreaterEqual(len(files), 3)
        for file in files:
            users = [line for line in file.read_text().splitlines() if line.startswith("u ")]
            self.assertTrue(users, file)
            for line in users:
                self.assertRegex(line, r'^u [a-z-]+ - "[^":]+" ', file)

    # novrin-server porkbun

    def command(self, *args, answer=f"{API}\n{SECRET}\n"):
        root = self.tmp / "root"
        (root / "usr/share").mkdir(parents=True, exist_ok=True)
        (root / "usr/libexec/novrin-server").mkdir(parents=True, exist_ok=True)
        for link, to in (("usr/share/novrin-server", SERVER), ("usr/libexec/novrin-server/novrin-porkbun-dns", TOOL)):
            if not (root / link).exists():
                (root / link).symlink_to(to)
        return self.run_it(SERVER / "bin/novrin-server", "porkbun", *args, answer=answer)

    def public_name(self):
        file = self.tmp / "root/var/lib/novrin-server/caddy.env"
        return file.read_text().strip() if file.exists() else None

    def test_the_command_sets_the_public_name_only_when_the_key_works(self):
        wireguard = self.tmp / "root/var/lib/novrin-server/wireguard"
        wireguard.mkdir()
        self.key.unlink()
        code, said = self.command(NAME, answer=f"{SECRET}\n{API}\n")
        self.assertNotEqual(code, 0, said)
        self.assertEqual((self.key.exists(), self.public_name()), (False, None))
        self.assertNotIn("novrin-porkbun.timer", self.calls.read_text())
        code, said = self.command(NAME)
        self.assertEqual(code, 0, said)
        self.assertEqual(self.public_name(), f"NOVRIN_PUBLIC_NAME={NAME}")
        self.assertEqual((wireguard / "endpoint").read_text(), NAME + "\n")
        self.assertIn("enable --now novrin-porkbun.timer", self.calls.read_text())
        self.assertNotIn("duckdns", self.calls.read_text())  # DuckDNS stays as it is
        self.assertIn("start --no-block novrin-porkbun.service", self.calls.read_text())
        self.assertEqual(self.command("status")[0], 0)
        self.calls.write_text("")
        self.assertEqual(self.command("update")[0], 0)
        self.assertEqual(self.calls.read_text(), "start novrin-porkbun.service\n")
        self.assertEqual(self.command("off")[0], 0)
        self.assertEqual((self.key.exists(), self.public_name()), (False, f"NOVRIN_PUBLIC_NAME={NAME}"))
        self.assertNotEqual(self.command("update")[0], 0)

    def test_the_command_refuses_other_words(self):
        for args in ((), ("--create",), (NAME, "x")):
            with self.subTest(args):
                self.assertEqual(self.command(*args)[0], 2)

    def test_the_domain_is_what_the_account_has(self):
        for name, domain in (("talk.example.org", "example.org"), ("example.org", "example.org"), ("talk.example.co.uk", "example.co.uk"),
                             ("a.talk.example.co.uk", "example.co.uk"), ("talk.home.example.org", "home.example.org")):
            with self.subTest(name):
                self.porkbun.domains = ["example.com", "example.org", "example.co.uk", domain]
                self.porkbun.records = []
                self.porkbun.add(name, OLD)
                self.name(name)
                self.calls.write_text("")
                self.assertEqual(self.set_key()[0], 0)
                self.assertEqual(json.loads(self.key.read_text())["domain"], domain)
                self.assertEqual(self.update()[0], 0)
                self.assertEqual([r["content"] for r in self.porkbun.records], [HOME])
        self.porkbun.domains = ["ample.org", "co.uk.example"]
        self.calls.write_text("")
        self.assertIn("sees no domain", self.set_key()[1])

    def test_the_key_is_in_no_argument_list(self):
        """The fake looks at every process when the key arrives, but for those of the shell that runs the tests."""
        seen = []
        def look(handler):
            for path in Path("/proc").glob("[0-9]*/cmdline"):
                try:
                    if os.getsid(int(path.parent.name)) != os.getsid(0):
                        seen.append(path.read_bytes())
                except OSError:
                    pass
            handler.send(500, b"")
        self.porkbun.instead["/ping"] = look
        self.set_key()
        self.assertTrue(any(b"novrin-porkbun-dns\0set-key" in line for line in seen))
        self.assertFalse(any(API.encode() in line or SECRET.encode() in line for line in seen))

    def test_status_and_off(self):
        self.update()
        code, said = self.admin("status")
        self.assertEqual(code, 0, said)
        for text in (f"{NAME} A {HOME}", f"At home:      {HOME}", "Last success: 2", "on, every 5 minutes"):
            self.assertIn(text, said)
        code, said = self.admin("off")
        self.assertEqual(code, 0, said)
        self.assertFalse(self.key.exists() or self.last.exists())
        self.assertIn("disable --now novrin-porkbun.timer", self.calls.read_text())
        self.assertEqual(self.porkbun.records[0]["content"], HOME)
        self.assertIn("Off: no key", self.admin("status")[1])


if __name__ == "__main__":
    unittest.main()
