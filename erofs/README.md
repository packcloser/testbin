# erofs

`mkfs.erofs`, from [erofs-utils](https://github.com/erofs/erofs-utils)' release tag `pins.yaml`
pins (`v<version>`, sha256), linking [lz4](https://github.com/lz4/lz4) and
[libdeflate](https://github.com/ebiggers/libdeflate) from their pinned tags,
built with the pinned zig for linux and windows, amd64 and arm64, and darwin arm64; `fsck.erofs` beside it
on linux and darwin, where it builds.

The build is configured as forkcloser/go-erofs's image-backed tests need it: lz4 and lz4hc, the
built-in deflate compressor, libdeflate, no other compression library (zlib, liblzma, libzstd),
no libuuid, libselinux, curl, openssl, libxml2, json-c, liburing or fuse, and a maximum block size
of 16 KiB on every platform. Multi-threaded compression is on except on windows.

erofs-utils compresses deflate with code of its own (`-zdeflate`) and reads it back with zlib or
libdeflate: libdeflate is there so that `fsck.erofs` extracts the deflate images `mkfs.erofs`
writes. With it `mkfs.erofs` also takes `-zlibdeflate`, erofs-utils' second deflate compressor;
`-zdeflate` writes the same images as without it.

- `build.sh` compiles it for one zig target, straight from the sources configure would pick,
  without autotools. It also builds `fsck.erofs` where it compiles (not windows): the smoke
  test reads the images back with it, and a consumer's tests can hold their own images to its
  verdict, so the archive carries it there.
- `config.h` holds the values configure would find on each target, chosen from the compiler's
  own macros.
- `patches/` are applied to the unpacked release before the build. They make the windows build
  work: the file and tar paths MinGW handles differently, a blocking stdin and `lseek` on a pipe,
  scratch data kept in a temporary file, never 1 TiB past the image's end (a file is not
  sparse on windows unless asked to be), and that file, made in `TMPDIR` (`/tmp` without it),
  opened so that it goes when closed (windows does not unlink an open file), all behind
  `_WIN32`. Three changes reach every platform, each a no-op where the types are
  already wide enough: pointers cast through `uintptr_t` instead of `unsigned long` (32 bits on
  windows, 64 on the linux and darwin targets), a `REG_NOMATCH` defined only where `regex.h`
  lacks it, and a tar entry's owner and group carried in 32-bit fields instead of `uid_t` and
  `gid_t` (16-bit on MinGW).
- `mingw-compat/` holds headers for the POSIX surface MinGW lacks. `posix_compat.h` is
  force-included into every translation unit on windows.
- `darwin-compat/sys/xattr.h` declares the three macOS extended-attribute calls erofs-utils uses;
  the pinned zig's macOS headers carry no `sys/xattr.h`.
- `smoke.sh` makes images from `testdata/fixture.tar` with five option sets and requires each
  image's sha256 to match the one recorded there, which is the same on every platform: a tar
  fixes every name, mode, owner and time, the root directory's included (without its entry,
  mkfs.erofs gives the root the uid and gid of whoever runs it), and `-T0` and `-U` fix the rest
  (`SOURCE_DATE_EPOCH`, which overrides `-T`, is cleared). Where `fsck.erofs` sits beside it,
  each image is also extracted and compared with the tar's files. A tar
  read from a pipe must give the same image as the file.
- `testdata/fixture.py` writes `testdata/fixture.tar` byte for byte. CI never runs it; the tar
  is committed.

`mkfs.erofs`'s default block size is the build host's page size, so an image made without `-b`
differs between an x86 and an arm64 host. The smoke test always passes it.

## Licence

erofs-utils is upstream's, under upstream's terms: its library under GPL-2.0-or-later or MIT,
`mkfs.erofs` under MIT, the bundled xxhash under BSD-2-Clause or GPL-2.0-only (`COPYING`,
`LICENSES/GPL-2.0`, `LICENSES/MIT`). lz4's library is under BSD-2-Clause (`LICENSE.lz4`),
libdeflate under MIT (`LICENSE.libdeflate`). Each release archive carries these five files. `patches/` and `mingw-compat/` change and stand in for
erofs-utils' library and are under the same terms, GPL-2.0-or-later or MIT. The corresponding
source is upstream's release tarballs, pinned in `pins.yaml` (url and sha256), with `patches/`
and `mingw-compat/` at the release's tag. This directory's other files are under the
repository's MIT licence.
