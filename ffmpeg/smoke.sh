#!/usr/bin/env bash
# Run ffmpeg and ffprobe through what their consumers run (issue 121):
# sources and filters, every encoder to its container and back to PCM, and
# ffprobe's JSON.
#   smoke.sh <directory holding ffmpeg and ffprobe> [<version>]
# A lossless codec has to give back the samples it was given, byte for byte;
# a lossy one has to give back the same number of them, under the name
# ffprobe is expected to print. With a version, ffmpeg has to print it.
set -euo pipefail

bin=${1:?directory holding ffmpeg and ffprobe}
version=${2:-}
x=""
[ -e "${bin}/ffmpeg.exe" ] && x=".exe"
ffmpeg=$(cd "${bin}" && pwd)/ffmpeg${x}
ffprobe=$(cd "${bin}" && pwd)/ffprobe${x}

work=$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-smoke.XXXXXX")
# Leave it before removing it: windows refuses to remove a process's working
# directory.
trap 'cd / && rm -rf "${work}"' EXIT
# Relative paths from here on: a native windows binary is handed no POSIX path
# it would have to translate.
cd "${work}"

fail() {
  echo "ffmpeg smoke: $*" >&2
  exit 1
}
run() { "${ffmpeg}" -hide_banner -loglevel error -nostdin -y "$@"; }
size() { wc -c < "$1" | tr -d ' '; }
# probe <file> <codec name>: ffprobe's JSON names the codec and a format.
probe() {
  "${ffprobe}" -v error -print_format json -show_format -show_streams "$1" > probe.json ||
    fail "ffprobe does not read $1"
  grep -q "\"codec_name\": \"$2\"" probe.json || fail "$1: ffprobe does not name the codec $2"
  grep -q '"format_name"' probe.json || fail "$1: ffprobe's JSON has no format"
}

banner=$("${ffmpeg}" -version | head -n 1)
echo "${banner}"
if [ -n "${version}" ]; then
  case "${banner}" in
    "ffmpeg version ${version} "*) ;;
    *) fail "expected ffmpeg version ${version}" ;;
  esac
fi
# What was built is LGPL: the configuration says so itself.
configuration="$("${ffmpeg}" -version)"
if grep -q -e '--enable-gpl' -e '--enable-nonfree' <<< "${configuration}"; then
  fail "the build enables GPL or nonfree parts"
fi

# One second of stereo, 44.1 kHz: a tone mixed with noise after a silence,
# through every filter a consumer uses. The same graph gives the same
# samples on every platform only where no filter works in floating point,
# so nothing here compares them to a recorded digest.
graph='sine=frequency=440:sample_rate=44100:duration=1[tone];'
graph+='anoisesrc=sample_rate=44100:duration=1:amplitude=0.1:seed=7[noise];'
graph+='anullsrc=sample_rate=44100:channel_layout=mono:duration=1[quiet];'
graph+='[tone][noise]amix=inputs=2,volume=0.8,afade=t=in:d=0.1,tremolo=f=5,dcshift=0.01,lowpass=f=8000,alimiter,aformat=sample_fmts=fltp:channel_layouts=mono[left];'
graph+='[quiet]aresample=44100,aformat=sample_fmts=fltp:channel_layouts=mono[right];'
graph+='[left][right]amerge=inputs=2,pan=stereo|c0=c0|c1=c1[a]'
run -filter_complex "${graph}" -map '[a]' -c:a pcm_s16le -f s16le ref16.raw
[ "$(size ref16.raw)" -eq 176400 ] || fail "the filter graph gave $(size ref16.raw) bytes of 16-bit stereo, want 176400"
# concat: the second twice.
run -f s16le -ar 44100 -ac 2 -i ref16.raw -f s16le -ar 44100 -ac 2 -i ref16.raw \
  -filter_complex '[0:a][1:a]concat=n=2:v=0:a=1[a]' -map '[a]' -f s16le twice.raw
[ "$(size twice.raw)" -eq 352800 ] || fail "concat gave $(size twice.raw) bytes, want 352800"
echo "filters: a second of stereo through the graph, concatenated to two"

from16=(-f s16le -ar 44100 -ac 2 -i ref16.raw)
# The same second at 24 and 32 bits, for the encoders that take them.
run "${from16[@]}" -c:a pcm_s24le -f s24le ref24.raw
run "${from16[@]}" -c:a pcm_s32le -f s32le ref32.raw
run "${from16[@]}" -c:a pcm_s8 -f s8 ref8.raw

# lossless <name> <codec ffprobe names> <file> <raw format> <reference> <encoder arguments...>
lossless() {
  local name=$1 codec=$2 file=$3 format=$4 reference=$5
  shift 5
  run -f "${format}" -ar 44100 -ac 2 -i "${reference}" "$@" "${file}"
  probe "${file}" "${codec}"
  run -i "${file}" -f "${format}" back.raw
  cmp -s "${reference}" back.raw || fail "${name}: the samples decoded are not the samples encoded"
  echo "${name}: ${file}, decoded back to the samples encoded"
}
lossless "flac, 16-bit" flac a16.flac s16le ref16.raw -c:a flac -sample_fmt s16
lossless "flac, 24-bit in 32" flac a32.flac s32le ref32.raw -c:a flac -sample_fmt s32
lossless "flac in matroska" flac a.mkv s16le ref16.raw -c:a flac
lossless "alac" alac a.m4a s16le ref16.raw -c:a alac
lossless "pcm_s16le in wav" pcm_s16le a16.wav s16le ref16.raw -c:a pcm_s16le
lossless "pcm_s24le in wav" pcm_s24le a24.wav s24le ref24.raw -c:a pcm_s24le
lossless "pcm_s32le in wav" pcm_s32le a32.wav s32le ref32.raw -c:a pcm_s32le
lossless "pcm_s8 in mov" pcm_s8 a8.mov s8 ref8.raw -c:a pcm_s8

# The consumers decode to raw PCM on standard output, and feed it on standard
# input: through a pipe, the samples are the same.
run -i a16.flac -f s16le - > piped.raw
cmp -s ref16.raw piped.raw || fail "flac decoded to standard output is not the samples encoded"
run -f s16le -ar 44100 -ac 2 -i - -c:a flac -f flac - < ref16.raw > piped.flac
run -i piped.flac -f s16le pipe:1 > piped.raw
cmp -s ref16.raw piped.raw || fail "flac encoded from standard input to standard output does not decode to the samples given"
echo "pipes: decoded to standard output, and encoded from standard input to it"

# lossy <name> <codec ffprobe names> <file> <encoder arguments...>: decoded,
# it is audio again, of about the second it was.
lossy() {
  local name=$1 codec=$2 file=$3
  shift 3
  run "${from16[@]}" "$@" "${file}"
  probe "${file}" "${codec}"
  run -i "${file}" -ar 44100 -ac 2 -f s16le back.raw
  local bytes
  bytes=$(size back.raw)
  if [ "${bytes}" -lt 160000 ] || [ "${bytes}" -gt 200000 ]; then
    fail "${name}: decoded to ${bytes} bytes, want about 176400"
  fi
  echo "${name}: ${file}, decoded to ${bytes} bytes of PCM"
}
lossy "libmp3lame" mp3 a.mp3 -c:a libmp3lame -b:a 128k
lossy "aac" aac aac.m4a -c:a aac -b:a 128k
lossy "libvorbis" vorbis a.ogg -c:a libvorbis -q:a 4
lossy "libopus" opus a.opus -c:a libopus -b:a 96k

# A video stream and no audio, from the test pattern.
run -f lavfi -i "testsrc=duration=1:size=160x120:rate=10" -c:v mpeg4 -an video.mp4
probe video.mp4 mpeg4
grep -q '"codec_type": "video"' probe.json || fail "video.mp4 has no video stream"
! grep -q '"codec_type": "audio"' probe.json || fail "video.mp4 has an audio stream"
echo "mpeg4: video.mp4, a video stream and no audio"
