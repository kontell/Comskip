#!/bin/sh
# Builds a static Comskip for Linux and checks it, inside an Alpine container:
#
#   docker run --rm -v "$PWD:/w" -w /w alpine:3.22 sh .github/release/build.sh
#
# Leaves the binary in out/comskip, the libraries it was linked with in deps/ (kept between
# runs by the workflow's cache: they are rebuilt only when deps/ lacks them), and what the
# checks produced in check/. FFmpeg is built with only what Comskip needs to read TV
# recordings and common video files; argtable2 comes from Debian's copy of its 2.13 source.
set -eu

FFMPEG_VERSION=7.1.6
FFMPEG_SHA256=d1406dea139dba8b99409d78222272fe25fe30cc5dad7e11c70874f45e4ed17f
ARGTABLE_VERSION=13
ARGTABLE_SHA256=8f77e8a7ced5301af6e22f47302fdbc3b1ff41f2b83c43c77ae5ca041771ddbf

w=$(pwd)
deps="$w/deps"
jobs=$(nproc)

apk add --no-cache build-base autoconf automake libtool pkgconf nasm curl xz tar file \
    linux-headers ffmpeg >/dev/null

fetch() { # url sha256 file
    curl -fsSL --retry 3 -o "$3" "$1"
    echo "$2  $3" | sha256sum -c -
}

if [ ! -f "$deps/ffmpeg/lib/libavformat.a" ]; then
    rm -rf "$deps/ffmpeg" /tmp/ffmpeg && mkdir -p /tmp/ffmpeg
    fetch "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA256" /tmp/ffmpeg.tar.xz
    tar -xJf /tmp/ffmpeg.tar.xz -C /tmp/ffmpeg --strip-components=1
    cd /tmp/ffmpeg
    ./configure --prefix="$deps/ffmpeg" --enable-static --disable-shared --enable-pic \
        --disable-programs --disable-doc --disable-network --disable-autodetect \
        --disable-everything --enable-pthreads \
        --enable-protocol=file,pipe \
        --enable-demuxer=mpegts,mpegps,mpegvideo,matroska,mov,h264,hevc,wtv,flv,avi \
        --enable-decoder=mpeg2video,mpeg1video,h264,hevc,vc1,mpeg4,ac3,eac3,aac,aac_latm,mp2,mp3 \
        --enable-parser=mpegvideo,h264,hevc,vc1,mpeg4video,ac3,aac,aac_latm,mpegaudio \
        --enable-swscale --enable-swresample
    make -j"$jobs"
    make install
    cd "$w"
fi

if [ ! -f "$deps/argtable2/lib/libargtable2.a" ]; then
    rm -rf "$deps/argtable2" /tmp/argtable2 && mkdir -p /tmp/argtable2
    fetch "https://deb.debian.org/debian/pool/main/a/argtable2/argtable2_$ARGTABLE_VERSION.orig.tar.gz" \
        "$ARGTABLE_SHA256" /tmp/argtable2.tar.gz
    tar -xzf /tmp/argtable2.tar.gz -C /tmp/argtable2 --strip-components=1
    cd /tmp/argtable2
    # Its config.guess predates arm64.
    cp /usr/share/automake-*/config.guess /usr/share/automake-*/config.sub .
    # It predates C99's ban on implicit declarations, which GCC 14 enforces.
    CFLAGS="-O2 -std=gnu89" ./configure --prefix="$deps/argtable2" --enable-static --disable-shared
    make -j"$jobs"
    make install
    cd "$w"
fi

# Build from a copy, so the checkout keeps nothing autogen and configure write.
rm -rf /tmp/comskip && mkdir -p /tmp/comskip
tar --exclude=./deps --exclude=./out --exclude=./check --exclude=./.git -cf - . | tar -xf - -C /tmp/comskip
cd /tmp/comskip
./autogen.sh >/dev/null
PKG_CONFIG_PATH="$deps/ffmpeg/lib/pkgconfig:$deps/argtable2/lib/pkgconfig" \
    ./configure --enable-static --disable-gui
make -j"$jobs"
strip comskip
mkdir -p "$w/out"
cp comskip "$w/out/comskip"
cd "$w"

# Checks. Comskip exits 1 when it finds no commercials, so success is the files it writes.
rm -rf check && mkdir -p check/final check/live/out
file out/comskip | tee check/file.txt | grep -q 'statically linked'
(out/comskip 2>&1 || true) | head -1 | tee check/version.txt | grep -q '^Comskip 0\.'

ffmpeg -v error -f lavfi -i testsrc2=size=720x576:rate=25:duration=120 \
    -f lavfi -i sine=frequency=1000:duration=120 \
    -c:v mpeg2video -b:v 4M -c:a mp2 -f mpegts check/sample.ts

printf 'output_edl=1\noutput_default=0\nlive_tv=0\n' > check/final.ini
out/comskip --ini=check/final.ini --output=check/final check/sample.ts > check/final.out 2>&1 || true
test -f check/final/sample.edl

# Live: the sample grows a megabyte at a time while Comskip reads it, analysing every 10 s
# of content and waiting at the end of the file rather than reopening it.
printf 'output_edl=1\noutput_default=0\nlive_tv=1\nlive_tv_retries=3\nlive_tv_follow=1\nlive_master_interval=10\n' > check/live.ini
: > check/live/sample.ts
size=$(stat -c %s check/sample.ts)
(
    off=0
    while [ "$off" -lt "$size" ]; do
        dd if=check/sample.ts of=check/live/sample.ts bs=1M skip=$((off / 1048576)) \
            seek=$((off / 1048576)) count=1 conv=notrunc status=none
        off=$((off + 1048576))
        sleep 0.2
    done
) &
grower=$!
sleep 1
out/comskip --ini=check/live.ini --output=check/live/out check/live/sample.ts > check/live.out 2>&1 || true
wait "$grower"
ls -l check/live/out | tee check/live-files.txt
test -f check/live/out/sample.edl
test -f check/live/out/sample.master.edl
test -f check/live/out/sample.master.status
echo "checks passed: $(cat check/version.txt)"
