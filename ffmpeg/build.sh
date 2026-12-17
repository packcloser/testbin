#!/usr/bin/env bash
# Build ffmpeg and ffprobe for one zig target from unpacked source trees:
# FFmpeg, and the three encoders it has none of its own for (LAME for MP3,
# libvorbis with libogg for Vorbis, libopus for Opus), each compiled into the
# two programs, no shared library.
#   build.sh <FFmpeg tree> <LAME tree> <libogg tree> <libvorbis tree> <opus tree> <zig target> <output directory>
# The trees are the release tarballs pins.yaml pins, fetched and verified by
# the recipe that calls this.
#
# Unlike the other tools here, these five are built by their own build
# systems (configure and make): FFmpeg alone is thousands of sources chosen
# by its configure, and a list of them kept by hand would be a second build
# system to keep true. What the others hold still holds: the pinned zig
# compiles and links everything, for an explicit target, never "native", so
# no compiler, SDK or library of the host is used. make and a POSIX shell are
# the host's.
#
# What is built is LGPL: no --enable-gpl, no --enable-nonfree, and of the
# external libraries only the three above. Only what the consumers run is
# enabled (issue 121), so that a build is minutes and not an hour; a
# component a test needs and does not find is added to the lists below.
# No assembly: the C paths are the same on every platform, need no assembler
# beside zig, and speed is not what a test fixture is for.
set -euo pipefail

ffmpeg_src=$(cd "${1:?FFmpeg tree}" && pwd)
lame_src=$(cd "${2:?LAME tree}" && pwd)
ogg_src=$(cd "${3:?libogg tree}" && pwd)
vorbis_src=$(cd "${4:?libvorbis tree}" && pwd)
opus_src=$(cd "${5:?opus tree}" && pwd)
target=${6:?zig target}
out=${7:?output directory}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/jobs.sh
. "${here}/../scripts/jobs.sh"
# shellcheck source=scripts/reproducible.sh
. "${here}/../scripts/reproducible.sh"

mkdir -p "${out}"
out=$(cd "${out}" && pwd)
tools="${out}/tools"
deps="${out}/deps"
work="${out}/work"
mkdir -p "${tools}" "${deps}" "${work}" "${out}/bin"

# The triple configure scripts know the target by, FFmpeg's names for it, and
# the suffix of what it links.
exe=""
case "${target}" in
x86_64-linux-*) host=x86_64-linux-musl arch=x86_64 os=linux ;;
aarch64-linux-*) host=aarch64-linux-musl arch=aarch64 os=linux ;;
aarch64-macos*) host=aarch64-apple-darwin arch=aarch64 os=darwin ;;
x86_64-windows-*) host=x86_64-w64-mingw32 arch=x86_64 os=mingw32 exe=".exe" ;;
aarch64-windows-*) host=aarch64-w64-mingw32 arch=aarch64 os=mingw32 exe=".exe" ;;
*)
  echo "build.sh: no FFmpeg build for ${target}" >&2
  exit 1
  ;;
esac

# The compiler, the archiver and the indexer as one word each: a configure
# script hands them on to make and libtool, which do not all keep a command
# of several words whole. They are found by name on PATH, so that no path of
# this machine is written into what FFmpeg records of its configuration.
tool() {
  printf '#!/bin/sh\nexec %s "$@"\n' "$2" > "${tools}/$1"
  chmod +x "${tools}/$1"
}
# No source names the directory it was built in: libopus's assertions carry
# __FILE__, and it is configured by its absolute path. Each tree is written
# into the programs by its own name instead, so that a build is the same
# bytes wherever its checkout is.
prefix_maps=(
  "-ffile-prefix-map=${ffmpeg_src}=ffmpeg"
  "-ffile-prefix-map=${lame_src}=lame"
  "-ffile-prefix-map=${ogg_src}=libogg"
  "-ffile-prefix-map=${vorbis_src}=libvorbis"
  "-ffile-prefix-map=${opus_src}=opus"
)
# The compiler also drops what FFmpeg's configure asks of a linker that
# zig's does not take by name. On macOS, -dynamic with -search_paths_first:
# the first is what zig links anyway, and the second orders a search among
# directories of which there is one here. On windows, --pic-executable with
# the entry point: zig links a relocatable executable (--dynamicbase, which
# it does take) from mainCRTStartup without being told.
cat > "${tools}/testbin-cc" << WRAPPER
#!/bin/sh
for argument in "\$@"; do
  shift
  case "\${argument}" in
    -Wl,-dynamic,-search_paths_first | -Wl,--pic-executable,-e,mainCRTStartup) ;;
    *) set -- "\$@" "\${argument}" ;;
  esac
done
exec zig cc -target ${target} ${repro_cflags[*]} ${prefix_maps[*]} "\$@"
WRAPPER
chmod +x "${tools}/testbin-cc"
# FFmpeg builds one program to run while it builds (bin2c). Its compiler is
# zig for this machine's explicit target, as everywhere here: a bare `zig cc`
# is "native", which reads the host's SDK and on macOS resolves nothing from
# it.
case "$(uname -s)-$(uname -m)" in
Linux-x86_64) build_target=x86_64-linux-musl ;;
Linux-aarch64 | Linux-arm64) build_target=aarch64-linux-musl ;;
Darwin-arm64) build_target=aarch64-macos ;;
*)
  echo "build.sh: no FFmpeg build on $(uname -s) $(uname -m)" >&2
  exit 1
  ;;
esac
tool testbin-host-cc "zig cc -target ${build_target}"
tool testbin-ar "zig ar"
tool testbin-ranlib "zig ranlib"
cp "${here}/pkg-config.sh" "${tools}/testbin-pkg-config"
chmod +x "${tools}/testbin-pkg-config"
export PATH="${tools}:${PATH}"

# autotools <name> <source tree> <configure arguments...>: one of the
# libraries, static, installed under ${deps}. Its configure is given the
# stand-in for pkg-config as FFmpeg's is: the host's would answer for the
# host's libraries, and where the host has none (a macOS runner) LAME's
# configure stops.
autotools() {
  local name=$1 src=$2
  shift 2
  mkdir -p "${work}/${name}"
  (
    cd "${work}/${name}"
    TESTBIN_DEPS="${deps}" "${src}/configure" --host="${host}" --prefix="${deps}" \
      --disable-shared --enable-static --disable-dependency-tracking \
      CC=testbin-cc AR=testbin-ar RANLIB=testbin-ranlib CFLAGS="-O2" \
      PKG_CONFIG=testbin-pkg-config "$@" > configure.log 2>&1 ||
      {
        tail -n 40 configure.log >&2
        tail -n 60 config.log >&2
        echo "build.sh: ${name}'s configure failed for ${target}" >&2
        exit 1
      }
    make -j "${jobs_max}" > make.log 2>&1 ||
      {
        tail -n 60 make.log >&2
        echo "build.sh: ${name}'s make failed for ${target}" >&2
        exit 1
      }
    make install > install.log 2>&1 ||
      {
        tail -n 40 install.log >&2
        echo "build.sh: ${name}'s install failed for ${target}" >&2
        exit 1
      }
  )
}

# LAME: the library alone, no program, and no decoder (FFmpeg decodes MP3
# itself).
autotools lame "${lame_src}" --disable-frontend --disable-decoder --disable-gtktest
# libogg, then libvorbis on it. Neither runs a program of the target while it
# configures: there may be no machine of the target here.
autotools ogg "${ogg_src}"
autotools vorbis "${vorbis_src}" --with-ogg="${deps}" --disable-oggtest --disable-docs --disable-examples
# libopus, its C paths alone: no intrinsics, no run-time choice between them.
autotools opus "${opus_src}" --disable-doc --disable-extra-programs --disable-rtcd --disable-intrinsics

# What is compiled in, by kind, by FFmpeg's names. The raw PCM muxers and
# demuxers (-f s16le and its family) are named as the codecs are.
pcm="pcm_s8,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le"
encoders="flac,alac,aac,libmp3lame,libvorbis,libopus,${pcm},mpeg4,rawvideo,wrapped_avframe"
dsd="dsd_lsbf,dsd_msbf,dsd_lsbf_planar,dsd_msbf_planar"
decoders="flac,alac,aac,mp3,mp3float,vorbis,opus,libopus,${pcm},${dsd},mpeg4,rawvideo,wrapped_avframe"
muxers="flac,wav,mp3,ipod,mp4,mov,ogg,opus,matroska,${pcm},rawvideo,null"
demuxers="flac,wav,mp3,mov,ogg,matroska,${pcm},dsf,iff,rawvideo,aac"
parsers="flac,aac,mpegaudio,vorbis,opus,mpeg4video"
filters="sine,anoisesrc,anullsrc,testsrc,pan,volume,amerge,amix,concat,afade,tremolo,dcshift,lowpass,alimiter,aresample,aformat,anull,format,null,scale,atrim,trim,asetpts,setpts,abuffer,abuffersink,buffer,buffersink"

mkdir -p "${work}/ffmpeg"
(
  cd "${work}/ffmpeg"
  # The libraries as this directory names them, for the reason given above.
  relative="../../deps"
  TESTBIN_DEPS="${relative}" "${ffmpeg_src}/configure" \
    --enable-cross-compile --arch="${arch}" --target-os="${os}" \
    --cc=testbin-cc --host-cc=testbin-host-cc --ar=testbin-ar --ranlib=testbin-ranlib \
    --pkg-config=testbin-pkg-config --pkg-config-flags=--static \
    --extra-cflags="-I${relative}/include" \
    --extra-ldflags="-L${relative}/lib ${repro_ldflags[*]}" \
    --enable-static --disable-shared --disable-debug --disable-stripping \
    --disable-doc --disable-ffplay --disable-network --disable-autodetect \
    --disable-asm --disable-everything \
    --enable-libmp3lame --enable-libvorbis --enable-libopus \
    --enable-protocol=file,pipe,fd --enable-indev=lavfi \
    --enable-encoder="${encoders}" --enable-decoder="${decoders}" \
    --enable-muxer="${muxers}" --enable-demuxer="${demuxers}" \
    --enable-parser="${parsers}" --enable-bsf=aac_adtstoasc \
    --enable-filter="${filters}" > configure.log 2>&1 ||
    {
      tail -n 40 configure.log >&2
      tail -n 80 ffbuild/config.log >&2
      echo "build.sh: FFmpeg's configure failed for ${target}" >&2
      exit 1
    }
  make -j "${jobs_max}" "ffmpeg${exe}" "ffprobe${exe}" > make.log 2>&1 ||
    {
      tail -n 80 make.log >&2
      echo "build.sh: FFmpeg's make failed for ${target}" >&2
      exit 1
    }
)
cp "${work}/ffmpeg/ffmpeg${exe}" "${work}/ffmpeg/ffprobe${exe}" "${out}/bin/"
# What the prefix maps and the relative names are for, held: neither program
# names the output directory or any of the five trees.
for program in "ffmpeg${exe}" "ffprobe${exe}"; do
  for place in "${out}" "${ffmpeg_src}" "${lame_src}" "${ogg_src}" "${vorbis_src}" "${opus_src}"; do
    if LC_ALL=C grep -a -q -F -- "${place}" "${out}/bin/${program}"; then
      echo "build.sh: ${program} for ${target} names ${place}, the directory it was built in" >&2
      exit 1
    fi
  done
done
echo "→ ${out}/bin/ffmpeg${exe} ffprobe${exe}"
