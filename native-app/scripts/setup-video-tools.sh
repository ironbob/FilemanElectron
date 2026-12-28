#!/usr/bin/env bash
# Build the offline MP4 helper. The two original source archives, this script
# and both licenses accompany the executable in Resources/VideoTools.
set -euo pipefail
export LC_ALL=C MACOSX_DEPLOYMENT_TARGET=26.0
unset CFLAGS CPPFLAGS LDFLAGS PKG_CONFIG_PATH CPATH LIBRARY_PATH
here="$(cd "$(dirname "$0")" && pwd)"
dir="$here/../apps/macos/DerivedData/video-deps"
if [[ -f "$here/ffmpeg-9.0.2.tar.xz" ]]; then
  dir="$PWD/fileman-video-build"
fi
mkdir -p "$dir"
cd "$dir"
dir="$PWD"
rev=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
ff=ffmpeg-9.0.2.tar.xz
x=x264-$rev.tar.gz
fetch_source() {
  local url="$1" name="$2" digest="$3"
  if [[ ! -f "$name" ]]; then
    if [[ -f "$here/$name" ]]; then cp "$here/$name" "$name.tmp"
    else curl --retry 3 -fLsS "$url" -o "$name.tmp"; fi
    echo "$digest  $name.tmp" | shasum -a 256 -c -
    mv "$name.tmp" "$name"
  fi
  echo "$digest  $name" | shasum -a 256 -c -
}
fetch_source "https://ffmpeg.org/releases/$ff" "$ff" 8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e
fetch_source "https://code.videolan.org/videolan/x264/-/archive/$rev/$x" "$x" cd71a7515b0e9a012e1ac9b1f8415bebcaf6fc97d4db32286642ac4c0fbe24f9
key="$(shasum -a 256 "$here/setup-video-tools.sh" | cut -d' ' -f1)"
if [[ -x ffmpeg && -s VideoTools/README.txt && -f ready && "$(cat ready)" == "$key" ]] && shasum -a 256 -c ffmpeg.sha256; then
  lipo ffmpeg -verify_arch arm64 x86_64
  exit 0
fi
for tool in pkg-config nasm clang; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
jobs="${FILEMAN_VIDEO_JOBS:-6}"
for arch in arm64 x86_64; do
  build="$dir/$arch"
  prefix="$build/local"
  mkdir -p "$build"
  cd "$build"
  cpu="$arch"
  if [[ "$arch" == arm64 ]]; then cpu=aarch64; fi
  export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
  if [[ ! -f local/lib/libx264.a || "$here/setup-video-tools.sh" -nt local/lib/libx264.a ]]; then
    tar -xzf "$dir/$x"
    (
      cd "x264-$rev" &&
      CC="clang -arch $arch" ./configure --prefix="$prefix" --host="$cpu-apple-darwin" \
        --enable-static --enable-pic --disable-cli --disable-opencl --disable-avs --disable-lavf --disable-swscale &&
      make -j"$jobs" &&
      make install
    ) > x264.log 2>&1 || { tail -40 x264.log; exit 1; }
  fi
  tar -xf "$dir/$ff"
  (
    cd ffmpeg-9.0.2 &&
    ./configure --prefix="$prefix" --arch="$cpu" --target-os=darwin --enable-cross-compile \
      --cc="clang -arch $arch" --cxx="clang++ -arch $arch" --host-cc=clang --pkg-config=pkg-config \
      --pkg-config-flags=--static --enable-static --disable-shared --disable-autodetect \
      --disable-debug --disable-doc --disable-ffplay --disable-ffprobe --disable-network \
      --disable-avdevice --disable-everything --enable-gpl --enable-libx264 --enable-zlib --enable-bzlib \
      --enable-protocol=file,pipe --enable-parser=h264,hevc,av1,vp8,vp9,mpeg4video,mpegvideo,aac,mpegaudio,ac3,vorbis,opus,flac,dca \
      --enable-demuxer=mov,matroska,flv,avi,asf,rm,mpegps,mpegts,ogg,dv,mxf,roq,amv,m4v,h264,hevc,mpegvideo \
      --enable-decoder=h264,hevc,av1,vp8,vp9,vp6,vp6f,vp6a,mpeg1video,mpeg2video,mpeg4,prores,prores_raw,ffv1,mjpeg,mjpegb,png,qtrle,rawvideo,flv,h263,h263i,dvvideo,wmv1,wmv2,wmv3,vc1,msmpeg4v1,msmpeg4v2,msmpeg4v3,rv10,rv20,rv30,rv40,theora,amv,roq,dnxhd,cinepak \
      --enable-decoder=aac,aac_latm,mp3,mp3float,mp2,ac3,eac3,dca,vorbis,opus,alac,flac,wmav1,wmav2,wmapro,pcm_s16be,pcm_s16le,pcm_s24le,pcm_s24be,pcm_s32le,pcm_f32le,pcm_u8,pcm_mulaw,pcm_alaw,adpcm_ima_qt,adpcm_ima_wav,cook,roq_dpcm \
      --enable-encoder=libx264,aac --enable-muxer=mp4 --enable-bsf=aac_adtstoasc,extract_extradata \
      --enable-filter=scale,format,aresample,aformat,transpose,hflip,vflip,rotate,pad,crop,trim,atrim,null,anull &&
    make -j"$jobs" ffmpeg
  ) > ffmpeg.log 2>&1 || { tail -45 ffmpeg.log; exit 1; }
  lipo ffmpeg-9.0.2/ffmpeg -verify_arch "$arch"
done
cd "$dir"
lipo -create arm64/ffmpeg-9.0.2/ffmpeg x86_64/ffmpeg-9.0.2/ffmpeg -output ffmpeg
lipo ffmpeg -verify_arch arm64 x86_64
codesign --force --sign - --timestamp=none ffmpeg
if otool -arch all -L ffmpeg | grep -E '(/opt/|/usr/local/|@rpath|/Users/).*dylib'; then exit 1; fi
./ffmpeg -version > version.txt
if grep -q -- '--enable-nonfree' version.txt; then exit 1; fi
mkdir -p VideoTools
cp "$ff" "$x" "$here/setup-video-tools.sh" VideoTools/
cp arm64/ffmpeg-9.0.2/COPYING.GPLv2 VideoTools/COPYING.GPLv2
cp "arm64/x264-$rev/COPYING" VideoTools/COPYING.x264
cat >VideoTools/README.txt <<TEXT
Fileman MP4 helper: FFmpeg 9.0.2 and x264 $rev, GPL version 2 or later.
Unmodified source archives and their build script are in this directory.
Run bash /path/to/VideoTools/setup-video-tools.sh from a writable directory
on macOS with Xcode command line tools, nasm and pkg-config installed.
Sources:
https://ffmpeg.org/releases/$ff
https://code.videolan.org/videolan/x264/-/archive/$rev/$x
TEXT
shasum -a 256 ffmpeg > ffmpeg.sha256
echo "$key" > ready
