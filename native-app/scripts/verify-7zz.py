#!/usr/bin/env python3
"""Exercise the local 7zz helper with test data, without touching user archives."""
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile


def verify(tool):
    with tempfile.TemporaryDirectory(prefix="fileman-7zz-") as temp:
        root = Path(temp)
        key = (secrets.token_hex(16) + "\n").encode()
        name = "目录/[1] ' 中文.bin"
        content = secrets.token_bytes(1024 * 1024 + 13)
        (root / "目录/空目录").mkdir(parents=True)
        (root / name).write_bytes(content)
        (root / "目录/空文件").touch()

        def run(args, stdin):
            result = subprocess.run([tool, *args], cwd=root, input=stdin, capture_output=True, timeout=30)
            if result.returncode or key.strip() in result.stdout + result.stderr:
                raise RuntimeError(f"7zz {args[0]} failed or echoed the test credential")
            return result.stdout

        for encrypted in (False, True):
            archive = "private.7z" if encrypted else "public.7z"
            options = ["-p", "-mhe=on"] if encrypted else []
            # With -p on creation the CLI prompts twice. On read, let the
            # archive trigger the prompt, so the password stays off argv.
            password = key if encrypted else b""
            run(["a", "-t7z", "-spd", *options, "--", archive, "目录"], password * 2)
            listing = run(["l", "-slt", "-ba", "-sccUTF-8", "--", archive], password).decode()
            for entry in [name, "目录/空目录", "目录/空文件"]:
                if f"Path = {entry}" not in listing.splitlines():
                    raise RuntimeError("Missing entry")
            if ("Encrypted = +" in listing) != encrypted:
                raise RuntimeError("Unexpected encryption state")
            output = run(["x", "-so", "-spd", "-bd", "--", archive, name], password)
            if output != content:
                raise RuntimeError("7zz extracted bytes did not match")
        print("FILEMAN_7ZZ_HELPER_PASS create list stdout encrypted-headers unicode empty")


if __name__ == "__main__":
    helper = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "apps/macos/DerivedData/sevenzip-deps/7zz"
    verify(helper.resolve(strict=True))
