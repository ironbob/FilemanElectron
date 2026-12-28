"""Test-only hdc/adb client. Interpret known commands without invoking a host shell."""
import os
from pathlib import Path
import shlex
import shutil
import sys
import time

base = Path(__file__).resolve().parent
storage = base / "ohos"
assert (storage / "storage").is_dir() and base.name.startswith("fileman-loopback-")


def local(path):
    assert path.startswith("/") and ".." not in Path(path).parts
    child = storage / path.lstrip("/")
    assert child.resolve().is_relative_to(storage)
    return child


def stat(path):
    item = local(path)
    data = item.lstat()
    kind = "symbolic link" if item.is_symlink() else "directory" if item.is_dir() else "regular file"
    return f"{path}|{kind}|{data.st_size}|{int(data.st_mtime)}|{data.st_mode & 0o7777:o}\r\n"


def shell(script):
    suffix = r'''; printf '\n__FM_OHOS_EXIT__%d' "$?"'''
    assert script.endswith(suffix)
    lexer = shlex.shlex(script.removesuffix(suffix), posix=True, punctuation_chars=";")
    lexer.whitespace_split = True
    lexer.commenters = ""
    args = list(lexer)
    if args[:3] == ["stat", "-c", "%n|%F|%s|%Y|%a"]:
        assert 0 < len(args[3:]) <= 64
        return "".join(stat(arg) for arg in args[3:])
    assert args[0].startswith("p=/")
    path = args[0][2:]
    item = local(path)
    args = args[args.index("done") + 8:]
    if "bm" in args:
        assert args == ["[", "!", "-L", path, "]", "&&", "[", "-f", path, "]", "&&", "bm", "install", "-p", path, "-r"]
        assert item.is_file() and not item.is_symlink()
        with (base / "hap-installed").open("a") as log:
            log.write("remote " + item.read_text() + "\n")
        return "install bundle successfully."
    if args[0] == "if":
        assert args[3] == path and args[args.index("stat") + 3] == path
        return stat(path) if item.exists() else "MISSING"
    if "ls" in args:
        assert args[-3:] == ["ls", "-1A", path]
        return "".join(entry.name + "\r\n" for entry in sorted(item.iterdir()))
    if "mv" in args:
        index = args.index("mv")
        assert args[index + 1:index + 3] == ["-n", path]
        destination = local(args[index + 3])
        if destination.exists():
            raise FileExistsError()
        item.rename(destination)
    elif args == ["mkdir", path]:
        item.mkdir()
    elif args == ["rmdir", path]:
        item.rmdir()
    elif args == ["rm", path]:
        item.unlink()
    else:
        raise AssertionError(args)
    return ""


def transfer(action, src, dst):
    if action == "recv":
        source, target = local(src), Path(dst)
        assert target.name == "recv" and not target.exists()
        if source.name == "wait.bin":
            (base / "waiting").write_text(str(target))
            time.sleep(12)
        if source.name == "short.bin":
            target.write_bytes(b"x")
        else:
            shutil.copyfile(source, target)
    else:
        assert action == "send"
        source, target = Path(src), local(dst)
        assert source.name == "send" and not target.exists()
        shutil.copyfile(source, target)
        if target.read_bytes() == b"hdc-failure":
            print("[Fail] invalid transfer")
            return
    print(f"FileTransfer finish, Size:{target.stat().st_size}, File count = 1, time:1ms rate:1kB/s")


args = sys.argv[1:]
if Path(__file__).name == "adb":
    assert args == ["-P", "5037", "start-server"]
    (base / "adb-start").touch()
elif args == ["list", "targets"]:
    print("[I] Device scan\r\nUSB-HDC\r\n127.0.0.1:7100\r\nUSB-HDC")
else:
    assert args[:2] == ["-t", "USB-HDC"]
    if args[2] == "install":
        assert len(args) == 5 and args[3] == "-r"
        package = Path(args[4])
        assert package.is_absolute() and package.suffix.lower() == ".hap" and not package.is_symlink()
        value = package.read_text()
        with (base / "hap-installed").open("a") as log:
            log.write("local " + value + "\n")
        if value == "once" and not (base / "hap-once").exists():
            (base / "hap-once").touch()
            print("error: failed to install bundle. code:9568322")
        elif value == "waiting":
            (base / "hap-waiting").touch()
            time.sleep(0.8)
            print("Success")
        else:
            print(f"[Info]App install path:{package}, msg:install bundle successfully.", file=sys.stderr)
    elif args[2] == "shell":
        try:
            content, status = shell(args[3]), 0
        except OSError as error:
            content, status = str(error), 1
        print(f"{content}\r\n__FM_OHOS_EXIT__{status}")
    else:
        assert args[2] == "file"
        transfer(*args[3:])
