#!/usr/bin/env bash
# Cross-compiles FFmpeg (audio-only, minimal) for Windows x86_64 (ucrt)
# on a Linux host (x86_64 or aarch64) using llvm-mingw, and packages the result as a zip.
#
# Usage: ./build.sh            (WORK_DIR=./work, OUT_DIR=./out; override via environment)
set -euo pipefail

# ---------------------------------------------------------------------------
# Pinned versions and checksums. To bump FFmpeg: change FFMPEG_VERSION and
# FFMPEG_SHA256 (see README.md for how to obtain the checksum).
# ---------------------------------------------------------------------------
FFMPEG_VERSION=9.1
FFMPEG_SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"

LLVM_MINGW_VERSION=20261202
LLVM_MINGW_SHA256_x86_64=a6e2251b0e80035795726afe6b8f5be7c095826ff28434188ce18c4b82f0802b
LLVM_MINGW_SHA256_aarch64=b2cf20bc5e8ca2a1c9a15b4d060ab8de51cde47df4c98dd3eb4e7fab755bf4b7

# Release date of FFmpeg 9.1 (2026-11-20 00:00 UTC); used for reproducible timestamps.
: "${SOURCE_DATE_EPOCH:=1795132800}"
export SOURCE_DATE_EPOCH

TARGET=x86_64-w64-mingw32

# Archive extraction tool. Normally GNU tar. (Under Docker Desktop's Rosetta emulation of linux/amd64 GNU tar
# fails with "Function not implemented"; there TAR=bsdtar from libarchive-tools works.)
TAR="${TAR:-tar}"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="$(mkdir -p "${WORK_DIR:-$SCRIPT_DIR/work}" && cd "${WORK_DIR:-$SCRIPT_DIR/work}" && pwd)"
OUT_DIR="$(mkdir -p "${OUT_DIR:-$SCRIPT_DIR/out}" && cd "${OUT_DIR:-$SCRIPT_DIR/out}" && pwd)"
CACHE_DIR="$WORK_DIR/downloads"      # kept between runs
TOOLCHAIN_DIR="$WORK_DIR/llvm-mingw" # kept between runs
SRC_DIR="$WORK_DIR/src"              # recreated every run
BUILD_DIR="$WORK_DIR/build"          # recreated every run
PREFIX="$WORK_DIR/prefix"            # recreated every run
PKG_NAME="ffmpeg-${FFMPEG_VERSION}-windows-x86_64" # the folder in the zip
STAGE_DIR="$WORK_DIR/stage/$PKG_NAME" # recreated every run
# The zip has a fixed name, without the version (the version is in the folder name and in BUILDINFO.txt), and it is the
# name of the CI artifact too: a consumer always gets ddb-ffmpeg-windows-latest.zip, however the artifact is downloaded
ZIP_NAME="ddb-ffmpeg-windows-latest.zip"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Host checks
# ---------------------------------------------------------------------------
check_tools() {
    local missing=()
    local t
    for t in curl tar xz make nasm zip gcc sha256sum; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done
    if ((${#missing[@]})); then
        die "missing host tools: ${missing[*]}
On Debian/Ubuntu install them with:
  sudo apt-get install -y curl ca-certificates xz-utils make nasm zip gcc libc6-dev"
    fi
}

case "$(uname -m)" in
    x86_64) HOST_ARCH=x86_64 ;;
    aarch64|arm64) HOST_ARCH=aarch64 ;;
    *) die "unsupported host architecture: $(uname -m) (need x86_64 or aarch64 Linux)" ;;
esac
[ "$(uname -s)" = Linux ] || die "this script must run on Linux"
check_tools

# ---------------------------------------------------------------------------
# Download with checksum verification
# ---------------------------------------------------------------------------
# fetch <url> <sha256> <file name in cache>
fetch() {
    local url=$1 sha=$2 name=$3
    local file="$CACHE_DIR/$name"
    mkdir -p "$CACHE_DIR"
    if [ ! -f "$file" ] || ! echo "$sha  $file" | sha256sum -c --status -; then
        log "Downloading $name"
        rm -f "$file"
        curl -fL --retry 3 --retry-delay 2 -sS -o "$file.part" "$url"
        mv "$file.part" "$file"
    fi
    if ! echo "$sha  $file" | sha256sum -c --status -; then
        local actual
        actual=$(sha256sum "$file" | cut -d' ' -f1)
        rm -f "$file"
        die "SHA-256 mismatch for $name: expected $sha, got $actual"
    fi
    echo "verified $name (sha256 $sha)"
}

# ---------------------------------------------------------------------------
# Toolchain
# ---------------------------------------------------------------------------
setup_toolchain() {
    local sha_var="LLVM_MINGW_SHA256_${HOST_ARCH}"
    local name="llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-${HOST_ARCH}"
    fetch "https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VERSION}/${name}.tar.xz" \
          "${!sha_var}" "$name.tar.xz"
    if [ ! -f "$TOOLCHAIN_DIR/.version" ] || [ "$(cat "$TOOLCHAIN_DIR/.version")" != "$name" ]; then
        log "Unpacking llvm-mingw"
        rm -rf "$TOOLCHAIN_DIR"
        mkdir -p "$TOOLCHAIN_DIR"
        "$TAR" -xf "$CACHE_DIR/$name.tar.xz" -C "$TOOLCHAIN_DIR" --strip-components=1
        echo "$name" > "$TOOLCHAIN_DIR/.version"
    fi
    export PATH="$TOOLCHAIN_DIR/bin:$PATH"
    command -v "$TARGET-clang" >/dev/null || die "$TARGET-clang not found in the toolchain"
}

# ---------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------
unpack_sources() {
    fetch "$FFMPEG_URL" "$FFMPEG_SHA256" "ffmpeg-${FFMPEG_VERSION}.tar.xz"
    rm -rf "$SRC_DIR" "$BUILD_DIR" "$PREFIX" "$WORK_DIR/stage"
    mkdir -p "$SRC_DIR" "$BUILD_DIR" "$PREFIX"
    "$TAR" -xf "$CACHE_DIR/ffmpeg-${FFMPEG_VERSION}.tar.xz" -C "$SRC_DIR"
}

# ---------------------------------------------------------------------------
# FFmpeg
# ---------------------------------------------------------------------------
# A minimal audio-only configuration (only avcodec, avformat and avutil), plus what cross-compiling for Windows needs.
# See README.md ("Configuration") for what the options are for.
FFMPEG_CONFIGURE_ARGS=(
    --enable-cross-compile --target-os=mingw32 --arch=x86_64
    "--cross-prefix=$TARGET-" "--cc=$TARGET-clang"
    --pkg-config=false
    --enable-gpl
    --disable-doc --disable-ffplay --disable-ffprobe --disable-avdevice --disable-ffmpeg
    --disable-swresample --disable-avfilter --disable-swscale
    --enable-network --disable-swscale-alpha --disable-vdpau --disable-videotoolbox
    --disable-dxva2 --enable-hwaccels
    --disable-encoders --disable-muxers --disable-indevs --disable-outdevs
    --disable-devices --disable-filters
    --disable-xlib --disable-libxcb --disable-libxcb-shm --disable-libxcb-xfixes --disable-libxcb-shape
    --disable-bsfs --disable-bzlib --disable-protocols --disable-libopus
    --disable-decoders --disable-demuxers --disable-parsers
    --enable-decoder=wmapro --enable-decoder=wmavoice --enable-decoder=flac
    --enable-parser=ac3 --enable-demuxer=ac3 --enable-decoder=ac3
    --enable-demuxer=eac3 --enable-decoder=eac3
    --enable-decoder=amrnb --enable-demuxer=asf --enable-demuxer=oma --enable-demuxer=amr
    --enable-demuxer=tak --enable-decoder=tak
    --enable-demuxer=hls --enable-demuxer=mpegts --enable-demuxer=flac
    --enable-decoder=dsd_lsbf --enable-decoder=dsd_lsbf_planar
    --enable-decoder=dsd_msbf --enable-decoder=dsd_msbf_planar
    --enable-demuxer=dsf --enable-demuxer=iff
    --disable-mmx
    --enable-protocol=file --enable-protocol=http --enable-protocol=https
    --enable-schannel
)

# Shared libraries only: DLLs plus the import libraries (lib*.dll.a, *.lib) to link against them.
build_ffmpeg() {
    local prefix=$PREFIX
    log "Building FFmpeg $FFMPEG_VERSION"
    mkdir -p "$BUILD_DIR/ffmpeg"
    (
        cd "$BUILD_DIR/ffmpeg"
        "$SRC_DIR/ffmpeg-$FFMPEG_VERSION/configure" \
            "${FFMPEG_CONFIGURE_ARGS[@]}" --enable-shared --disable-static \
            "--prefix=$prefix" \
            "--extra-cflags=-O2" \
            "--extra-ldflags=-static-libgcc -Wl,--no-insert-timestamp" \
            >configure.log 2>&1 || { tail -n 60 configure.log; die "ffmpeg configure failed (see $BUILD_DIR/ffmpeg/ffbuild/config.log)"; }
        make -j"$(nproc)" >make.log 2>&1 || { tail -n 60 make.log; die "ffmpeg make failed"; }
        make install >install.log 2>&1 || { tail -n 60 install.log; die "ffmpeg install failed"; }
    )
    rm -f "$prefix"/lib/*.la
}

# ---------------------------------------------------------------------------
# Verify DLL imports: only Windows system DLLs and our own DLLs are allowed.
# ---------------------------------------------------------------------------
ALLOWED_IMPORTS='^(api-ms-win-crt-[a-z0-9-]+\.dll|kernel32\.dll|ws2_32\.dll|bcrypt\.dll|secur32\.dll|crypt32\.dll|ncrypt\.dll|advapi32\.dll|user32\.dll|ole32\.dll|oleaut32\.dll|shell32\.dll|avcodec-[0-9]+\.dll|avformat-[0-9]+\.dll|avutil-[0-9]+\.dll)$'

pe_imports() { "$TARGET-objdump" -p "$1" | sed -n 's/^[[:space:]]*DLL Name: //p' | sort -f; }

check_pe_imports() {
    local f=$1 dll bad=0
    echo "imports of $(basename "$f"):"
    while read -r dll; do
        [ -n "$dll" ] || continue
        if printf '%s\n' "$dll" | tr 'A-Z' 'a-z' | grep -E "$ALLOWED_IMPORTS" >/dev/null; then
            echo "    $dll"
        else
            echo "    $dll   <-- NOT ALLOWED"
            bad=1
        fi
    done < <(pe_imports "$f")
    [ "$bad" = 0 ] || die "$(basename "$f") imports a DLL that is not a Windows system DLL"
}

verify_dlls() {
    log "Checking DLL imports"
    local f n=0
    for f in "$PREFIX"/bin/*.dll; do
        check_pe_imports "$f"
        n=$((n+1))
    done
    [ "$n" -eq 3 ] || die "expected exactly 3 DLLs (avcodec, avformat, avutil), found $n"
}

# ---------------------------------------------------------------------------
# Package
# ---------------------------------------------------------------------------
package() {
    log "Packaging"
    rm -rf "$STAGE_DIR"
    mkdir -p "$STAGE_DIR/bin" "$STAGE_DIR/lib" "$STAGE_DIR/licenses"
    cp -a "$PREFIX/include" "$STAGE_DIR/include"
    cp -a "$PREFIX"/bin/*.dll "$STAGE_DIR/bin/"
    cp -a "$PREFIX"/lib/*.dll.a "$STAGE_DIR/lib/"      # MinGW import libs
    cp -a "$PREFIX"/lib/*.def "$PREFIX"/bin/*.lib "$STAGE_DIR/lib/" # .def and MSVC import libs
    cp -a "$PREFIX/lib/pkgconfig" "$STAGE_DIR/lib/pkgconfig"

    # Relocatable .pc files: the prefix is relative to the .pc file (${pcfiledir} is supported
    # by pkgconf and pkg-config >= 0.29).
    local pc
    for pc in "$STAGE_DIR"/lib/pkgconfig/*.pc; do
        sed -i -e "s|^prefix=.*|prefix=\${pcfiledir}/../..|" \
               -e "s|^libdir=.*|libdir=\${prefix}/lib|" -e "s|^includedir=.*|includedir=\${prefix}/include|" "$pc"
    done

    "$TARGET-strip" --strip-unneeded "$STAGE_DIR"/bin/*.dll

    local ff="$SRC_DIR/ffmpeg-$FFMPEG_VERSION"
    cp "$ff"/COPYING.* "$ff/LICENSE.md" "$STAGE_DIR/licenses/"
    # License as determined by FFmpeg's configure (--enable-gpl without --enable-version3)
    local license
    license="$(sed -n 's/^#define FFMPEG_LICENSE "\(.*\)"$/\1/p' "$BUILD_DIR/ffmpeg/config.h")"
    [ "$license" = "GPL version 2 or later" ] || die "unexpected FFmpeg license reported by configure: '$license'"
    cat > "$STAGE_DIR/licenses/README.txt" <<EOF
This package is licensed under the GNU GPL version 2 or later (FFmpeg is configured with --enable-gpl, without
--enable-version3). License string reported by the libraries (avutil_license()): $license
  COPYING.GPLv2 (applies), COPYING.LGPLv2.1 (parts of the code), LICENSE.md : FFmpeg
  COPYING.GPLv3, COPYING.LGPLv3 : shipped because the FFmpeg source tree ships them ("or later" allows version 3)
The exact FFmpeg configure line is in ../BUILDINFO.txt. The FFmpeg source is the unmodified release
tarball listed in BUILDINFO.txt. The binaries also contain the statically linked mingw-w64 runtime and
compiler-rt from llvm-mingw (permissive licenses, see https://github.com/mstorsjo/llvm-mingw).
EOF

    {
        echo "FFmpeg version:        $FFMPEG_VERSION"
        echo "FFmpeg source sha256:  $FFMPEG_SHA256"
        echo "FFmpeg source url:     $FFMPEG_URL"
        echo "License:               $license (--enable-gpl, no --enable-version3)"
        echo "Target:                $TARGET (Windows x86_64, ucrt)"
        echo "Toolchain:             llvm-mingw $LLVM_MINGW_VERSION ucrt"
        echo "SOURCE_DATE_EPOCH:     $SOURCE_DATE_EPOCH"
        echo
        echo "FFmpeg configure line:"
        echo "./configure ${FFMPEG_CONFIGURE_ARGS[*]} --enable-shared --disable-static --prefix=<prefix> --extra-cflags=\"-O2\" --extra-ldflags=\"-static-libgcc -Wl,--no-insert-timestamp\""
    } > "$STAGE_DIR/BUILDINFO.txt"

    # Reproducible zip: fixed mtimes, sorted entries, no extra attributes.
    find "$STAGE_DIR" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
    rm -f "$ZIP_PATH"
    (
        cd "$(dirname "$STAGE_DIR")"
        find "$PKG_NAME" | LC_ALL=C sort | TZ=UTC zip -X -q -9 "$ZIP_PATH" -@
    )
}

# ---------------------------------------------------------------------------
# Smoke test: compile and link a tiny program against the import libraries in the package.
# ---------------------------------------------------------------------------
smoke_test() {
    log "Smoke test"
    local t="$WORK_DIR/smoke"
    rm -rf "$t"
    mkdir -p "$t"
    local src="$SCRIPT_DIR/test/ffmpeg_smoke.c"
    local z="$STAGE_DIR" # the staged package contents are identical to the zip
    # -lfoo resolves to lib/libfoo.dll.a; the DLLs go next to the exe
    "$TARGET-clang" -O1 -I"$z/include" "$src" -o "$t/ffmpeg_smoke.exe" -L"$z/lib" \
        -lavformat -lavcodec -lavutil
    cp "$z"/bin/*.dll "$t/"
    [ -s "$t/ffmpeg_smoke.exe" ] || die "smoke test: ffmpeg_smoke.exe not produced"
    "$TARGET-objdump" -p "$t/ffmpeg_smoke.exe" | grep 'file format coff-x86-64' >/dev/null || die "ffmpeg_smoke.exe is not a PE x86-64 file"
    check_pe_imports "$t/ffmpeg_smoke.exe"
    local dll
    for dll in avcodec avformat avutil; do
        pe_imports "$t/ffmpeg_smoke.exe" | grep -i "^$dll-" >/dev/null || die "ffmpeg_smoke.exe does not import $dll DLL (not linked against the import libs?)"
    done
    echo "smoke test program built and import-checked: $t/ffmpeg_smoke.exe"
    # Windows binaries can only run here if wine is installed (optional).
    if command -v wine >/dev/null 2>&1 && [ -n "${RUN_WITH_WINE:-}" ]; then
        (cd "$t" && WINEDEBUG=-all wine ./ffmpeg_smoke.exe) || die "smoke test failed under wine"
    else
        echo "(not run: set RUN_WITH_WINE=1 with wine in PATH to execute the program)"
    fi
}

# ---------------------------------------------------------------------------
main() {
    log "Host: linux/$HOST_ARCH, work dir $WORK_DIR, output dir $OUT_DIR"
    setup_toolchain
    unpack_sources
    build_ffmpeg
    verify_dlls
    package
    smoke_test

    log "Done"
    echo "zip:    $ZIP_PATH"
    echo "size:   $(stat -c %s "$ZIP_PATH") bytes"
    echo "sha256: $(sha256sum "$ZIP_PATH" | cut -d' ' -f1)"
}
main "$@"
