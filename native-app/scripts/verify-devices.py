#!/usr/bin/env python3
"""Run Swift tests or Fileman --verify-local against ephemeral loopback fixtures.
Requires asyncssh (only the test harness). Never uses system sshd or adb.
"""
import asyncio
import base64
from contextlib import contextmanager
import filecmp
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import pwd
import shlex
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import zipfile
from threading import Thread
import time
from urllib.parse import unquote, urlsplit, quote
from xml.sax.saxutils import escape

import asyncssh

LOCAL = "127.0.0.1"
SECRET = "fixture-s3cret"


def inside(root, path):
    result = (root / path.lstrip("/")).resolve()
    if not result.is_relative_to(root):
        raise ValueError("out of bounds")
    return result


class DAV(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def resolve(self, path):
        return inside(self.server.root, unquote(urlsplit(path).path))

    def handle_one_request(self):
        try:
            super().handle_one_request()
        except (ConnectionResetError, BrokenPipeError):
            pass

    def dispatch(self):
        path = self.resolve(self.path)
        if path.is_relative_to(self.server.root / "dav"):
            auth = base64.b64encode(("tester:" + SECRET).encode()).decode()
            if self.headers.get("Authorization") != "Basic " + auth:
                return self.send_error(401)
        elif not path.is_relative_to(self.server.root / "open"):
            return self.send_error(403)
        size = int(self.headers.get("Content-Length", 0))
        if self.command != "PUT":
            self.rfile.read(size)
        if self.command == "PUT":
            if path.exists() or self.headers.get("If-None-Match") != "*":
                return self.send_error(412)
            with path.open("xb") as dst:
                while size:
                    data = self.rfile.read(min(size, 128 * 1024))
                    if not data:
                        return self.send_error(400)
                    dst.write(data)
                    size -= len(data)
            # Inject same-length corruption. A size comparison alone would miss it.
            if path.stat().st_size == 10 and path.read_bytes() == b"corrupt-me":
                path.write_bytes(b"CORRUPT-ME")
        elif self.command == "MKCOL":
            path.mkdir()
        elif not path.exists():
            return self.send_error(404)
        elif self.command == "PROPFIND":
            items = [path]
            if self.headers["Depth"] == "1" and path.is_dir():
                items.extend(path.iterdir())
            xml = '<D:multistatus xmlns:D="DAV:">'
            for item in items:
                href = "/" + quote(str(item.relative_to(self.server.root))) + ("/" if item.is_dir() else "")
                kind = "<D:collection/>" if item.is_dir() else ""
                xml += (f"<D:response><D:href>{escape(href)}</D:href><D:propstat><D:prop>"
                        f"<D:resourcetype>{kind}</D:resourcetype>"
                        f"<D:getcontentlength>{item.stat().st_size}</D:getcontentlength>"
                        "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>")
            body = (xml + "</D:multistatus>").encode()
            self.send_response(207)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            return self.wfile.write(body)
        elif self.command == "MOVE":
            dest = self.resolve(self.headers["Destination"])
            if self.headers.get("Overwrite") != "F" or dest.exists():
                return self.send_error(412)
            path.rename(dest)
        elif self.command == "GET":
            self.send_response(200)
            self.send_header("Content-Length", str(path.stat().st_size))
            self.end_headers()
            with path.open("rb") as src:
                while chunk := src.read(65536):
                    self.wfile.write(chunk)
                    if path.name == "short.bin":
                        return
                    if path.name == "slow.bin":
                        time.sleep(.035)
            return
        elif self.command == "DELETE":
            path.rmdir() if path.is_dir() else path.unlink()
        self.send_response(201 if self.command in ("PUT", "MKCOL") else 204)
        self.end_headers()

    do_PROPFIND = do_MKCOL = do_PUT = do_GET = do_DELETE = do_MOVE = dispatch


class SSH(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == "tester" and password == SECRET

    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, username, key):
        return username == "tester" and key == SSH.user_key


async def android(reader, writer, root):
    async def service():
        return (await reader.readexactly(int(await reader.readexactly(4), 16))).decode()

    async def request():
        tag, length = struct.unpack("<4sI", await reader.readexactly(8))
        if tag == b"DONE":
            return tag, b""
        return tag, await reader.readexactly(length)

    def meta(path):
        if not path.exists():
            return bytes(12)
        return struct.pack("<III", path.stat().st_mode, path.stat().st_size, 1700000000)

    try:
        name = await service()
        if name == "host:devices-l":
            body = b"test123\tdevice model:Fixture transport_id:1\nlocked\tunauthorized\n"
            if (root / "dual").exists():
                body += b"other\tdevice model:Second transport_id:2\nlost\toffline\n"
            if (root / "allowed").exists():
                body = body.replace(b"unauthorized", b"device")
            writer.write(b"OKAY%04x" % len(body) + body)
            return
        if name == "host:transport:other":
            assert (root / "dual").exists()
            root = root / "other"
        else:
            assert name == "host:transport:test123"
        writer.write(b"OKAY")
        name = await service()
        writer.write(b"OKAY")
        if name.startswith("shell:"):
            # Parse the fixture's filenames only. Never invoke a shell.
            args = shlex.split(name[6:])
            if args[:4] == ["pm", "install", "-r", "-t"]:
                assert len(args) == 5 and args[4].startswith("/data/local/tmp/fileman-")
                apk = inside(root, args[4])
                with apk.open("rb") as source:
                    payload = source.read(64)
                with (root / "installed").open("ab") as log:
                    log.write(payload + b"\n")
                if payload == b"waiting":
                    (root / "pm-started").touch()
                    await asyncio.sleep(0.35)
                if payload == b"broken":
                    writer.write(b"Failure [INSTALL_FAILED_INVALID_APK: broken fixture]\n")
                elif payload == b"once" and not (root / "retried").exists():
                    (root / "retried").touch()
                    writer.write(b"Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]\n")
                else:
                    writer.write(b"Success\r\n")
                return
            if args[0] == "cp":
                assert args[1].startswith("/sdcard/") and args[2].startswith("/data/local/tmp/fileman-")
                with inside(root, args[1]).open("rb") as src, inside(root, args[2]).open("xb") as dst:
                    dst.write(src.read())
            elif args[:2] == ["rm", "-f"]:
                assert args[2].startswith("/data/local/tmp/fileman-")
                inside(root, args[2]).unlink(missing_ok=True)
            elif "mv" in args:
                idx = args.index("mv")
                src, dest = [inside(root, value) for value in args[idx + 2:idx + 4]]
                assert not dest.exists()
                if (dest.name == "rollback.txt" and src.name.startswith(".fileman-")
                        and not src.name.startswith(".fileman-backup-") and (root / "fail-publish").exists()):
                    (root / "fail-publish").unlink()
                    writer.write(b"fixture publication failure")
                    return
                src.rename(dest)
            elif args[0] == "mkdir":
                inside(root, args[1]).mkdir()
            elif args[0] == "rm":
                inside(root, args[1]).unlink()
            elif args[0] == "rmdir":
                inside(root, args[1]).rmdir()
            else:
                assert args[0] == "[" and inside(root, args[2]).is_dir()
            writer.write(b"FILEMAN_OK")
            return
        assert name == "sync:"
        tag, raw = await request()
        path = inside(root, (raw.rsplit(b",", 1)[0] if tag == b"SEND" else raw).decode())
        if tag == b"STAT":
            writer.write(b"STAT" + meta(path))
        elif tag == b"LIST":
            for child in path.iterdir():
                leaf = child.name.encode()
                writer.write(b"DENT" + meta(child) + struct.pack("<I", len(leaf)) + leaf)
            writer.write(b"DONE" + bytes(16))
        elif tag == b"RECV":
            with path.open("rb") as src:
                while chunk := src.read(65536):
                    writer.write(b"DATA" + struct.pack("<I", len(chunk)) + chunk)
                    try:
                        await writer.drain()
                    except (ConnectionResetError, BrokenPipeError):
                        # Prefix filtering and cancellation stop an ADB RECV early.
                        return
            writer.write(b"DONE" + bytes(4))
        elif tag == b"SEND":
            assert raw.endswith(b",33188")
            with path.open("xb") as dst:
                while True:
                    try:
                        msg, chunk = await request()
                    except (asyncio.IncompleteReadError, ConnectionResetError):
                        return
                    if msg == b"QUIT":
                        return
                    if msg == b"DONE":
                        break
                    assert msg == b"DATA"
                    dst.write(chunk)
                    if path.name.startswith("fileman-") and len(chunk) > 1024:
                        await asyncio.sleep(0.006)
            writer.write(b"OKAY" + bytes(4))
        else:
            raise ValueError(tag)
    finally:
        writer.close()


@contextmanager
def samba(root):
    binary = os.environ.get("FILEMAN_TEST_SMBD")
    if not binary:
        yield {}
        return
    user = pwd.getpwuid(os.getuid()).pw_name
    with socket.socket() as probe:
        probe.bind((LOCAL, 0))
        port = probe.getsockname()[1]
    work = root / "samba"
    work.mkdir(mode=0o700)
    (work / "share").mkdir()
    # Samba checks guest access against the share mode. Its parent stays
    # private (0700) and the listener is bound exclusively to loopback.
    (work / "share").chmod(0o777)
    config = work / "smb.conf"
    config.write_text(f"""[global]
    interfaces = {LOCAL}
    bind interfaces only = yes
    smb ports = {port}
    disable netbios = yes
    server min protocol = SMB2
    server role = standalone server
    passdb backend = tdbsam:{work}/users.tdb
    private dir = {work}
    pid directory = {work}
    lock directory = {work}
    state directory = {work}
    cache directory = {work}
    ncalrpc dir = {work}/ncalrpc
    log file = {work}/server.log
    load printers = no
    printing = bsd
    printcap name = /dev/null
    usershare max shares = 0
    map to guest = Bad User
    guest account = {user}
[fixture]
    path = {work}/share
    guest ok = yes
    read only = no
    store dos attributes = no
    ea support = no
    map archive = no
    map system = no
    map hidden = no
""")
    # A private test-only credential database. No system account changes.
    pdbedit = Path(binary).parent.parent / "bin/pdbedit"
    subprocess.run([pdbedit, "-s", config, "-a", "-t", "-u", user],
                   input=(SECRET + "\n").encode() * 2, check=True, stdout=subprocess.DEVNULL)
    with (work / "stdout").open("wb") as log:
        process = subprocess.Popen([binary, "-F", "--no-process-group", "-s", config],
                                   cwd=work, start_new_session=True, stdout=log, stderr=log)
    try:
        for _ in range(100):
            if process.poll() is not None:
                break
            try:
                with socket.create_connection((LOCAL, port), timeout=0.3):
                    break
            except OSError:
                time.sleep(0.05)
        else:
            raise TimeoutError("SMB loopback")
        if process.poll() is not None:
            for file in [work / "stdout", work / "server.log"]:
                if file.exists():
                    print(file.read_text(errors="replace")[-1000:])
            raise RuntimeError("Samba failed to start")
        env = {"FILEMAN_TEST_SMB": str(port), "FILEMAN_TEST_SMB_USER": user}
        if not sys.argv[1:]:
            lib = Path("apps/macos/DerivedData/smb-deps/universal/lib/libsmb2.7.dylib").resolve(strict=True)
            env["FILEMAN_TEST_SMB_LIB"] = str(lib)
        yield env
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()


async def run(root, smb_env):
    for name in ("dav", "open", "sftp/home", "android/sdcard", "android/data/local/tmp", "android/other/data/local/tmp"):
        (root / name).mkdir(parents=True)
    packages = root / "open/.packages"
    packages.mkdir()
    with zipfile.ZipFile(packages / "preview.apk", "w") as archive:
        archive.writestr("AndroidManifest.xml", b"fixture")
    if sys.argv[1:]:
        folders = ["sftp/home"] + (["samba/share"] if smb_env else [])
        for folder in folders:
            dest = root / folder / ".packages"
            dest.mkdir(mode=0o755)
            (dest / "preview.apk").write_bytes((packages / "preview.apk").read_bytes())
    for name in ("short.bin", "slow.bin"):
        (root / "dav" / name).write_bytes(bytes(4 * 1024 * 1024))
    large = os.environ.get("FILEMAN_LARGE_TRANSFER") == "1"
    source = root / "open/.seed/.large.bin"
    if large:
        source.parent.mkdir()
        block = os.urandom(1024 * 1024 - 4)
        with source.open("xb") as output:
            for index in range(1024):
                output.write(struct.pack("<I", index))
                output.write(block)
        if smb_env:
            seed = root / "samba/share/.seed"
            seed.mkdir()
            os.link(source, seed / source.name)
    dav = ThreadingHTTPServer((LOCAL, 0), DAV)
    dav.root = root
    Thread(target=dav.serve_forever, daemon=True).start()
    key = asyncssh.generate_private_key("ssh-ed25519")
    user = asyncssh.generate_private_key("ssh-ed25519")
    SSH.user_key = user.convert_to_public()
    key_file = root / "identity"
    user.write_private_key(key_file)
    ssh = await asyncssh.create_server(
        SSH, LOCAL, 0, server_host_keys=[key],
        sftp_factory=lambda chan: asyncssh.SFTPServer(chan, chroot=str(root / "sftp")),
    )
    adb = await asyncio.start_server(lambda r, w: android(r, w, root / "android"), LOCAL, 0)
    try:
        command = sys.argv[1:] or ["swift", "test", "--package-path", "apps/macos/Packages/FilemanCoreFFI"]
        env = dict(os.environ, FILEMAN_TEST_APK_ROOT=str(root / "android"), FILEMAN_TEST_DAV=f"http://{LOCAL}:{dav.server_port}",
                   FILEMAN_TEST_SFTP=str(ssh.get_port()), FILEMAN_TEST_HOST_KEY=key.get_fingerprint(),
                   FILEMAN_TEST_IDENTITY=str(key_file), FILEMAN_TEST_ADB=str(adb.sockets[0].getsockname()[1]))
        if not sys.argv[1:]:
            afc = root / "afc"
            (afc / "media/DCIM").mkdir(parents=True)
            (afc / "media/DCIM/photo.heic").write_bytes(b"camera")
            (afc / "media/alias").symlink_to("DCIM")
            dylib = afc / "libimobiledevice-1.0.6.dylib"
            subprocess.run(["xcrun", "clang", "-dynamiclib", "-Wall", "-Werror",
                            "-I/opt/homebrew/include", "-I/usr/local/include",
                            "scripts/fixture-afc.c", "-o", str(dylib)], check=True)
            (afc / "libusbmuxd-2.0.7.dylib").symlink_to(dylib.name)
            env["FILEMAN_TEST_AFC"] = str(afc)
            env["FILEMAN_TEST_AFC_LIB"] = str(dylib)
            phone = root / "ohos/storage/media/100/local/files"
            phone.mkdir(parents=True)
            for name in ("short.bin", "wait.bin"):
                (phone / name).write_bytes(b"test-data")
            many = phone / "many"
            many.mkdir()
            for i in range(81):
                (many / f"{i:03} ' | $test ; .txt").touch()
            fixture = Path(__file__).with_name("fixture-hdc.py").read_text()
            for variable, name in [("FILEMAN_TEST_HDC", "hdc"), ("FILEMAN_TEST_ADB_CLIENT", "adb")]:
                client = root / name
                client.write_text(f"#!{sys.executable}\n" + fixture)
                client.chmod(0o700)
                env[variable] = str(client)
            env["FILEMAN_TEST_7ZZ"] = str(Path("apps/macos/DerivedData/sevenzip-deps/7zz").resolve(strict=True))
        if sys.argv[1:]:
            hap = root / "fixture.hap"
            with zipfile.ZipFile(hap, "w") as bundle:
                bundle.writestr("module.json", '{"module":{"name":"entry"}}')
                bundle.writestr("resources/label.txt", "fixture")
            env["FILEMAN_TEST_HAP"] = str(hap)
            repo = root / "columns"
            repo.mkdir()
            def fixture_git(*args):
                subprocess.run(["/usr/bin/git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture",
                                "-c", "user.email=test@example.invalid", *args], check=True, cwd=repo,
                               env={"PATH": "/usr/bin:/bin", "HOME": str(root), "GIT_CONFIG_NOSYSTEM": "1"})
            fixture_git("init", "-q", "-b", "main")
            (repo / "clean.txt").write_text("same")
            (repo / "modified.txt").write_text("before")
            fixture_git("add", "--", "clean.txt", "modified.txt")
            fixture_git("commit", "-qm", "fixture")
            (repo / "modified.txt").write_text("after")
            (repo / "new.txt").write_text("new")
            env["FILEMAN_TEST_GIT_REPO"] = str(repo)
        env.update(smb_env)
        process = await asyncio.create_subprocess_exec(*command, env=env)
        try:
            code = await asyncio.wait_for(process.wait(), timeout=160)
            if large and code == 0:
                if not filecmp.cmp(source, root / "open/.large.bin", shallow=False):
                    raise ValueError("Round-trip payload mismatch")
                print("FILEMAN_1GIB_MATCH")
                if smb_env:
                    if not filecmp.cmp(source, root / "samba/share/.large.bin", shallow=False):
                        raise ValueError("SMB round-trip payload mismatch")
                    print("FILEMAN_SMB_1GIB_MATCH")
            return code
        finally:
            if process.returncode is None:
                process.kill()
                await process.wait()
    finally:
        dav.shutdown()
        dav.server_close()
        adb.close()
        ssh.close()
        await ssh.wait_closed()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="fileman-loopback-") as tmp:
        root = Path(tmp).resolve()
        with samba(root) as smb_env:
            sys.exit(asyncio.run(run(root, smb_env)))
