#!/bin/sh
# What a configure script asks pkg-config, answered for the three libraries
# build.sh has just built and for nothing else: no pkg-config of the host is
# run, and no library of the host is found. FFmpeg's configure asks it for
# them; LAME's refuses to run without one, and is told that nothing it might
# look for is there.
#   pkg-config.sh --version | --exists <package> | --cflags <package> | --libs <package>
# TESTBIN_DEPS is the directory build.sh installed them under; for FFmpeg, as
# its build directory names it (a relative path: it ends up in the
# configuration ffmpeg prints, which must not name the machine it was built
# on).
deps=${TESTBIN_DEPS:?the directory the libraries are installed under}
mode=""
packages=""
for argument in "$@"; do
  case "${argument}" in
    --version) echo "0.29.2"; exit 0 ;;
    # A configure script asking whether this pkg-config is recent enough.
    --atleast-pkgconfig-version) exit 0 ;;
    --exists) mode=exists ;;
    --cflags) mode=cflags ;;
    --libs) mode=libs ;;
    -*) ;;
    *) packages="${packages} ${argument}" ;;
  esac
done
[ -n "${packages}" ] || exit 1
cflags="-I${deps}/include"
libs="-L${deps}/lib"
for package in ${packages}; do
  case "${package}" in
    ogg) libs="${libs} -logg" ;;
    vorbis) libs="${libs} -lvorbis -logg -lm" ;;
    vorbisenc) libs="${libs} -lvorbisenc -lvorbis -logg -lm" ;;
    opus)
      cflags="${cflags} -I${deps}/include/opus"
      libs="${libs} -lopus -lm"
      ;;
    *)
      echo "pkg-config.sh: ${package} is not one of the libraries built here" >&2
      exit 1
      ;;
  esac
done
case "${mode}" in
  exists) exit 0 ;;
  cflags) echo "${cflags}" ;;
  libs) echo "${libs}" ;;
  *) exit 1 ;;
esac
