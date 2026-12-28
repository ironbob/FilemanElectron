"""Exercise the Swift/Rust queue with synthetic fixtures. System tools are test-only."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def prepare(folder):
    def make(*args):
        subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", *args], cwd=folder, check=True)

    make("-f", "lavfi", "-i", "testsrc2=size=160x90:rate=12", "-f", "lavfi", "-i", "anullsrc",
         "-t", "0.5", "-c:v", "libx265", "-x265-params", "log-level=error:pools=2", "-tag:v", "hvc1",
         "-c:a", "aac", "base.mov")
    make("-display_rotation:v:0", "90", "-i", "base.mov", "-map", "0", "-c", "copy",
         "-metadata", "creation_time=2024-01-02T03:04:05Z", "portrait.mov")
    make("-f", "lavfi", "-i", "color=blue:size=2048x1152:rate=30", "-t", "0.2",
         "-c:v", "libx264", "-preset", "ultrafast", "wide.mov")
    make("-stream_loop", "299", "-i", "wide.mov", "-c", "copy", "long.mov")


def inspect(path):
    return json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", path
    ]))


def check(folder):
    copies = list((folder / "copies").glob("*.mp4"))
    assert len(copies) == 20
    for path in copies:
        media = inspect(path)
        video, audio = media["streams"]
        assert (video["codec_name"], audio["codec_name"], video["pix_fmt"]) == ("h264", "aac", "yuv420p")
        assert (video["width"], video["height"]) == (160, 90)
        assert media["format"]["tags"]["creation_time"].startswith("2024-01-02T03:04:05")
        assert any(side.get("rotation") == 90 for side in video["side_data_list"])
        data = path.read_bytes()
        assert data.index(b"moov") < data.index(b"mdat")
    for name, size in [("720p", (1280, 720)), ("1080p", (1920, 1080)), ("keep", (2048, 1152))]:
        video, = inspect(folder / f"wide-{name}.mp4")["streams"]
        assert (video["width"], video["height"]) == size
    print("FILEMAN_VIDEO_PROBE_PASS 20 HEVC→H.264 AAC rotation creation_time faststart resolution silent")


if __name__ == "__main__":
    command = ["swift", "test", "--package-path", "apps/macos/Packages/FilemanCoreFFI"]
    if not all(shutil.which(tool) for tool in ("ffmpeg", "ffprobe")):
        print("Install ffmpeg + ffprobe for additional video integration checks.")
        subprocess.run(command, check=True)
    else:
        with tempfile.TemporaryDirectory(prefix="Fileman Video ") as tmp:
            folder = Path(tmp)
            prepare(folder)
            subprocess.run(command, check=True, env=dict(os.environ, FILEMAN_VIDEO_FIXTURES=tmp))
            check(folder)
