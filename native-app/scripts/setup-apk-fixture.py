"""Create a non-executable APK fixture using the local Android SDK, without ADB."""
import base64
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Library/Android/sdk")
tools = sorted(sdk.glob("build-tools/*/aapt"))
platforms = sorted(sdk.glob("platforms/android-*/android.jar"))
if not tools or not platforms:
    raise SystemExit("Android SDK unavailable")
out = Path("apps/macos/DerivedData/apk-fixtures").resolve()
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(dir=out) as tmp:
    root = Path(tmp)
    (root / "AndroidManifest.xml").write_text("""<manifest xmlns:android="http://schemas.android.com/apk/res/android"
        package="org.fileman.fixture" android:versionCode="29" android:versionName="3.4">
        <uses-sdk android:minSdkVersion="24" android:targetSdkVersion="34"/>
        <application android:hasCode="false" android:label="@string/title" android:icon="@mipmap/icon"/>
    </manifest>""")
    res = root / "res"
    for key, value in (("values", "Fixture"), ("values-zh-rCN", "安装包样本"), ("values-en", "Sample App")):
        (res / key).mkdir(parents=True)
        (res / key / "strings.xml").write_text(f'<resources><string name="title">{value}</string></resources>')
    (res / "mipmap-xhdpi").mkdir()
    (res / "mipmap-xhdpi/icon.png").write_bytes(base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
    apk = root / "sample.apk"
    subprocess.run([tools[-1], "package", "-f", "--no-crunch", "-M", "AndroidManifest.xml", "-S", "res",
                    "-I", platforms[-1], "-F", apk], cwd=root, check=True)
    (out / "small.apk").write_bytes(apk.read_bytes())
    with zipfile.ZipFile(apk, "a") as archive, archive.open("assets/padding", "w") as padding:
        for _ in range(100):
            padding.write(bytes(1024 * 1024))
    badging = subprocess.check_output([tools[-1], "dump", "badging", apk], text=True)
    for field in ["name='org.fileman.fixture'", "versionCode='29'", "versionName='3.4'", "sdkVersion:'24'",
                  "targetSdkVersion:'34'", "application-label-zh-CN:'安装包样本'", "application-label-en:'Sample App'"]:
        assert field in badging, (field, badging[:800])
    assert re.search(r"application-icon-320:'res/mipmap-xhdpi[^']*/icon.png'", badging)
    apk.replace(out / "sample.apk")
print(out / "sample.apk")
