# ddb-ffmpeg-windows-build

Cross-compiles a minimal, **audio-only FFmpeg** for **Windows x86_64 (ucrt)** on a Linux host
(x86_64 or aarch64) and packages it as a single zip: headers, import libraries and shippable DLLs. The result has a small footprint: three FFmpeg DLLs that
import only Windows system DLLs, with no other runtime libraries to ship.

Only `libavcodec`, `libavformat` and `libavutil` are built: swresample, swscale and avfilter are disabled by
the flags on purpose.

## Output

`out/ddb-ffmpeg-windows-latest.zip`: the name is fixed and has no version, and it is also the name of the CI artifact.
The version is in the folder the zip unpacks to, `ffmpeg-<ffmpeg version>-windows-x86_64/`, and in `BUILDINFO.txt`:

```
ffmpeg-9.1-windows-x86_64/
  include/        all installed headers (libavcodec, libavformat, libavutil)
  lib/            lib*.dll.a                                                           (MinGW import libs)
                  *.lib, *.def                                                         (MSVC-style import libs / exports)
                  pkgconfig/*.pc                                                       (relocatable: prefix=${pcfiledir}/../..)
  bin/            avcodec-63.dll, avformat-63.dll, avutil-61.dll
  licenses/       FFmpeg COPYING.* / LICENSE.md, README.txt
  BUILDINFO.txt   versions, source checksum, exact configure line, toolchain
```

The zip is reproducible (sorted entries, fixed timestamps from `SOURCE_DATE_EPOCH`, PE timestamps from the same
value) when built in the same work directory path, because the configure line, which contains the prefix path, is
embedded in `avcodec`.

To link, use the import libraries: `-L<dir>/lib -lavformat -lavcodec -lavutil` resolves to `lib*.dll.a`, and the DLLs
from `bin/` have to be next to the executable.

## Prerequisites

Linux, x86_64 or aarch64, with: `curl`, `tar`, `xz`, `make`, `nasm`, `zip`, `gcc` (host compiler for FFmpeg's build-time
tools), `sha256sum`. On Debian/Ubuntu:

```
sudo apt-get install -y curl ca-certificates xz-utils make nasm zip gcc libc6-dev
```

The llvm-mingw toolchain (pinned version and SHA-256 per host architecture) and the FFmpeg source are downloaded by
`build.sh` and verified against pinned SHA-256 checksums (the build stops on mismatch). Nothing else is downloaded.

## Building

```
./build.sh
```

`WORK_DIR` (default `./work`) and `OUT_DIR` (default `./out`) can be overridden. Downloads in `WORK_DIR/downloads`
and the toolchain are kept between runs; everything else is rebuilt. At the end the script prints zip path, size and
SHA-256.

In Docker (this is how the build was verified):

```
docker run --rm --platform linux/amd64 -v "$PWD:/repo" -w /repo ubuntu:latest bash -c \
  'apt-get update && apt-get install -y curl ca-certificates xz-utils make nasm zip gcc libc6-dev && ./build.sh'
```

(use `--platform linux/arm64` for an aarch64 host).

Known issue: under Docker Desktop's Rosetta emulation of `linux/amd64` on Apple Silicon, GNU tar fails with
"Function not implemented" when unpacking. Work around it with `-e TAR=bsdtar` and the extra apt package
`libarchive-tools` (this is only needed in that emulation, not on real x86_64 hosts or in CI).

### What the build does

1. downloads and unpacks llvm-mingw (`ucrt`, for the host architecture) and FFmpeg (each in a fresh dir),
2. configures and builds FFmpeg (`--enable-shared --disable-static`: DLLs and import libs),
3. checks the PE import tables of every DLL with `llvm-objdump -p`: only Windows system DLLs (`api-ms-win-crt-*`,
   `kernel32`, `ws2_32`, `bcrypt`, `secur32`, `crypt32`, `ncrypt`, ...) and our own DLLs are allowed; the build fails
   on anything else (libgcc, libwinpthread, libc++, libunwind ...). The imports are currently:
   * `avcodec-63.dll`: `avutil-61.dll`, `KERNEL32.dll`, `api-ms-win-crt-*`
   * `avformat-63.dll`: `avcodec-63.dll`, `avutil-61.dll`, `CRYPT32.dll`, `KERNEL32.dll`, `ncrypt.dll`, `Secur32.dll`,
     `WS2_32.dll`, `api-ms-win-crt-*`
   * `avutil-61.dll`: `bcrypt.dll`, `KERNEL32.dll`, `api-ms-win-crt-*`,
4. packages the zip,
5. smoke test: compiles `test/ffmpeg_smoke.c` against the package's import libs (`-lavformat -lavcodec -lavutil`,
   DLLs placed next to the exe), and checks that the exe is a PE x86-64 file that imports the three FFmpeg DLLs. The
   program prints the FFmpeg version and license, checks that the flac/wmapro/amrnb decoders exist and decodes an
   embedded 132-byte FLAC file through avformat+avcodec, checking sample count and values. It cannot run on Linux;
   with `RUN_WITH_WINE=1` and `wine` in `PATH` `build.sh` runs it itself, otherwise run `work/smoke/ffmpeg_smoke.exe`
   on Windows or under Wine (exit code 0 = all checks passed).

## Configuration

The exact configure line of a build is in `BUILDINFO.txt` of the zip; the options are in `FFMPEG_CONFIGURE_ARGS` of
`build.sh`. In short:

* **Minimal, audio only:** all decoders, demuxers, parsers, encoders, muxers, filters and protocols are disabled, and
  then only the needed ones are enabled (flac, wmapro, wmavoice, ac3/eac3, amrnb, tak, the DSD decoders; the asf, oma,
  amr, hls, mpegts, flac, dsf and iff demuxers; the file, http and https protocols). AMR-WB is not included; add
  `--enable-decoder=amrwb` to get FFmpeg's native decoder for it.
* **Cross-compiling:** `--enable-cross-compile --target-os=mingw32 --arch=x86_64`, with the llvm-mingw clang. The
  target is always x86_64 Windows, even when built on an aarch64 host. `--pkg-config=false` keeps the host's
  pkg-config from leaking host libraries into the Windows build.
* **Shared only:** `--enable-shared --disable-static`. The zip has the DLLs and the import libraries to link against
  them (`lib*.dll.a` for MinGW, `*.lib` for MSVC-style linkers); there are no static libraries.
* **HTTPS:** `--enable-schannel`, so `https` is provided by the Windows TLS library, with no extra DLL.
* **`--disable-mmx`:** turns off nearly all x86 SIMD. `nasm` is still required by configure's `x86asm` check.
* **Flags:** `-O2`; `-static-libgcc` and `-Wl,--no-insert-timestamp` at link time, so that the DLLs have no libgcc
  or libunwind runtime dependency and are deterministic.
* **License:** `--enable-gpl` (without `--enable-version3`), so the result is GPL version 2 or later, see below.

## Licensing

FFmpeg is configured with `--enable-gpl` and without `--enable-version3`, so the **binaries in the zip are licensed
under the GNU GPL version 2 or later** (`avutil_license()` returns "GPL version 2 or later"; `build.sh` fails if
configure reports anything else). Nothing enabled needs version 3. The zip contains the license texts
(`licenses/`; the GPLv3/LGPLv3 texts are included because the FFmpeg source tree ships them) and the exact configure
line (`BUILDINFO.txt`). The
source is the unmodified official release tarball (URL and SHA-256 in `BUILDINFO.txt`). The binaries also contain the
mingw-w64 runtime and compiler-rt from llvm-mingw (permissive licenses).

## Updating

Version and checksum variables are at the top of `build.sh`:

* FFmpeg: change `FFMPEG_VERSION` and `FFMPEG_SHA256`. Also adjust `SOURCE_DATE_EPOCH` (default: release date) if desired.
  The checksum of the current pin (9.1) was obtained by downloading
  `https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz` from ffmpeg.org, computing its SHA-256 and verifying the detached
  signature `ffmpeg-9.1.tar.xz.asc` with `gpg` against the FFmpeg release signing key from
  <https://ffmpeg.org/ffmpeg-devel.asc> (fingerprint `FCF9 86EA 15E6 E293 A564 4F10 B432 2F04 D676 58D8`): "Good signature".
  Do the same for a new version, then hardcode the SHA-256.
* llvm-mingw: `LLVM_MINGW_VERSION` and the two `LLVM_MINGW_SHA256_<arch>` values (from the release assets).

## CI and consuming the zip

`.github/workflows/build-x86_64.yml` (ubuntu-latest) and `.github/workflows/build-aarch64.yml` (ubuntu-24.04-arm)
install the prerequisites, run `./build.sh` and upload `out/ddb-ffmpeg-windows-latest.zip` as the artifact with the
same name, **`ddb-ffmpeg-windows-latest.zip`** (the same in both workflows; both produce the same x86_64 Windows
build, only the build host differs). `build-x86_64.yml` runs on every push and pull request; `build-aarch64.yml`
runs only when started manually (workflow_dispatch), so its latest successful build may be older. The file and the artifact have the same name on purpose. Because the name does
not contain the version, other workflows can always fetch the latest successful build of `master`; choose the host
with the `workflow` input:

```yaml
    - name: Download FFmpeg for Windows
      uses: dawidd6/action-download-artifact@v6
      with:
        repo: <owner>/ddb-ffmpeg-windows-build
        workflow: build-x86_64.yml
        name: ddb-ffmpeg-windows-latest.zip
        branch: master
        path: ffmpeg-dl
```

GitHub wraps every uploaded artifact in a zip. The download action extracts it, so `ffmpeg-dl/` then has
`ddb-ffmpeg-windows-latest.zip`, the zip built by `build.sh`, which unpacks to the `ffmpeg-<version>-windows-x86_64/`
folder. Where an artifact is stored as a file under its artifact name without being extracted, extract it once, so that
the file of the same name is the zip built by `build.sh`.
