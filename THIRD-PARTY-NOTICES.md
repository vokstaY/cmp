# Third-party notices / Сторонние компоненты

CMP (Casual Media Player) includes or links to the following third-party software.
CMP включает или использует следующие сторонние компоненты.

## libmpv (mpv) and FFmpeg

`libmpv-2.dll` shipped with CMP is a build of [mpv](https://mpv.io) with [FFmpeg](https://ffmpeg.org)
and their dependencies (libass, libplacebo, dav1d, HarfBuzz, FreeType, FriBidi, LuaJIT and others),
produced by the [mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake) project.

- mpv: GPL-2.0-or-later (this build is configured with GPL features enabled).
- FFmpeg: this build is configured with `--enable-gpl --enable-version3`, therefore it is licensed
  under **GPL-3.0-or-later** as a whole.
- Source code: https://github.com/mpv-player/mpv, https://git.ffmpeg.org/ffmpeg.git,
  build recipes and exact component versions: https://github.com/shinchiro/mpv-winbuild-cmake.
  The build date of the bundled DLL is part of its file name in the mpv-winbuild release
  (`mpv-dev-x86_64-YYYYMMDD-git-…`). On request we provide the complete corresponding source code
  for the bundled `libmpv-2.dll` for at least three years from the date of distribution.

CMP itself is licensed under GPL-3.0-or-later; its source code is at https://github.com/vokstaY/cmp.
Each GitHub release names the exact libmpv build it ships. To request the corresponding source code,
open an issue at https://github.com/vokstaY/cmp/issues.

## Rust crates

Compiled into `CMP.exe`: `libloading` (ISC), `rfd`, `raw-window-handle`, `winreg` and their
dependencies, all under MIT, Apache-2.0, ISC or Zlib licenses.
The full list can be produced with `cargo tree` / `cargo about`.
