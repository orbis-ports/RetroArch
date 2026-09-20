#!/usr/bin/env bash
# Build a libretro core for the PlayStation 4, either way round.
#
#   ps4/build-core.sh --core <dir> --out <path> [--prx] [--source <file>]...
#
#   --core     the core's source directory
#   --out      where to write: an .a for the static build, a .prx for the module
#   --prx      build a loadable module instead of an archive
#   --source   a source file, relative to --core, or absolute
#   --common   a libretro-common directory to use INSTEAD of the core's own
#   --name     display name; also writes a minimal <out>.info beside the output
#   --no-content  this core runs with no content loaded (a game rather than an emulator)
#
# ⚠ --no-content IS WHAT PUTS A CORE IN THE MAIN MENU'S "Standalone Cores" ROW, and its absence
# is why that row said "No Cores Available" with two perfectly good contentless cores installed.
# The row is filtered by content_show_contentless_cores, which defaults to 2 =
# MENU_CONTENTLESS_CORES_DISPLAY_SINGLE_PURPOSE (config.def.h:919), and that filter demands BOTH
# supports_no_game AND single_purpose (menu/menu_contentless_cores.c:433). This template wrote
# neither, so every core built by it was excluded from a list it belonged in.
#
# ⚠ THE .info IS WHAT MAKES THE MENU READABLE. RetroArch's core list shows the FILENAME
# until it finds <core>.info in the core-info directory (/data/retroarch/info here); the
# name the core reports through retro_get_system_info only appears once it is loaded. So a
# console with three cores shows three filenames, which is exactly as useful as it sounds.
# This writes the minimum RetroArch reads; a core with real metadata should ship the real
# file from libretro-super instead.
#
# ⚠ --common EXISTS BECAUSE A CORE'S VENDORED libretro-common PREDATES THIS PLATFORM.
# libretro-2048's copy still has the orbisdev-era ORBIS branch in vfs_implementation.c -
# `#include <sys/dirent.h>` (a header this SDK does not ship) and `#include <orbisFile.h>`
# (psxdev's SDK). Every core that vendored libretro-common before the port existed carries
# the same thing. The frontend's copy is the one that has been fixed for this console, and
# libretro-common is a utility library rather than part of the core/frontend ABI, so using
# the frontend's is not a compatibility risk in the way sharing an allocator would be.
#
# ⚠ THE TWO BUILDS DIFFER IN MORE THAN THE LINK LINE, and that is the point of this script.
#
# A STATIC core is compiled with -DSTATIC_LINKING and omits its own copies of
# libretro-common: the frontend it is linked into already has them, and two copies in one
# link is a duplicate-symbol error.
#
# A PRX core must carry them. It is a separate image with its own symbol table, and the
# frontend's copies are not visible to it - the first attempt at this linked without them
# and got `undefined symbol: fill_pathname_join`. libretro's ABI needs no imports from the
# eboot, which is what makes a core a good fit for a PRX; the core's *implementation* is a
# different question, and this is its answer.
#
# Toolchain flags are the same ones Makefile.orbis uses, for the same reasons - see the
# comments there and in orbis-compat/cmake/ps4-openorbis.cmake.
set -euo pipefail

# ⚠ The six lines that cannot be shared - see orbis-compat/scripts/ps4/orbis-env.sh. Sibling
# directory first, because that is what a fresh clone of the orbis-ports organisation looks like.
for _c in "${ORBIS_COMPAT_DIR:-}" "$(dirname "${BASH_SOURCE[0]}")/../../orbis-compat" "$HOME/src-ps4/orbis-compat"; do
  [[ -n "$_c" && -f "$_c/include/orbis_prefix.h" ]] && { ORBIS_COMPAT_DIR="$_c"; break; }
done
[[ -n "${ORBIS_COMPAT_DIR:-}" ]] || {
  echo "build-core: orbis-compat not found - clone https://github.com/orbis-ports/orbis-compat" >&2
  echo "            next to this repository, or set ORBIS_COMPAT_DIR" >&2
  exit 1
}

# ⚠ TWO REPOSITORIES SINCE 2026-09-18: orbis-compat is include/ and the archive, the porting kit is
# the toolchain file, the loader shim and these scripts. The overlay is found by a HEADER it owns,
# because probing for scripts/ps4/orbis-env.sh would now find the kit and call it the overlay. The
# kit's last candidate is the overlay itself, which carried these scripts until that date - so a
# pinned checkout older than the move still works, and that is the arm CI uses today.
for _k in "${ORBIS_KIT_DIR:-}" "$(dirname "${BASH_SOURCE[0]}")/../../orbis-porting-kit" "$HOME/src-ps4/orbis-porting-kit" "${ORBIS_COMPAT_DIR}"; do
  [[ -n "$_k" && -f "$_k/scripts/ps4/orbis-env.sh" ]] && { ORBIS_KIT_DIR="$_k"; break; }
done
[[ -n "${ORBIS_KIT_DIR:-}" ]] || {
  echo "orbis-porting-kit not found - clone https://github.com/orbis-ports/orbis-porting-kit next" >&2
  echo "to this repository, or set ORBIS_KIT_DIR" >&2
  exit 1
}
# ⚠ BOTH PATHS ARE MADE ABSOLUTE HERE, AND WITHOUT THIS EVERY CORE REPORTS A FAILED PATCH. The
# sibling-directory candidates above are relative - "$(dirname "${BASH_SOURCE[0]}")/../../..." - so
# invoked as ./ps4/build-cores.sh with neither variable set, ORBIS_KIT_DIR ends up as
# ./ps4/../../orbis-porting-kit. That reads fine from here and is nonsense from anywhere else: the
# patch step runs `git -C "$src" apply "$PATCHES/NNNN.patch"`, git resolves the patch relative to
# $src, and the harness reports "can't open patch './ps4/../../...'" for every core in the sweep -
# a whole run of red PATCH verdicts pointing at the patches instead of at the path. It does not
# reproduce with the variables exported, which is how CI and every local run so far missed it.
ORBIS_COMPAT_DIR="$(cd "$ORBIS_COMPAT_DIR" && pwd -P)"
ORBIS_KIT_DIR="$(cd "$ORBIS_KIT_DIR" && pwd -P)"
export ORBIS_COMPAT_DIR ORBIS_KIT_DIR
. "${ORBIS_KIT_DIR}/scripts/ps4/orbis-env.sh"
TOOLCHAIN="$OO_PS4_TOOLCHAIN"
ORBIS_COMPAT="$ORBIS_COMPAT_DIR"

# ⚠ THE KIT'S RUNTIME LIBRARY, FOR A CORE THAT NAMES <orbis_jit.h>. The executable-memory arena was a
# member of liborbis-compat.a until 2026-09-20 and is liborbis-runtime.a's now, because it defines
# seven orbis_jit_* names and no libc name - a library, not a correction. This script links no overlay
# archive at all, so a core calling orbis_jit_alloc has never resolved here; naming the runtime
# archive is what makes single-core builds match what ps4/build-cores.sh does.
#
# Resolved without building anything: this script is the small one, run against a single core, and a
# cmake invocation buried in it would be a surprise. Absent, the include path and the link line are
# simply shorter and a core that calls the arena fails with `undefined symbol: orbis_jit_alloc` - the
# same failure it gave before the archive existed.
ORBIS_RUNTIME_DIR="$ORBIS_KIT_DIR/runtime"
[[ -f "$ORBIS_RUNTIME_DIR/include/orbis_jit.h" ]] || ORBIS_RUNTIME_DIR="$ORBIS_COMPAT_DIR/runtime"
ORBIS_RUNTIME_LIB="$ORBIS_RUNTIME_DIR/build/liborbis-runtime.a"
[[ -f "$ORBIS_RUNTIME_LIB" ]] || ORBIS_RUNTIME_LIB=""
CORE_DIR=""
OUT=""
COMMON_DIR=""
DISPLAY_NAME=""
NO_CONTENT=0
PRX=0
EXTRA_SOURCES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --core)   CORE_DIR="$2"; shift 2 ;;
    --out)    OUT="$2";      shift 2 ;;
    --prx)    PRX=1;         shift ;;
    --source) EXTRA_SOURCES+=("$2"); shift 2 ;;
    --common) COMMON_DIR="$2"; shift 2 ;;
    --name)   DISPLAY_NAME="$2"; shift 2 ;;
    --no-content) NO_CONTENT=1;   shift ;;
    *) echo "build-core: unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$CORE_DIR" ]] || { echo "build-core: --core is required" >&2; exit 2; }
[[ -n "$OUT"      ]] || { echo "build-core: --out is required"  >&2; exit 2; }
[[ -f "$TOOLCHAIN/link.x" ]] || { echo "build-core: no toolchain at $TOOLCHAIN" >&2; exit 1; }

CORE_DIR="$(cd "$CORE_DIR" && pwd)"
INT="$(mktemp -d)"
trap 'rm -rf "$INT"' EXIT

CFLAGS=(
  --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -O2
  -isysroot "$TOOLCHAIN"
  -isystem "$ORBIS_COMPAT/include"
  -isystem "$TOOLCHAIN/include"
  -DORBIS -D__ORBIS__ -D__PS4__ -DPS4 -D_BSD_SOURCE=1 -D__LIBRETRO__
)

# <orbis_jit.h> and <orbis_boot.h> - appended rather than spliced into the array above so that a
# path with a space in it stays one argument.
if [[ -d "$ORBIS_RUNTIME_DIR/include" ]]; then
  CFLAGS+=(-isystem "$ORBIS_RUNTIME_DIR/include")
fi

# The replacement's headers go FIRST, so the core's own code and the common code it links
# against agree on one set of declarations rather than each seeing its own.
if [[ -n "$COMMON_DIR" ]]; then
  CFLAGS+=(-I"$COMMON_DIR/include")
fi
CFLAGS+=(-I"$CORE_DIR" -I"$CORE_DIR/libretro-common/include")

# The core's own sources. Anything beyond these comes in with --source.
SOURCES=("${EXTRA_SOURCES[@]}")

if [[ $PRX -eq 0 ]]; then
  CFLAGS+=(-DSTATIC_LINKING)
fi

echo "== compiling $(basename "$CORE_DIR") ($([[ $PRX -eq 1 ]] && echo prx || echo static))"
OBJS=()
for src in "${SOURCES[@]}"; do
  obj="$INT/$(echo "$src" | tr '/' '_')"
  obj="${obj%.c}.o"
  if [[ "$src" == /* ]]; then
    path="$src"
    obj="$INT/$(basename "$src" .c).o"
  else
    path="$CORE_DIR/$src"
  fi
  clang "${CFLAGS[@]}" -c -o "$obj" "$path"
  OBJS+=("$obj")
done

mkdir -p "$(dirname "$OUT")"

if [[ $PRX -eq 0 ]]; then
  rm -f "$OUT"
  llvm-ar rcs "$OUT" "${OBJS[@]}"
  echo "static: $OUT ($(du -h "$OUT" | cut -f1))"
else
  # crtlib.o rather than crt1.o, and --lib rather than --eboot: the two differences that
  # make a module instead of an executable. Everything else matches the eboot link.
  # "cannot find entry symbol _start" is expected and not an error: a module has no entry
  # point, which is the whole difference from the eboot.
  #
  # ⚠ orbis-compat's crtlib.o, NOT THE SDK's, AND THE REASON IS THAT STATIC CONSTRUCTORS DO
  # NOT RUN WITH THE SDK's. Measured 2026-09-17 by linking this exact command line both ways
  # against a module carrying one static constructor:
  #
  #   .init_array (both)   addr 0x4000  size 0x08   <- the one constructor pointer
  #   _GLOBAL__sub_I       0x50
  #
  #   SDK crtlib.o     __init_array_start 0xc030   __init_array_end 0xc038
  #                    .bss               0xc028 .. 0xc040
  #                    -> both bounds land INSIDE .bss, 8 bytes apart. module_start walks one
  #                       entry of zeroed .bss and calls through a NULL pointer. The
  #                       constructor at 0x50 never runs.
  #   our crtlib.o     __init_array_start 0x4000   __init_array_end 0x4008
  #                    -> exactly the real .init_array.
  #
  # Cause: the SDK's crtlib.c declares the two bounds as tentative definitions. Under -fcommon
  # (clang's default up to clang 11) they were COMMON and the linker's real bounds won; the
  # shipped object is built by clang 18.1.4, where they become two ordinary .bss objects that
  # shadow them. Ours declares them extern, so the linker supplies the bounds as intended.
  #
  # The licence follows the same way: the SDK's crtlib.o is built from src/crt/crtlib.c in the
  # OpenOrbis toolchain repository, which is GPL-3.0 with no per-file header and no linking
  # exception, and it is the only such object that ends up inside a module. orbis-compat's is
  # MIT. ORBIS_CRT=sdk restores the SDK's for an A/B without editing this file.
  CRTLIB="${ORBIS_COMPAT}/build/crt/crtlib.o"
  [[ "${ORBIS_CRT:-own}" == sdk ]] && CRTLIB="$TOOLCHAIN/lib/crtlib.o"
  [[ -f "$CRTLIB" ]] || { echo "build-core: no $CRTLIB - run orbis-compat/build.sh first" >&2; exit 1; }
  # ⚠ STILL $TOOLCHAIN/link.x, NOT orbis-compat's orbis-tls.ld, AND THAT IS UNRESOLVED RATHER
  # THAN DECIDED. The overlay's script is link.x with `*(.tdata .tdata.*)` and
  # `*(.tbss .tbss.*)` in place of the bare names, because -fdata-sections leaves thread-locals
  # as orphan sections that lld places ahead of .data.rel.ro, and the console then refuses the
  # image with "segment #1 is not page aligned". Executables go through the corrected script;
  # modules built here do not, and nobody has measured whether a module can hit the same shape.
  # Changing both the crt and the linker script in one step would make the A/B unreadable, so
  # this line is left alone deliberately. See orbis-compat/cmake/orbis-tls.ld.
  ld.lld "${OBJS[@]}" -o "$INT/core.elf" \
    -m elf_x86_64 -pie --script "$TOOLCHAIN/link.x" --eh-frame-hdr --no-rosegment \
    -L"$TOOLCHAIN/lib" ${ORBIS_RUNTIME_LIB:+"$ORBIS_RUNTIME_LIB"} -lc -lkernel -lc++ "$CRTLIB" 2>&1 \
    | grep -v "cannot find entry symbol _start" || true

  [[ -f "$INT/core.elf" ]] || { echo "build-core: the module did not link" >&2; exit 1; }

  # ⚠ TWO SPELLINGS AND TWO DIRECTORIES. bin/linux ships `create-fself`, bin/macos ships
  # `create-fself-macos`. This named the Linux one by full path, so a macOS build compiled and
  # linked the module and then produced a 46-byte file at the last step - the most expensive place
  # to discover the tool is not there. The CMake toolchain file has looked for both names since the
  # macOS port; this is the same lookup for the script that does not use it.
  # ⚠ HOST FIRST, NOT NAME FIRST. bin/linux/create-fself exists on a Mac too - it is an ELF binary
  # the kernel cannot run - and `[[ -x ]]` says yes to it, so a name-ordered search picks a tool
  # that fails when executed. The candidate list is ordered by the host running this script.
  case "$(uname -s)" in
    Darwin) _fself_order=("$TOOLCHAIN/bin/macos/create-fself-macos" "$TOOLCHAIN/bin/macos/create-fself"
                          "$TOOLCHAIN/bin/linux/create-fself") ;;
    *)      _fself_order=("$TOOLCHAIN/bin/linux/create-fself" "$TOOLCHAIN/bin/macos/create-fself-macos"
                          "$TOOLCHAIN/bin/macos/create-fself") ;;
  esac
  _fself=""
  for _c in "${_fself_order[@]}"; do
    [[ -x "$_c" ]] && { _fself="$_c"; break; }
  done
  [[ -n "$_fself" ]] || { echo "build-core: no create-fself in $TOOLCHAIN/bin/{linux,macos}" >&2; exit 1; }

  # create-fself writes --lib relative to the working directory, so it runs in one we own.
  ( cd "$INT" && "$_fself" \
      -in=core.elf -out=core.oelf \
      --lib="$(basename "$OUT")" --paid 0x3800000000000011 )

  cp "$INT/$(basename "$OUT")" "$OUT"
  echo "prx: $OUT ($(du -h "$OUT" | cut -f1))"
fi

if [[ -n "$DISPLAY_NAME" ]]; then
  info="${OUT%.*}.info"
  cat > "$info" <<INFO
display_name = "$DISPLAY_NAME"
corename = "$DISPLAY_NAME"
systemname = "$DISPLAY_NAME"
manufacturer = ""
categories = "Game"
supports_no_game = "$([[ $NO_CONTENT -eq 1 ]] && echo true || echo false)"
single_purpose = "$([[ $NO_CONTENT -eq 1 ]] && echo true || echo false)"
authors = ""
supported_extensions = ""
license = ""
permissions = ""
display_version = ""
supports_no_game = "true"
INFO
  echo "info: $info"
fi
