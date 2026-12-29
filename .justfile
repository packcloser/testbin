# This file is the project's own.
# Add recipes leveraging provided `do` ready-made recipes, or create your own.
# The import must be kept: it mounts every shared limen task under `just do ...`.
import '.limen/just/main.just'

# The time every archive entry gets (scripts/archive.sh): the commit's, so
# that two builds of one commit record the same. No binary records a time.
export SOURCE_DATE_EPOCH := env("SOURCE_DATE_EPOCH", `git log -1 --format=%ct 2> /dev/null || echo 0`)

# Every target a tool is built for, as os-arch; `just build` builds them all.
platforms := "linux-amd64 linux-arm64 darwin-arm64 windows-amd64 windows-arm64"

# Every tool `just build` builds, in the groups the workflows build side by
# side, one runner a group, `|` between groups. The tools of a group share a
# toolchain to fetch (the .NET SDK, the Rust toolchain) or are too small for
# a runner of their own. A tool missing here is built by nothing.
build_groups := "flac microflac drflac foxenflac|xz erofs|flake cscoreflac|claxon symphonia|ffmpeg"

# The tools no runner cross-compiles, in groups as above: each is built on a
# runner of every architecture it has a platform for, for that runner's own
# platform alone (hadolint: GHC compiles for the machine it runs on).
native_groups := "hadolint"

# The FIRST recipe defined here becomes `just`'s default.
lint: do::lint::default do::lint::rust::default do::lint::converge
fix: do::fix::default do::fix::rust::default
# Each tool built for this host and run on it.
test: flac-test drflac-test foxenflac-test microflac-test cscoreflac-test flake-test erofs-test xz-test claxon-test symphonia-test ffmpeg-test
security: do::security::default

# Build every tool for every platform into $LIMEN_BUILD/dist; of the native
# tools, this host's platform.
build: (build-group replace(build_groups, "|", " ")) (build-group replace(native_groups, "|", " "))

# Build the named tools for every platform into $LIMEN_BUILD/dist.
build-group +tools:
    #!/usr/bin/env bash
    set -euo pipefail
    set -- {{ tools }}
    for tool in "$@"; do
        just "${tool}" {{ platforms }}
    done

# The groups as the JSON array a workflow's matrix reads, one object a build:
# its tools, the runner that builds them, and the name the two make. A group
# of build_groups is one build, on the runner that cross-compiles; a group of
# native_groups is one build a linux architecture, on a runner of it.
build-matrix:
    #!/usr/bin/env bash
    set -euo pipefail
    IFS='|' read -r -a groups <<< "{{ build_groups }}"
    IFS='|' read -r -a native <<< "{{ native_groups }}"
    printf '['
    sep=""
    for group in "${groups[@]}"; do
        printf '%s{"tools":"%s","runner":"ubuntu-24.04","name":"%s"}' "${sep}" "${group}" "${group}"
        sep=","
    done
    for group in "${native[@]}"; do
        printf '%s{"tools":"%s","runner":"ubuntu-24.04","name":"%s, linux-amd64"}' "${sep}" "${group}" "${group}"
        sep=","
        printf '%s{"tools":"%s","runner":"ubuntu-24.04-arm","name":"%s, linux-arm64"}' "${sep}" "${group}" "${group}"
        printf '%s{"tools":"%s","runner":"macos-15","name":"%s, darwin-arm64"}' "${sep}" "${group}" "${group}"
    done
    printf ']\n'

# The release lane is limen's (limen-release-matrix.yaml, book/releasing.md):
# it asks the four recipes below what to build, where, and how to try it, and
# goreleaser (.release-go.yaml) checksums, signs and publishes what they made.

# What a release builds and on which runner, and what it then runs and where:
# one build leg a group, named by its tools with a dot between them
# (flac.microflac), and for a group of native_groups one a platform it is
# built on, the platform last (hadolint.linux-arm64); one smoke leg a
# platform. No archive's name carries a version, so the one given is not read.
release-plan *version:
    #!/usr/bin/env bash
    set -euo pipefail
    IFS='|' read -r -a groups <<< "{{ build_groups }}"
    IFS='|' read -r -a native <<< "{{ native_groups }}"
    printf '{"build":['
    sep=""
    for group in "${groups[@]}"; do
        printf '%s{"leg":"%s","runner":"ubuntu-24.04"}' "${sep}" "${group// /.}"
        sep=","
    done
    for group in "${native[@]}"; do
        printf '%s{"leg":"%s.linux-amd64","runner":"ubuntu-24.04"}' "${sep}" "${group// /.}"
        sep=","
        printf '%s{"leg":"%s.linux-arm64","runner":"ubuntu-24.04-arm"}' "${sep}" "${group// /.}"
        printf '%s{"leg":"%s.darwin-arm64","runner":"macos-15"}' "${sep}" "${group// /.}"
    done
    printf '],"smoke":['
    printf '{"leg":"linux-amd64","runner":"ubuntu-24.04"},'
    printf '{"leg":"linux-arm64","runner":"ubuntu-24.04-arm"},'
    printf '{"leg":"darwin-arm64","runner":"macos-15"},'
    printf '{"leg":"windows-amd64","runner":"windows-2025"},'
    printf '{"leg":"windows-arm64","runner":"windows-11-arm"}'
    printf ']}\n'

# Build one leg of a release, a group's tools, and write their archives under
# .build/assets/, each with its SBOM beside it: an SPDX JSON document by syft
# from the toolset, as limen's signing and provenance policy asks. A native
# group's leg ends in the platform its runner is of, which the tool's own
# recipe builds and no other.
[positional-arguments]
release-build leg *version:
    #!/usr/bin/env bash
    set -euo pipefail
    IFS='.' read -r -a tools <<< "$1"
    last=$((${#tools[@]} - 1))
    case " {{ platforms }} " in
        *" ${tools[${last}]} "*)
            [ "${tools[${last}]}" = "$(just _host-platform)" ] ||
                { echo "release-build: $1 is built on a ${tools[${last}]} runner, this one is $(just _host-platform)" >&2; exit 1; }
            unset "tools[${last}]"
            ;;
    esac
    rm -rf "${LIMEN_BUILD}/dist"
    just build-group "${tools[@]}"
    mkdir -p "${LIMEN_BUILD}/assets"
    for archive in "${LIMEN_BUILD}"/dist/*.tar.gz; do
        name=${archive##*/}
        mv "${archive}" "${LIMEN_BUILD}/assets/${name}"
        SYFT_CHECK_FOR_APP_UPDATE=false SYFT_FILE_METADATA_CATALOGER_ENABLED=true \
            syft scan "file:${LIMEN_BUILD}/assets/${name}" --source-name "${name}" -o "spdx-json=${LIMEN_BUILD}/assets/${name}.sbom.json"
    done

# Run what a release's build legs made, gathered under .build/assets/, on
# this runner: the leg names the platform whose archives are unpacked, every
# tool's, and each tool run as its own smoke runs it. A binary that
# cross-compiled is not yet a binary that works.
[positional-arguments]
release-smoke leg *version:
    #!/usr/bin/env bash
    set -euo pipefail
    platform="$1"
    unpacked="${LIMEN_BUILD}/smoke"
    rm -rf "${unpacked}"
    mkdir -p "${unpacked}"
    for tool in $(just _release-tools "${platform}"); do
        archive="${LIMEN_BUILD}/assets/${tool}-${platform}.tar.gz"
        [ -f "${archive}" ] || { echo "release-smoke: no ${tool} archive for ${platform} under .build/assets/" >&2; exit 1; }
        tar -xzf "${archive}" -C "${unpacked}"
    done
    flac="${unpacked}/flac-${platform}"
    for tool in $(just _release-tools "${platform}"); do
        case "${tool}" in
            flac | erofs | xz | hadolint | ffmpeg) "${tool}/smoke.sh" "${unpacked}/${tool}-${platform}" ;;
            *) "${tool}/smoke.sh" "${unpacked}/${tool}-${platform}" "${flac}" ;;
        esac
    done
    # What zig links, C or Rust, records the macOS its target names.
    if [ "${platform}" = darwin-arm64 ]; then
        floored=()
        for tool in flac microflac drflac foxenflac xz erofs claxon symphonia ffmpeg; do
            floored+=("${unpacked}/${tool}-${platform}")
        done
        scripts/macos-floor.sh 15.0 "${floored[@]}"
    fi

# goreleaser's before hook: what it is handed is the whole release and
# nothing else, an archive for every tool and platform it is built for, each
# with an SBOM that names it.
[positional-arguments]
verify-assets version:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "verify-assets: $*" >&2; exit 1; }
    want=0
    set -- {{ platforms }}
    for platform in "$@"; do
        for tool in $(just _release-tools "${platform}"); do
            archive="${LIMEN_BUILD}/assets/${tool}-${platform}.tar.gz"
            [ -s "${archive}" ] || fail "${archive##*/} is missing"
            [ -s "${archive}.sbom.json" ] || fail "${archive##*/}.sbom.json is missing"
            [ "$(jq -r .name "${archive}.sbom.json")" = "${archive##*/}" ] ||
                fail "${archive##*/}.sbom.json is not an SBOM of ${archive##*/}"
            want=$((want + 2))
        done
    done
    count=$(find "${LIMEN_BUILD}/assets" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
    [ "${count}" = "${want}" ] || fail ".build/assets holds ${count} entries, want ${want}: the archives and their SBOMs"
    echo "verify-assets: ${want} assets, the whole release"

# goreleaser's before hook: the release notes' source section, where
# .release-go.yaml's footer reads it.
release-footer:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "${LIMEN_BUILD}"
    just release-notes > "${LIMEN_BUILD}/release-footer.md"

# The tools a release carries for a platform: every tool of build_groups,
# and those of native_groups where they are built, which is not windows.
_release-tools platform:
    #!/usr/bin/env bash
    set -euo pipefail
    tools="{{ replace(build_groups, "|", " ") }}"
    case '{{ platform }}' in
        windows-*) ;;
        *) tools="${tools} {{ replace(native_groups, "|", " ") }}" ;;
    esac
    echo "${tools}"

# Build flac and metaflac for the given platforms (os-arch), each archived with
# flac's licence notices into $LIMEN_BUILD/dist/flac-<platform>.tar.gz.
flac +targets: (_fetch "flac")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    version=$(limen pins get flac version)
    src="${LIMEN_BUILD}/src/flac-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/flac/${platform}"
        rm -rf "${out}"
        flac/build.sh "${src}" "${version}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="flac-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/flac${x}" "${out}/bin/metaflac${x}" "${stage}/"
        cp "${src}/COPYING.GPL" "${src}/COPYING.LGPL" "${src}/COPYING.Xiph" "${src}/AUTHORS" "${stage}/"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build flac and metaflac for this host and run the round trip on them.
flac-test:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just flac "${platform}"
    flac/smoke.sh "${LIMEN_BUILD}/flac/${platform}/bin"

# Build drflac (a FLAC decoder on dr_flac) for the given platforms, archived
# with dr_libs' licence and this repository's (main.c is ours) into
# $LIMEN_BUILD/dist/drflac-<platform>.tar.gz.
drflac +targets: (_fetch "drflac")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    version=$(limen pins get drflac version)
    src="${LIMEN_BUILD}/src/drflac-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/drflac/${platform}"
        rm -rf "${out}"
        drflac/build.sh "${src}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="drflac-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/drflac${x}" "${stage}/"
        cp "${src}/LICENSE" "${stage}/LICENSE.dr_libs"
        cp LICENSE "${stage}/LICENSE"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build drflac for this host and decode flac's encodings of arbitrary PCM with it.
drflac-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just drflac "${platform}"
    drflac/smoke.sh "${LIMEN_BUILD}/drflac/${platform}/bin" "${LIMEN_BUILD}/flac/${platform}/bin"

# Build foxenflac (a FLAC decoder on libfoxenflac) for the given platforms,
# archived with libfoxenflac's licence (LGPL-2.1) and this repository's (main.c
# is ours) into $LIMEN_BUILD/dist/foxenflac-<platform>.tar.gz.
foxenflac +targets: (_fetch "foxenflac")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    version=$(limen pins get foxenflac version)
    src="${LIMEN_BUILD}/src/foxenflac-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/foxenflac/${platform}"
        rm -rf "${out}"
        foxenflac/build.sh "${src}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="foxenflac-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/foxenflac${x}" "${stage}/"
        cp "${src}/LICENSE" "${stage}/LICENSE.libfoxenflac"
        cp LICENSE "${stage}/LICENSE"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build foxenflac for this host and decode flac's encodings of arbitrary PCM
# with it.
foxenflac-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just foxenflac "${platform}"
    foxenflac/smoke.sh "${LIMEN_BUILD}/foxenflac/${platform}/bin" "${LIMEN_BUILD}/flac/${platform}/bin"

# Build microflac (a FLAC decoder on microFLAC) for the given platforms,
# archived with microFLAC's licence and this repository's (main.cpp is ours)
# into $LIMEN_BUILD/dist/microflac-<platform>.tar.gz.
microflac +targets: (_fetch "microflac")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    version=$(limen pins get microflac version)
    src="${LIMEN_BUILD}/src/microflac-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/microflac/${platform}"
        rm -rf "${out}"
        microflac/build.sh "${src}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="microflac-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/microflac${x}" "${stage}/"
        cp "${src}/LICENSE" "${stage}/LICENSE.microflac"
        cp LICENSE "${stage}/LICENSE"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build microflac for this host and decode flac's encodings of arbitrary PCM
# with it, at 16, 24 and 32 bits.
microflac-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just microflac "${platform}"
    microflac/smoke.sh "${LIMEN_BUILD}/microflac/${platform}/bin" "${LIMEN_BUILD}/flac/${platform}/bin"

# Publish CUETools.Flake for the given platforms with the pinned .NET SDK, each
# archived with upstream's four licence notices into
# $LIMEN_BUILD/dist/flake-<platform>.tar.gz.
flake +targets: (_fetch "cuetools")
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _dotnet)"
    version=$(limen pins get cuetools version)
    src="${LIMEN_BUILD}/src/cuetools-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/flake/${platform}"
        rm -rf "${out}"
        flake/build.sh "${src}" "$(just _dotnet-rid "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="flake-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/CUETools.Flake${x}" "${stage}/"
        cp "${src}/License.txt" "${stage}/License.txt"
        cp "${src}/CUETools.Codecs/License.txt" "${stage}/License.CUETools.Codecs.txt"
        cp "${src}/CUETools.Codecs.Flake/COPYING" "${stage}/COPYING"
        cp "${LIMEN_BUILD}/nuget/newtonsoft.json/13.0.3/LICENSE.md" "${stage}/LICENSE.Newtonsoft.Json.md"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Publish CUETools.Flake for this host and round-trip arbitrary PCM through it
# and flac.
flake-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just flake "${platform}"
    flake/smoke.sh "${LIMEN_BUILD}/flake/${platform}" "${LIMEN_BUILD}/flac/${platform}/bin"

# Build mkfs.erofs (erofs-utils, patched, linking lz4) for the given platforms,
# with fsck.erofs beside it where it builds (not windows), archived with
# erofs-utils', lz4's and libdeflate's licence notices into
# $LIMEN_BUILD/dist/erofs-<platform>.tar.gz.
erofs +targets: (_fetch "erofs-utils") (_fetch "lz4") (_fetch "libdeflate")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    version=$(limen pins get erofs-utils version)
    src="${LIMEN_BUILD}/src/erofs-utils-${version}"
    lz4="${LIMEN_BUILD}/src/lz4-$(limen pins get lz4 version)"
    libdeflate="${LIMEN_BUILD}/src/libdeflate-$(limen pins get libdeflate version)"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/erofs/${platform}"
        rm -rf "${out}"
        erofs/build.sh "${src}" "${lz4}" "${libdeflate}" "${version}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="erofs-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}/LICENSES"
        cp "${out}/bin/mkfs.erofs${x}" "${stage}/"
        [ ! -e "${out}/bin/fsck.erofs" ] || cp "${out}/bin/fsck.erofs" "${stage}/"
        cp "${src}/COPYING" "${stage}/"
        cp "${src}/LICENSES/GPL-2.0" "${src}/LICENSES/MIT" "${stage}/LICENSES/"
        cp "${lz4}/lib/LICENSE" "${stage}/LICENSE.lz4"
        cp "${libdeflate}/COPYING" "${stage}/LICENSE.libdeflate"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build mkfs.erofs (and fsck.erofs where it builds) for this host and run the
# image checks on it.
erofs-test:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just erofs "${platform}"
    erofs/smoke.sh "${LIMEN_BUILD}/erofs/${platform}/bin"

# Build xz (XZ Utils, liblzma linked in) for the given platforms, archived
# with upstream's licence notices into
# $LIMEN_BUILD/dist/xz-<platform>.tar.gz.
xz +targets: (_fetch "xz")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    version=$(limen pins get xz version)
    src="${LIMEN_BUILD}/src/xz-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/xz/${platform}"
        rm -rf "${out}"
        xz/build.sh "${src}" "${version}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="xz-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/xz${x}" "${stage}/"
        cp "${src}/COPYING" "${src}/COPYING.0BSD" "${src}/AUTHORS" "${stage}/"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build xz for this host and run the round trips on it.
xz-test:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just xz "${platform}"
    xz/smoke.sh "${LIMEN_BUILD}/xz/${platform}/bin"

# Build ffmpeg and ffprobe (FFmpeg, with LAME, libvorbis on libogg and
# libopus compiled in; LGPL, no GPL part) for the given platforms, archived
# with the five projects' licences and the notice FFmpeg's asks of a
# distribution of executables into $LIMEN_BUILD/dist/ffmpeg-<platform>.tar.gz.
ffmpeg +targets: (_fetch "ffmpeg") (_fetch "lame") (_fetch "libogg") (_fetch "libvorbis") (_fetch "opus")
    #!/usr/bin/env bash
    set -euo pipefail
    export ZIG_GLOBAL_CACHE_DIR="${LIMEN_BUILD}/zig/global" ZIG_LOCAL_CACHE_DIR="${LIMEN_BUILD}/zig/local"
    src="${LIMEN_BUILD}/src"
    ffmpeg="${src}/ffmpeg-$(limen pins get ffmpeg version)"
    lame="${src}/lame-$(limen pins get lame version)"
    ogg="${src}/libogg-$(limen pins get libogg version)"
    vorbis="${src}/libvorbis-$(limen pins get libvorbis version)"
    opus="${src}/opus-$(limen pins get opus version)"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/ffmpeg/${platform}"
        rm -rf "${out}"
        ffmpeg/build.sh "${ffmpeg}" "${lame}" "${ogg}" "${vorbis}" "${opus}" "$(just _zig-target "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="ffmpeg-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/ffmpeg${x}" "${out}/bin/ffprobe${x}" "${stage}/"
        cp "${ffmpeg}/LICENSE.md" "${stage}/LICENSE.md"
        cp "${ffmpeg}/COPYING.LGPLv2.1" "${stage}/COPYING.LGPLv2.1"
        cp "${lame}/COPYING" "${stage}/COPYING.lame"
        cp "${ogg}/COPYING" "${stage}/COPYING.libogg"
        cp "${vorbis}/COPYING" "${stage}/COPYING.libvorbis"
        cp "${opus}/COPYING" "${stage}/COPYING.opus"
        cp ffmpeg/NOTICE "${stage}/NOTICE"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build ffmpeg and ffprobe for this host and run them through what their
# consumers run. Not on a windows host: the five build systems need make,
# which a windows runner's shell has not; the windows programs are
# cross-built on linux like every other, and run on windows by the smoke
# legs, CI's and the release's.
ffmpeg-test:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    case "${platform}" in
        windows-*) echo "ffmpeg: not built on ${platform}, nothing to run"; exit 0 ;;
        *) ;;
    esac
    just ffmpeg "${platform}"
    ffmpeg/smoke.sh "${LIMEN_BUILD}/ffmpeg/${platform}/bin" "$(limen pins get ffmpeg version)"

# Build claxon (a FLAC decoder on the Claxon crate) for the given platforms
# through limen's Rust lane, archived with Claxon's licence and this
# repository's (src/main.rs is ours) into
# $LIMEN_BUILD/dist/claxon-<platform>.tar.gz.
claxon +targets:
    #!/usr/bin/env bash
    set -euo pipefail
    set -- {{ targets }}
    triples=()
    for platform in "$@"; do
        triples+=("$(just _rust-target "${platform}")")
    done
    CARGO_ENCODED_RUSTFLAGS=$(just _rust-remap)
    export CARGO_ENCODED_RUSTFLAGS MACOSX_DEPLOYMENT_TARGET=15.0
    just do build rust targets "${triples[@]}"
    version=$(just _crate-version claxon)
    licence=$(echo "${LIMEN_BUILD}"/cargo/registry/src/*/"claxon-${version}/license")
    mkdir -p "${LIMEN_BUILD}/dist"
    for platform in "$@"; do
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="claxon-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "target/$(just _rust-target "${platform}")/release/claxon${x}" "${stage}/"
        cp "${licence}" "${stage}/LICENSE.claxon"
        cp LICENSE "${stage}/LICENSE"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build claxon for this host and decode flac's encodings of arbitrary PCM with it.
claxon-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just claxon "${platform}"
    claxon/smoke.sh "target/$(just _rust-target "${platform}")/release" "${LIMEN_BUILD}/flac/${platform}/bin"

# Build symphonia (a FLAC decoder on the Symphonia crates) for the given
# platforms through limen's Rust lane, archived with the licence files of every
# crate it links and this repository's (src/main.rs is ours) into
# $LIMEN_BUILD/dist/symphonia-<platform>.tar.gz.
symphonia +targets:
    #!/usr/bin/env bash
    set -euo pipefail
    set -- {{ targets }}
    triples=()
    for platform in "$@"; do
        triples+=("$(just _rust-target "${platform}")")
    done
    CARGO_ENCODED_RUSTFLAGS=$(just _rust-remap)
    export CARGO_ENCODED_RUSTFLAGS MACOSX_DEPLOYMENT_TARGET=15.0
    just do build rust targets "${triples[@]}"
    mkdir -p "${LIMEN_BUILD}/dist"
    for platform in "$@"; do
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="symphonia-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}/licences"
        cp "target/$(just _rust-target "${platform}")/release/symphonia${x}" "${stage}/"
        cp LICENSE "${stage}/LICENSE"
        for crate in $(just _crate-closure testbin-symphonia); do
            dir=$(echo "${LIMEN_BUILD}"/cargo/registry/src/*/"${crate}")
            mkdir -p "${stage}/licences/${crate}"
            found=""
            for f in "${dir}"/LICENSE* "${dir}"/LICENCE* "${dir}"/license* "${dir}"/COPYING*; do
                [ -f "${f}" ] || continue
                cp "${f}" "${stage}/licences/${crate}/"
                found=1
            done
            [ -n "${found}" ] || { echo "${crate}: no licence file in ${dir}" >&2; exit 1; }
        done
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Build symphonia for this host and decode flac's encodings of arbitrary PCM
# with it.
symphonia-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just symphonia "${platform}"
    symphonia/smoke.sh "target/$(just _rust-target "${platform}")/release" "${LIMEN_BUILD}/flac/${platform}/bin"

# Publish cscoreflac (a FLAC decoder on CSCore's) for the given platforms with
# the pinned .NET SDK, each archived with CSCore's licence and this
# repository's (Program.cs is ours) into
# $LIMEN_BUILD/dist/cscoreflac-<platform>.tar.gz.
cscoreflac +targets: (_fetch "cscore")
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _dotnet)"
    version=$(limen pins get cscore version)
    src="${LIMEN_BUILD}/src/cscore-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        out="${LIMEN_BUILD}/cscoreflac/${platform}"
        rm -rf "${out}"
        cscoreflac/build.sh "${src}" "$(just _dotnet-rid "${platform}")" "${out}"
        x=""
        case "${platform}" in windows-*) x=".exe" ;; esac
        name="cscoreflac-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/cscoreflac${x}" "${stage}/"
        cp "${src}/license.md" "${stage}/LICENSE.cscore.md"
        cp LICENSE "${stage}/LICENSE"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# Publish cscoreflac for this host and decode flac's encodings of arbitrary PCM
# with it.
cscoreflac-test: flac-test
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    just cscoreflac "${platform}"
    cscoreflac/smoke.sh "${LIMEN_BUILD}/cscoreflac/${platform}" "${LIMEN_BUILD}/flac/${platform}/bin"

# Rewrite cscoreflac/packages.lock.json from a publish of this host's platform:
# after a .NET SDK or a CSCore bump changes what the project references.
cscoreflac-lock: (_fetch "cscore")
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _dotnet)"
    version=$(limen pins get cscore version)
    CSCORE_LOCKED=false CSCORE_LOCK_UPDATE=true cscoreflac/build.sh "${LIMEN_BUILD}/src/cscore-${version}" \
        "$(just _dotnet-rid "$(just _host-platform)")" "${LIMEN_BUILD}/cscoreflac/lock"
    just _lf cscoreflac/packages.lock.json

# Rewrite flake/locks from a publish of this host's platform: after a .NET SDK
# or a CUETools bump changes what the projects reference.
flake-lock: (_fetch "cuetools")
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _dotnet)"
    version=$(limen pins get cuetools version)
    FLAKE_LOCKED=false FLAKE_LOCK_UPDATE=true flake/build.sh "${LIMEN_BUILD}/src/cuetools-${version}" \
        "$(just _dotnet-rid "$(just _host-platform)")" "${LIMEN_BUILD}/flake/lock"
    just _lf flake/locks/*.lock.json

# Rewrite every file .converge declares, the NuGet lock files, from the tree
# as it stands. The same files whatever host runs it.
converge: cscoreflac-lock flake-lock

# Strip the carriage returns from the given files: NuGet writes a lock file
# with its host's line ending, CRLF on Windows, and the tree holds LF. Written
# back in place, so a file keeps its mode.
_lf +files:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp "${TMPDIR:-/tmp}/lf.XXXXXX")
    trap 'rm -f "${tmp}"' EXIT
    set -- {{ files }}
    for file in "$@"; do
        tr -d '\r' < "${file}" > "${tmp}"
        cat "${tmp}" > "${file}"
    done

# The pinned .NET SDK for this host, fetched, verified against pins.yaml and
# unpacked once; prints the environment that puts it on PATH, for `eval`. Its
# state (the CLI's home, the NuGet packages) stays under $LIMEN_BUILD.
_dotnet:
    #!/usr/bin/env bash
    set -euo pipefail
    pin="dotnet-sdk-$(just _host-platform)"
    version=$(limen pins get "${pin}" version)
    url=$(limen pins get "${pin}" url)
    sum=$(limen pins get "${pin}" sha256)
    root="${LIMEN_BUILD}/${pin}-${version}"
    if [ ! -x "${root}/dotnet" ] && [ ! -x "${root}/dotnet.exe" ]; then
        archive="${LIMEN_BUILD}/src/${url##*/}"
        mkdir -p "${LIMEN_BUILD}/src"
        # As _fetch-file: a kept archive of other bytes is fetched again, once.
        if [ -f "${archive}" ] && ! echo "${sum}  ${archive}" | sha256sum -c - > /dev/null 2>&1; then
            rm -f "${archive}"
        fi
        [ -f "${archive}" ] || curl -fsSL --retry 3 -o "${archive}" "${url}"
        if ! echo "${sum}  ${archive}" | sha256sum -c - > /dev/null; then
            echo "${archive}: sha256 does not match pins.yaml's ${pin} ${version}" >&2
            rm -f "${archive}"
            exit 1
        fi
        touch "${archive}"
        rm -rf "${root}"
        mkdir -p "${root}"
        case "${archive}" in
            *.zip) unzip -q "${archive}" -d "${root}" ;;
            *) tar -xzf "${archive}" -C "${root}" ;;
        esac
    fi
    have=$(DOTNET_CLI_HOME="${LIMEN_BUILD}/dotnet-home" DOTNET_NOLOGO=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 \
        DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 DOTNET_MULTILEVEL_LOOKUP=0 "${root}/dotnet" --version)
    if [ "${have}" != "${version}" ]; then
        echo "${root}: dotnet ${have}, not pins.yaml's ${pin} ${version}" >&2
        exit 1
    fi
    # PATH is colon-separated: on windows, the drive's colon would split it.
    path_root=${root}
    command -v cygpath > /dev/null 2>&1 && path_root=$(cygpath -u "${root}")
    echo "export DOTNET_ROOT='${root}' PATH='${path_root}:${PATH}'"
    echo "export DOTNET_CLI_HOME='${LIMEN_BUILD}/dotnet-home' NUGET_PACKAGES='${LIMEN_BUILD}/nuget'"
    echo "export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1"
    echo "export DOTNET_MULTILEVEL_LOOKUP=0 MSBUILDDISABLENODEREUSE=1 DOTNET_CLI_USE_MSBUILD_SERVER=0"

# The .NET runtime identifier of a platform.
_dotnet-rid platform:
    #!/usr/bin/env bash
    case "{{ platform }}" in
        linux-amd64) echo linux-x64 ;;
        linux-arm64) echo linux-arm64 ;;
        darwin-arm64) echo osx-arm64 ;;
        windows-amd64) echo win-x64 ;;
        windows-arm64) echo win-arm64 ;;
        *) echo "unknown platform {{ platform }} (one of {{ platforms }})" >&2; exit 1 ;;
    esac

# Build hadolint for this host's own platform among those given, archived
# with upstream's licence into $LIMEN_BUILD/dist/hadolint-<platform>.tar.gz:
# static on musl in a container on linux, against the system's libraries on
# macOS. The other platforms given are passed over: GHC builds for the
# machine it runs on, so each platform is built on a runner of it.
hadolint +targets: (_fetch "hadolint")
    #!/usr/bin/env bash
    set -euo pipefail
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        arm64 | aarch64) arch=arm64 ;;
        *) echo "hadolint: no build on $(uname -m)" >&2; exit 1 ;;
    esac
    case "$(uname -s)" in
        Linux) host="linux-${arch}" ;;
        Darwin) host="darwin-${arch}" ;;
        *) echo "hadolint: no build on $(uname -s)" >&2; exit 1 ;;
    esac
    [ "${host}" != darwin-amd64 ] || { echo "hadolint: no build on an Intel mac" >&2; exit 1; }
    version=$(limen pins get hadolint version)
    src="${LIMEN_BUILD}/src/hadolint-${version}"
    mkdir -p "${LIMEN_BUILD}/dist"
    set -- {{ targets }}
    for platform in "$@"; do
        if [ "${platform}" != "${host}" ]; then
            echo "hadolint: ${platform} is not built on this host (${host} is)"
            continue
        fi
        just _fetch-file "ghc-${platform}"
        just _fetch-file "cabal-${platform}"
        out="${LIMEN_BUILD}/hadolint/${platform}"
        rm -rf "${out}"
        ghc="${LIMEN_BUILD}/src/ghc-${platform}-$(limen pins get "ghc-${platform}" version).tar.xz"
        cabal="${LIMEN_BUILD}/src/cabal-${platform}-$(limen pins get "cabal-${platform}" version).tar.xz"
        kept="${LIMEN_BUILD}/kept/hadolint/${platform}"
        export HADOLINT_COMMIT="${version}"
        HADOLINT_URL="$(limen pins get hadolint url)"
        export HADOLINT_URL
        case "${platform}" in
            linux-*) hadolint/build.sh "${src}" "${ghc}" "${cabal}" "${arch}" "${out}/bin" "${kept}" ;;
            darwin-*) hadolint/build-darwin.sh "${src}" "${ghc}" "${cabal}" "${out}/bin" "${kept}" ;;
        esac
        # Run where it was built, which is always here: no leg of `just test`
        # pays for a compiler's build to do it.
        hadolint/smoke.sh "${out}/bin"
        name="hadolint-${platform}"
        stage="${LIMEN_BUILD}/stage/${name}"
        rm -rf "${stage}"
        mkdir -p "${stage}"
        cp "${out}/bin/hadolint" "${out}/bin/NOTICES" "${out}/bin/SOURCE" "${out}/bin/COPYING.LESSER" "${stage}/"
        cp "${src}/LICENSE" "${stage}/"
        scripts/archive.sh "${LIMEN_BUILD}/stage" "${name}" "${LIMEN_BUILD}/dist"
    done

# What hadolint's kept directory is a function of, for the key CI keeps it
# under: the pins and every file of the recipe. A workflow asks each tool of a
# group for `<tool>-kept`, and keeps $LIMEN_BUILD/kept for those that answer.
hadolint-kept:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    for pin in hadolint "ghc-${platform}" "cabal-${platform}"; do
        echo "${pin} $(limen pins get "${pin}" version) $(limen pins get "${pin}" sha256)"
    done
    git ls-files -z hadolint | xargs -0 sha256sum

hadolint-test:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=$(just _host-platform)
    case "${platform}" in
        linux-* | darwin-arm64) ;;
        *) echo "hadolint: not built on ${platform}, nothing to run"; exit 0 ;;
    esac
    just hadolint "${platform}"
    hadolint/smoke.sh "${LIMEN_BUILD}/hadolint/${platform}/bin"

# The release notes' source section: each tool's upstream release, as pins.yaml
# pins it, the corresponding source of the binaries built from it.
release-notes:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "## Corresponding source"
    echo
    echo "Each tool's binaries are built from upstream's release, pinned in pins.yaml (url and sha256):"
    echo
    echo "- flac $(limen pins get flac version): $(limen pins get flac url)"
    echo "- dr_flac $(limen pins get drflac version): $(limen pins get drflac url)"
    echo "- libfoxenflac $(limen pins get foxenflac version): $(limen pins get foxenflac url)"
    echo "- microFLAC $(limen pins get microflac version): $(limen pins get microflac url)"
    echo "- CUETools $(limen pins get cuetools version): $(limen pins get cuetools url)"
    echo "- CSCore $(limen pins get cscore version): $(limen pins get cscore url)"
    echo "- erofs-utils $(limen pins get erofs-utils version): $(limen pins get erofs-utils url),"
    echo "  patched with this repository's erofs/patches and built with its erofs/mingw-compat"
    echo "  headers (windows) at this release's tag"
    echo "- lz4 $(limen pins get lz4 version): $(limen pins get lz4 url)"
    echo "- XZ Utils $(limen pins get xz version): $(limen pins get xz url)"
    echo "- hadolint $(limen pins get hadolint version): $(limen pins get hadolint url),"
    echo "  a GPL-3 binary, statically linked: the SOURCE file in its archive names every component in it at"
    echo "  its exact version and where its source is (GHC's release, each Hackage package of this repository's"
    echo "  hadolint/cabal.project.freeze, the alpine packages of hadolint/apk-linked), and this repository's"
    echo "  hadolint/ at this release's tag builds it again, to the same bytes for as long as Alpine serves the"
    echo "  packages hadolint/apk.lock names"
    echo "- FFmpeg $(limen pins get ffmpeg version): $(limen pins get ffmpeg url), an LGPL build (no GPL part),"
    echo "  statically linked with LAME $(limen pins get lame version): $(limen pins get lame url),"
    echo "  libogg $(limen pins get libogg version): $(limen pins get libogg url),"
    echo "  libvorbis $(limen pins get libvorbis version): $(limen pins get libvorbis url)"
    echo "  and libopus $(limen pins get opus version): $(limen pins get opus url);"
    echo "  this repository's ffmpeg/build.sh at this release's tag configures and builds the five again."
    echo "  This software is based in part on the work of the Independent JPEG Group (three files of"
    echo "  FFmpeg's libavcodec, taken from libjpeg and unchanged here)"
    echo "- Claxon $(just _crate-version claxon): https://static.crates.io/crates/claxon/claxon-$(just _crate-version claxon).crate"
    echo "- Symphonia $(just _crate-version symphonia) and the crates it links, each from crates.io at the version and"
    echo "  checksum Cargo.lock records: $(just _crate-closure testbin-symphonia | tr '\n' ' ')"

# Fetch a pinned source to $LIMEN_BUILD/src/<name>-<version>.<ext>, verify it
# against pins.yaml on every run (a reused build directory keeps the tarball),
# and unpack it into $LIMEN_BUILD/src/<name>-<version>, whatever the top
# directory upstream's tarball has.
_fetch name: (_fetch-file name)
    #!/usr/bin/env bash
    set -euo pipefail
    version=$(limen pins get {{ name }} version)
    url=$(limen pins get {{ name }} url)
    case "${url}" in
        *.tar.xz) ext=tar.xz ;;
        *) ext=tar.gz ;;
    esac
    dir="${LIMEN_BUILD}/src"
    archive="${dir}/{{ name }}-${version}.${ext}"
    rm -rf "${dir:?}/{{ name }}-${version}"
    mkdir -p "${dir}/{{ name }}-${version}"
    tar -xf "${archive}" -C "${dir}/{{ name }}-${version}" --strip-components=1

# Fetch a pinned artifact to $LIMEN_BUILD/src/<name>-<version>.<ext> and
# verify it against pins.yaml on every run, without unpacking it: a toolchain
# is unpacked where it is installed.
_fetch-file name:
    #!/usr/bin/env bash
    set -euo pipefail
    version=$(limen pins get {{ name }} version)
    url=$(limen pins get {{ name }} url)
    sum=$(limen pins get {{ name }} sha256)
    case "${url}" in
        *.tar.xz) ext=tar.xz ;;
        *.tar.gz) ext=tar.gz ;;
        *) echo "{{ name }}: unsupported archive ${url##*/}" >&2; exit 1 ;;
    esac
    dir="${LIMEN_BUILD}/src"
    archive="${dir}/{{ name }}-${version}.${ext}"
    mkdir -p "${dir}"
    # A kept archive of other bytes (CI's cache, when a pin's sha256 moved under
    # one file name; a download cut short) is fetched again, once: left there,
    # every run would restore it and fail on it.
    if [ -f "${archive}" ] && ! echo "${sum}  ${archive}" | sha256sum -c - > /dev/null 2>&1; then
        rm -f "${archive}"
    fi
    [ -f "${archive}" ] || curl -fsSL --retry 3 -o "${archive}" "${url}"
    if ! echo "${sum}  ${archive}" | sha256sum -c - > /dev/null; then
        echo "${archive}: sha256 does not match pins.yaml's {{ name }} ${version}" >&2
        rm -f "${archive}"
        exit 1
    fi
    # A kept archive (CI's cache) is as old as its download: one no run
    # verifies any more is told from the others by its time.
    touch "${archive}"

# The rustc flags that keep the build out of a Rust binary, as
# CARGO_ENCODED_RUSTFLAGS takes them. Its directories: the checkout, cargo's
# registry and the toolchain are named in panic messages, and every byte
# after one moves with its length. And its time, the two link arguments
# scripts/reproducible.sh gives the C tools: zig takes both for every target,
# and -Brepro changes a windows executable alone. No value begins with a
# slash: the shell of a windows host rewrites one that does into a path under
# its own root. Set this way they shadow a build.rustflags of cargo's
# configuration: there is none.
_rust-remap:
    #!/usr/bin/env bash
    set -euo pipefail
    sep=$'\x1f'
    printf '%s' "--remap-path-prefix=$(pwd)=testbin${sep}--remap-path-prefix=${LIMEN_BUILD}/cargo=cargo${sep}--remap-path-prefix=${LIMEN_BUILD}/rustup=rustup${sep}-Clink-arg=-s${sep}-Clink-arg=-Wl,-Brepro"

# The Rust target of a platform: musl on linux (static); on windows the GNU ABI
# for amd64 and its LLVM flavour for arm64, the one Rust ships for it.
_rust-target platform:
    #!/usr/bin/env bash
    case "{{ platform }}" in
        linux-amd64) echo x86_64-unknown-linux-musl ;;
        linux-arm64) echo aarch64-unknown-linux-musl ;;
        darwin-arm64) echo aarch64-apple-darwin ;;
        windows-amd64) echo x86_64-pc-windows-gnu ;;
        windows-arm64) echo aarch64-pc-windows-gnullvm ;;
        *) echo "unknown platform {{ platform }} (one of {{ platforms }})" >&2; exit 1 ;;
    esac

# The version Cargo.lock locks a crate at.
_crate-version crate:
    #!/usr/bin/env bash
    set -euo pipefail
    awk -v crate='{{ crate }}' '$0 == "name = \"" crate "\"" { getline; gsub(/version = |"/, ""); print; exit }' Cargo.lock

# Every registry crate a workspace member links, as <name>-<version>, from
# Cargo.lock: its dependencies, theirs, and so on. Build-time dependencies are
# among them only if the lock lists them as normal ones, which it does not
# distinguish, so the closure can be wider than the binary, never narrower.
_crate-closure member:
    #!/usr/bin/env bash
    set -euo pipefail
    awk -v root='{{ member }}' '
        /^\[\[package\]\]/ { name = ""; indeps = 0; next }
        /^name = / { name = $3; gsub(/"/, "", name); next }
        /^version = / && name != "" { gsub(/"/, "", $3); version[name] = $3; next }
        /^source = "registry/ { registry[name] = 1; next }
        /^dependencies = \[/ { indeps = 1; next }
        indeps && /^\]/ { indeps = 0; next }
        indeps { dep = $1; gsub(/[",]/, "", dep); deps[name] = deps[name] " " dep; next }
        END {
            queue[1] = root; n = 1; seen[root] = 1
            for (i = 1; i <= n; i++) {
                k = split(deps[queue[i]], d, " ")
                for (j = 1; j <= k; j++) if (!(d[j] in seen)) { seen[d[j]] = 1; queue[++n] = d[j] }
            }
            for (c in seen) if (c in registry) print c "-" version[c]
        }' Cargo.lock | sort

# The zig target of a platform: musl on linux (static), the GNU ABI on windows,
# and on macOS the oldest system a tool runs on, the one CI's macOS lane
# runs, named: left out, it is whatever the pinned zig defaults to, and
# moves with a zig bump
# (scripts/macos-floor.sh reads it back). The Rust lane links through zig and
# takes the same from MACOSX_DEPLOYMENT_TARGET.
_zig-target platform:
    #!/usr/bin/env bash
    case "{{ platform }}" in
        linux-amd64) echo x86_64-linux-musl ;;
        linux-arm64) echo aarch64-linux-musl ;;
        darwin-arm64) echo aarch64-macos.15.0 ;;
        windows-amd64) echo x86_64-windows-gnu ;;
        windows-arm64) echo aarch64-windows-gnu ;;
        *) echo "unknown platform {{ platform }} (one of {{ platforms }})" >&2; exit 1 ;;
    esac

# This host's platform, as os-arch. In CI, RUNNER_OS and RUNNER_ARCH are the
# truth: Git for Windows' arm64 build ships an x86_64 bash, so uname and
# PROCESSOR_ARCHITECTURE report amd64 there. Elsewhere the pinned zig's own
# native target says what the machine is.
_host-platform:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "${RUNNER_OS:-}" ] && [ -n "${RUNNER_ARCH:-}" ]; then
        os=${RUNNER_OS}
        machine=${RUNNER_ARCH}
    else
        native=$(zig env | sed -n -E 's/^ *\.target = "([^"]*)".*/\1/p')
        machine=${native%%-*}
        os=${native#*-}
        os=${os%%[.-]*}
    fi
    case "${os}" in
        Linux | linux) os=linux ;;
        macOS | macos) os=darwin ;;
        Windows | windows) os=windows ;;
        *) echo "unsupported host ${os}" >&2; exit 1 ;;
    esac
    case "${machine}" in
        X64 | x86_64) arch=amd64 ;;
        ARM64 | aarch64) arch=arm64 ;;
        *) echo "unsupported architecture ${machine}" >&2; exit 1 ;;
    esac
    echo "${os}-${arch}"
