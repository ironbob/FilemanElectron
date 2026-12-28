#!/usr/bin/env python3
"""Stage self-contained AFC libraries from one or two local Homebrew prefixes.

The app must never depend on a developer's absolute Homebrew paths. Resolve
and rewrite the transitive closure before signing, then check the ABI without
enumerating devices or accessing pairing records.
"""
import ctypes
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile

NATIVE = Path(__file__).resolve().parents[1]
CACHE = NATIVE / "apps/macos/DerivedData/ios-deps"
LIB = "libimobiledevice-1.0.6.dylib"
MUX = "libusbmuxd-2.0.7.dylib"
SYMBOLS = """
idevice_get_device_list idevice_device_list_free idevice_new idevice_free
lockdownd_client_new lockdownd_client_new_with_handshake lockdownd_client_free
lockdownd_pair lockdownd_validate_pair afc_client_start_service afc_client_free
afc_read_directory afc_get_file_info afc_dictionary_free afc_file_open
afc_file_close afc_file_read afc_file_write afc_make_directory afc_rename_path
afc_remove_path
""".split()


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def dependencies(path):
    for line in output("otool", "-L", path).splitlines()[1:]:
        name = line.strip().split(" (compatibility version", 1)[0]
        if not name.startswith(("/usr/lib/", "/System/Library/")):
            yield name


def stage(prefix, dest):
    dest.mkdir()
    pending = [prefix / "opt/libimobiledevice/lib" / LIB]
    origins = {}
    packages = set()
    while pending:
        source = pending.pop()
        if source.name in origins:
            if origins[source.name] != source.resolve():
                raise RuntimeError(f"Conflicting versions of {source.name}")
            continue
        package = source.relative_to(prefix / "opt").parts[0]
        packages.add(package)
        origins[source.name] = source.resolve(strict=True)
        target = dest / source.name
        shutil.copyfile(source, target)
        # The original Mach-O signature cannot survive a load-command change.
        if subprocess.run(["codesign", "-d", target], capture_output=True).returncode == 0:
            subprocess.run(["codesign", "--remove-signature", target], check=True)
        changes = ["-id", "@loader_path/" + target.name]
        for dependency in dependencies(source):
            dep = Path(dependency)
            if dep.name == target.name:
                continue
            pending.append(dep)
            changes += ["-change", dependency, "@loader_path/" + dep.name]
        subprocess.run(["install_name_tool", *changes, target], check=True)
    if MUX not in origins:
        raise RuntimeError("Missing usbmuxd ABI")
    for target in dest.iterdir():
        for dep in dependencies(target):
            if dep != "@loader_path/" + Path(dep).name or Path(dep).name not in origins:
                raise RuntimeError(f"Unresolved dependency in {target.name}: {dep}")
    return packages


def main():
    prefixes = [Path(s) for s in os.getenv("FILEMAN_IOS_PREFIXES", "/opt/homebrew:/usr/local").split(":") if s]
    prefixes = [p for p in prefixes if (p / "opt/libimobiledevice/lib" / LIB).is_file()]
    if not prefixes:
        raise SystemExit("Install libimobiledevice 1.3 with Homebrew or set FILEMAN_IOS_PREFIXES")
    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as temp:
        builds = []
        package_set = set()
        for i, prefix in enumerate(prefixes):
            folder = Path(temp) / str(i)
            packages = stage(prefix, folder)
            if builds and (package_set != packages or {p.name for p in builds[0].iterdir()} != {p.name for p in folder.iterdir()}):
                raise RuntimeError("Both architectures must provide the same iOS dependency versions")
            package_set = packages
            builds.append(folder)
        ready = Path(temp) / "ready"
        ready.mkdir()
        for lib in builds[0].iterdir():
            path = ready / lib.name
            if len(builds) > 1:
                subprocess.run(["lipo", "-create", *[b / lib.name for b in builds], "-output", path], check=True)
            else:
                shutil.copyfile(lib, path)
            subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", path], check=True)
            subprocess.run(["codesign", "--verify", "--strict", path], check=True)
            if platform.machine() not in output("lipo", "-archs", path).split():
                raise RuntimeError(f"Missing host slice in {lib.name}")
        licenses = ready / "Licenses"
        licenses.mkdir()
        for package in package_set:
            source = prefixes[0] / "opt" / package
            files = [source / name for name in ("COPYING", "COPYING.LESSER", "LICENSE.txt") if (source / name).is_file()]
            if not files:
                raise RuntimeError(f"License missing for {package}")
            for path in files:
                shutil.copyfile(path, licenses / (package + "-" + path.name))
        library = ctypes.CDLL(str(ready / LIB))
        for symbol in SYMBOLS:
            getattr(library, symbol)
        getattr(ctypes.CDLL(str(ready / MUX)), "usbmuxd_read_pair_record")
        target = CACHE / "staged"
        if target.exists():
            target.rename(Path(temp) / "previous")
        ready.rename(target)
        print(f"FILEMAN_AFC_ABI_PASS {output('lipo', '-archs', target / LIB)} libraries={len(list(target.glob('*.dylib')))} symbols={len(SYMBOLS) + 1}")


if __name__ == "__main__":
    main()
