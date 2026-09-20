#!/usr/bin/env bash
# Build libretro cores for the PlayStation 4 - one, some, or all of them.
#
#   ps4/build-cores.sh --recipe <file> [options] [core]...
#
#   --recipe <file>   a libretro-super recipe (recipes/linux/cores-linux-x64-generic)
#   --work <dir>      clones, logs and intermediates      (default ~/.cache/ps4-cores)
#   --out <dir>       .prx and .info go here              (default <work>/out, see --gl)
#   --patches <dir>   the KIT's per-core patch tree      (default $ORBIS_KIT_DIR/patches/libretro)
#                     ps4/core-patches, the frontend's own, is always applied after it
#   --all             every GENERIC core in the recipe
#   --list            print what the recipe offers, and exit
#   --update          fetch and reset to the recipe's branch before building
#   --keep            incremental: do not reset, do not delete objects
#   --drop-clones     delete each core's clone once it is done with (default under CI)
#   --keep-clones     keep every clone (default interactively)
#   --jobs N          parallelism for each core's make
#   --gl es|desktop   which frontend variant the cores are for   (default desktop)
#   --core-timeout S  wall-clock cap per core in seconds; 0 disables   (default 1500)
#
# ⚠ ONE CORE IS THE NORMAL CASE, NOT THE SPECIAL ONE. `--all` exists for a sweep, but the thing
# this is used for afterwards is "upstream moved, rebuild gambatte" and "I have a fix for
# picodrive, try it". So a bare core name rebuilds exactly that core, in place, and the patch
# tree is where a fix lives - in THIS repository, versioned, rather than in a clone under /tmp
# that the next --update throws away.
#
#   ps4/build-cores.sh --recipe <r> gambatte              rebuild one, patches reapplied
#   ps4/build-cores.sh --recipe <r> --update gambatte      take upstream's newest first
#   ps4/build-cores.sh --recipe <r> --keep gambatte        incremental, patches left alone
#
# ⚠ --gl PICKS WHICH FRONTEND THE CORES ARE BEING BUILT FOR, AND MOST CORES DO NOT CARE.
# ONE package ships: RTRV00001, desktop GL (HAVE_OPENGL_CORE ?= 1 in Makefile.orbis), measured on
# hardware as GL 4.6 core / GLSL 4.60 with cores seeing it. The second eboot that carried desktop
# GL while it was being brought up, RTRG00001, is gone, and so is /data/retroarch-glcore/. So
# `desktop` is the default here. `--gl es` still builds, because HAVE_OPENGLES=1 is still a
# supported frontend build flag and comparing the two is sometimes worth an afternoon - it just
# has no title of its own to be installed under any more.
#
# The flavour only reaches the handful of cores that ASK FOR A GL CONTEXT. HAVE_OPENGLES is a
# global -D and runloop.c refuses the other family's RETRO_HW_CONTEXT_* outright, but a SOFTWARE
# core is one .prx that works under either. So an es set is the desktop set with those few cores
# rebuilt, not a second full sweep.
#
#   ps4/build-cores.sh --recipe <r> --gl es melondsds mupen64plus_next scummvm
#
# The default output directory follows the flavour - out/ for desktop, out-es/ for es - because
# the two sets share file names and dropping one on the other is a core that loads and then
# refuses its own context. out/ is the SHIPPING set, which is what make-index.sh's --in and the
# publish job in .github/workflows/cores.yml already point at without being told.
#
# ⚠ out/ USED TO MEAN THE GLES SET. Desktop went to out-glcore/, which nothing writes any more.
# An out/ left over from before this change holds ES binaries under the same names the desktop
# sweep writes, so a partial sweep leaves a mixture nothing in the file names can tell apart.
# Empty it once, before the first full desktop sweep on a machine that has one.
#
# ⚠ play CANNOT BE BUILT FOR DESKTOP AT ALL, AND WITH ONE PACKAGE THAT LEAVES IT NOWHERE TO LIVE.
# Its bundled glew wants GLX - <GL/glx.h>, an X display, glXGetProcAddress - and there is no X on
# this console and no GLX in this Mesa (-Dglx=disabled). It is a GLES core and it can only be a
# GLES core, and the GLES eboot it used to ship beside no longer exists. The loop below refuses
# it under --gl desktop rather than emitting a .prx that looks like the others and cannot get a
# context; it is withheld from the index for a separate reason as well - see core_dropped().
#
# ⚠ AND IT DOES NOT PATCH MAKEFILES BEHIND YOUR BACK. The toolchain flags go INSIDE $(CC) and
# $(CXX) rather than into CFLAGS, because a libretro Makefile routinely does `CFLAGS := ...` and
# discards what the caller passed, while almost none of them rewrite CC. `platform=unix` then
# gives the core a sane arm to start from, its own link fails (host driver, -shared), and the
# objects are collected and linked here. A core that needs more than that gets a patch.
#
# ⚠ THE CLONES ARE HYGIENE, NOT SURVIVAL - THE PLAN'S DISK FIGURE IS WRONG. This work directory
# reaches 15 GB across the recipe, and the plan (and the text that stood here) said a
# GitHub-hosted runner has "about 14 GB free" - which would have made dropping the clones the
# difference between finishing the sweep and failing it. MEASURED, on every ubuntu-latest runner
# in run 32944175297 (2026-08-26), `df -h` printed:
#
#     /dev/root  145G  59G  86G  41% /          - and /mnt sits on that same filesystem
#
# 86 GB free against a 15 GB peak. So --drop-clones is HYGIENE: it keeps the tree small, keeps a
# rerun from tripping over a half-fetched clone, and keeps `du` legible. It is NOT what stands
# between a sweep and a full disk, and it stays on in CI anyway because nothing worth keeping
# lives in a clone - the logs, the .elf, the .prx and the manifest are all in $WORK itself.
#
# What actually held shard 0 open for 59 minutes was TIME: kronos sat in one `make` from 07:45:37
# to 08:43:01 and the runner was reclaimed underneath it. See --core-timeout below.
#
# ⚠ THE DEFAULT IS DECIDED BY $CI, NOT CHOSEN. Dropping cannot be the unconditional default -
# it would break the workflow this script is named after. `build-cores.sh --recipe <r> gambatte`
# is the normal case, --update fetches into an existing clone, and the patch loop re-applies
# against one; deleting it means every one-core rebuild re-clones, and the 15 GB that is a
# liability on a runner is the thing that makes iteration here quick. Nor can it be an opt-in
# flag alone, because the flag CI forgets is the flag CI does not have. GitHub Actions sets
# CI=true in every job, so the environment that needs the sweep gets it and this machine does
# not, and --drop-clones / --keep-clones override either way.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

for _c in "${ORBIS_COMPAT_DIR:-}" "$ROOT/../orbis-compat" "$HOME/src-ps4/orbis-compat"; do
  [[ -n "$_c" && -f "$_c/include/orbis_prefix.h" ]] && { ORBIS_COMPAT_DIR="$_c"; break; }
done
[[ -n "${ORBIS_COMPAT_DIR:-}" ]] || { echo "build-cores: orbis-compat not found" >&2; exit 1; }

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

# ⚠ TWO SCRIPTS, AND GIVING A CORE THE EXECUTABLE'S ONE COST EVERY C++ CORE ON THE CONSOLE.
#
# orbis-tls.ld links an EXECUTABLE. ps4/orbis-module.ld links a .prx, and the difference that
# matters here is four lines: the module script defines __init_array_start and __init_array_end
# AROUND the collected .init_array and KEEPs it, sorted by priority. The executable script does
# not define them at all - so those two names stay what crtlib.o makes them, BSS variables eight
# bytes apart, and the loader's constructor walker (libretro-common/dynamic/dylib.c, which looks
# them up with sceKernelDlsym) finds an empty range and runs nothing.
#
# Measured 2026-09-20 on mupen64plus_next built with the executable script:
#
#     llvm-nm mupen64plus_next.elf | grep init_array
#     000000000667cc80 B __init_array_end
#     000000000667cc78 B __init_array_start      <- 8 bytes, in .bss, i.e. nothing to run
#
#     on the console: SIGSEGV, fault address 0x10, rip = GBIInfo::loadMicrocode+0x49
#     4c259: cmpl %r15d, 0x10(%rsi)   with rsi = m_list.head.next = 0
#
# A constructed empty std::list points its head at itself; zero is raw .bss. Every C++ core died
# this way - N64, Cave Story - and every C core was untouched, because C globals need no
# constructor. It arrived with 9c7513d84 on 2026-09-18, when the script moved to the kit and this
# line started naming the executable one for everything.
#
# So: ORBIS_EXE_LINK_SCRIPT is for the CMake toolchain file below, whose CMAKE_EXE_LINKER_FLAGS
# genuinely link executables (CMake's own try_compile probes). The module link near the bottom of
# this script uses ps4/orbis-module.ld and says so by name.
ORBIS_EXE_LINK_SCRIPT="$ORBIS_KIT_DIR/cmake/orbis-tls.ld"
[[ -f "$ORBIS_EXE_LINK_SCRIPT" ]] || ORBIS_EXE_LINK_SCRIPT="$ORBIS_COMPAT_DIR/cmake/orbis-tls.ld"
[[ -f "$ORBIS_EXE_LINK_SCRIPT" ]] || { echo "build-cores: no orbis-tls.ld in the kit or the overlay" >&2; exit 1; }
export ORBIS_EXE_LINK_SCRIPT

ORBIS_MODULE_LINK_SCRIPT="$HERE/orbis-module.ld"
[[ -f "$ORBIS_MODULE_LINK_SCRIPT" ]] || { echo "build-cores: no ps4/orbis-module.ld beside this script" >&2; exit 1; }

# ⚠ THE KIT'S RUNTIME LIBRARY, WHICH IS WHERE orbis_jit_* HAS LIVED SINCE 2026-09-20. Eight of the
# patches in the kit's registry call orbis_jit_alloc/_at/_protect/_free/_state and they used to get
# those names out of -lorbis-compat, because the arena was a member of the overlay's archive. It is
# a runtime LIBRARY - seven orbis_jit_* definitions and no libc name - so it moved to the kit and
# this harness has to name it: the cores' include path and the module link line both.
#
# The second candidate is the SDK-bundle layout, where the kit's runtime/ is staged beside the
# toolchain file as orbis-compat/runtime/ - the same path ps4-openorbis.cmake defaults to.
ORBIS_RUNTIME_DIR="$ORBIS_KIT_DIR/runtime"
[[ -f "$ORBIS_RUNTIME_DIR/include/orbis_jit.h" ]] || ORBIS_RUNTIME_DIR="$ORBIS_COMPAT_DIR/runtime"

[[ -f "$ORBIS_RUNTIME_DIR/include/orbis_jit.h" ]] || {
  echo "build-cores: no runtime/include/orbis_jit.h in the kit or beside the overlay - the eight" >&2
  echo "             executable-memory patches will not compile. Update ORBIS_KIT_DIR." >&2; exit 1; }
# ⚠ BUILT ON DEMAND RATHER THAN DEMANDED, because this harness is the thing people run first and an
# unbuilt archive here is eight cores reporting LINK with `undefined symbol: orbis_jit_alloc`, which
# reads as a patch problem. runtime/build.sh is idempotent and takes seconds; it needs the overlay,
# which this script has already found.
ORBIS_RUNTIME_LIB="$ORBIS_RUNTIME_DIR/build/liborbis-runtime.a"
if [[ ! -f "$ORBIS_RUNTIME_LIB" ]]; then
  echo "build-cores: building the kit's runtime library ($ORBIS_RUNTIME_LIB)"
  "$ORBIS_RUNTIME_DIR/build.sh" >/dev/null || {
    echo "build-cores: $ORBIS_RUNTIME_DIR/build.sh failed - run it directly to see why" >&2; exit 1; }
fi
export ORBIS_RUNTIME_DIR ORBIS_RUNTIME_LIB
. "${ORBIS_KIT_DIR}/scripts/ps4/orbis-env.sh"
TOOLCHAIN="$OO_PS4_TOOLCHAIN"

# ⚠ THE PORTLIBS PREFIX IS AN INSTALLED ONE AND ITS ABSENCE IS NOT AN ERROR HERE. A core that asks
# find_package(SDL2) needs it - trident does, through Panda3DS - and every other core in the recipe
# does not, so a sweep on a machine that never ran `cmake --install` must still build the other
# hundred. Resolved the way OO_PS4_TOOLCHAIN is: the environment first, then the SDK's own portlibs,
# which is where orbis-porting-kit/PORTLIBS.md says a prefix lands by default.
if [[ -z "${ORBIS_PORTLIBS_DIR:-}" && -d "$OO_PS4_TOOLCHAIN/portlibs" ]]; then
  ORBIS_PORTLIBS_DIR="$OO_PS4_TOOLCHAIN/portlibs"
fi
if [[ -n "${ORBIS_PORTLIBS_DIR:-}" ]]; then
  ORBIS_PORTLIBS_DIR="$(cd "$ORBIS_PORTLIBS_DIR" && pwd -P)"
  export ORBIS_PORTLIBS_DIR
fi

# ⚠ ORDERED BY HOST, NOT BY NAME. bin/linux/create-fself exists on a Mac too - it is a Linux ELF
# the kernel cannot execute - and a test for -x says yes to it. Naming it unconditionally produced
# "cannot execute binary file: Exec format error" AFTER the core had compiled and linked, and the
# table then reported the failure as "undefined weak: sceKernelInternalMemoryGetAvailableSize",
# because the note is inferred when create-fself leaves no message. A wrong tool became a wrong
# diagnosis about the core.
case "$(uname -s)" in
  Darwin) _fself_order=("$TOOLCHAIN/bin/macos/create-fself-macos" "$TOOLCHAIN/bin/macos/create-fself"
                        "$TOOLCHAIN/bin/linux/create-fself") ;;
  *)      _fself_order=("$TOOLCHAIN/bin/linux/create-fself" "$TOOLCHAIN/bin/macos/create-fself-macos"
                        "$TOOLCHAIN/bin/macos/create-fself") ;;
esac
CREATE_FSELF=""
for _c in "${_fself_order[@]}"; do [[ -x "$_c" ]] && { CREATE_FSELF="$_c"; break; }; done
[[ -n "$CREATE_FSELF" ]] || { echo "build-cores: no create-fself in $TOOLCHAIN/bin/{linux,macos}" >&2; exit 1; }
export CREATE_FSELF


WORK="${HOME}/.cache/ps4-cores"; OUT=""; RECIPE=""
# ⚠ TWO PATCH TREES, AND THE ORDER BETWEEN THEM IS PART OF THE BUILD.
#
# The platform's registry lives in the kit since 2026-09-19. It moved for two reasons neither of
# which is tidiness: it has to serve software that is not a libretro core, and it needs an apply step
# reachable from CMake - melondsds/0004 patches trees that FetchContent creates during configure,
# which this script cannot reach at all. See orbis-porting-kit/patches/README.md.
#
# The frontend's own tree came back here on 2026-09-19, seven patches over two cores, because their
# own exit-why field said what they were: renderer selection, frame instrumentation, a performance
# trade, three reports about this GL stack, and which of this frontend's objects a core's link may
# use. None of those is a fact about the console, so none of them is the kit's. See
# ps4/core-patches/README.md and ps4-mesa-docs/docs/PLAN-kit-boundary-20260919.md §2.2.
#
# KIT FIRST, FRONTEND SECOND, always. The platform's lines come before the product's because that is
# the dependency: 0002 here edits libretro_core_options.h, which 0007 here edits again, and both of
# them are downstream of nothing in the kit's tree. Reversing the trees would also mean a pinned
# older kit changed what the frontend's patches apply on top of.
#
# --patches replaces the KIT's tree only. The frontend's patches are part of the frontend and are not
# something a caller opts out of by pointing the registry somewhere else. ORBIS_KIT_DIR is already
# exported by orbis-env.sh above; with no kit in sight the kit's tree is simply empty, which is
# honest - it is the frontend's own patches that this checkout can promise.
PATCHES=""
[[ -n "${ORBIS_KIT_DIR:-}" && -d "$ORBIS_KIT_DIR/patches/libretro" ]] && PATCHES="$ORBIS_KIT_DIR/patches/libretro"
LOCAL_PATCHES="$HERE/core-patches"
# ⚠ nproc IS A GNU COREUTILS TOOL AND macOS DOES NOT HAVE IT. This said `$(nproc)` and printed
# "nproc: command not found" before doing anything else - the same shape as the stat/getconf fixes
# the rest of this organisation already carries. ORBIS_JOBS comes from orbis-env.sh when it was
# sourced, which is the answer this script should prefer to computing its own.
JOBS="${ORBIS_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
ALL=0; LIST=0; UPDATE=0; KEEP=0
GL_FLAVOUR="${PS4_GL_FLAVOUR:-desktop}"
# 1500s = 25 min. Chosen from measured data, not from taste - see the block above capped().
CORE_TIMEOUT="${PS4_CORE_TIMEOUT:-1500}"
CORE_TIMEOUT_KILL=30      # grace between the TERM and the KILL that follows it
DROP_CLONES=-1        # -1: decide from $CI below.  0: keep.  1: drop.
CORES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --recipe)  RECIPE="$2";  shift 2 ;;
    --work)    WORK="$2";    shift 2 ;;
    --out)     OUT="$2";     shift 2 ;;
    --patches) PATCHES="$2"; shift 2 ;;
    --jobs|-j) JOBS="$2";    shift 2 ;;
    --gl)      GL_FLAVOUR="$2"; shift 2 ;;
    --core-timeout) CORE_TIMEOUT="$2"; shift 2 ;;
    --all)     ALL=1;        shift ;;
    --list)    LIST=1;       shift ;;
    --update)  UPDATE=1;     shift ;;
    --keep)    KEEP=1;       shift ;;
    --drop-clones) DROP_CLONES=1; shift ;;
    --keep-clones) DROP_CLONES=0; shift ;;
    -*) echo "build-cores: unknown argument: $1" >&2; exit 2 ;;
    *) CORES+=("$1"); shift ;;
  esac
done
[[ -n "$RECIPE" && -f "$RECIPE" ]] || { echo "build-cores: --recipe <file> is required" >&2; exit 2; }
case "$CORE_TIMEOUT" in
  ''|*[!0-9]*) echo "build-cores: --core-timeout wants whole seconds, got '$CORE_TIMEOUT'" >&2; exit 2 ;;
esac
if [[ "$CORE_TIMEOUT" -ne 0 ]] && ! command -v timeout >/dev/null; then
  echo "build-cores: coreutils timeout is missing; the per-core cap is OFF" >&2
  CORE_TIMEOUT=0
fi
case "$GL_FLAVOUR" in
  es|desktop) ;;
  *) echo "build-cores: --gl wants 'es' or 'desktop', got '$GL_FLAVOUR'" >&2; exit 2 ;;
esac
# ⚠ SEPARATE BY DEFAULT, because the two sets share file names. mupen64plus_next_libretro.prx
# built for desktop GL and the same name built for GLES are different binaries that are both
# correct, and dropping one on the other is a core that loads and then refuses its own context.
# out/ is the desktop set because desktop is what ships, and because make-index.sh --in and the
# publish job already default to that path; the es set is the side branch, so it takes the suffix.
if [[ "$GL_FLAVOUR" == es ]]; then OUT="${OUT:-$WORK/out-es}"; else OUT="${OUT:-$WORK/out}"; fi

if [[ $DROP_CLONES -eq -1 ]]; then
  case "${CI:-}" in true|TRUE|1) DROP_CLONES=1 ;; *) DROP_CLONES=0 ;; esac
fi
# --keep is the incremental edit-compile loop; deleting the tree it is incremental against is
# not a combination that means anything. It wins.
[[ $KEEP -eq 1 ]] && DROP_CLONES=0

# ⚠ THE RECIPE IS EXTENDED BY ps4/core-recipe-extra, AND IT IS CHECKED FIRST.
#
# The upstream recipe is fetched from libretro-super, so a core it omits is never attempted here -
# not tried and rejected, never tried at all. dosbox_pure is the case that made this necessary: it
# is absent from the recipe, builds first try with no patches, and is the only working DOS core
# for this port, while all three the recipe DOES list fail. The extra file is searched before the
# recipe so it can also correct a line that has gone stale.
RECIPE_EXTRA="$HERE/core-recipe-extra"
recipe_line() { # core -> its line, ours first
  local line=""
  [[ -f "$RECIPE_EXTRA" ]] \
    && line="$(awk -v c="$1" '!/^[[:space:]]*(#|$)/ && $1==c {print; exit}' "$RECIPE_EXTRA")"
  [[ -n "$line" ]] && { printf '%s\n' "$line"; return; }
  awk -v c="$1" '!/^[[:space:]]*(#|$)/ && $1==c {print; exit}' "$RECIPE"
}

if [[ $LIST -eq 1 ]]; then
  awk '!/^[[:space:]]*(#|$)/ {printf "%-26s %s\n", $1, $6}' "$RECIPE" ${RECIPE_EXTRA:+"$RECIPE_EXTRA"} | sort
  exit 0
fi
# ⚠ --all TAKES CMAKE TOO, AND LEAVING IT OUT COST A RELEASE. The exclusion was deliberate while
# this port had no CMake toolchain file - it has one now - but it outlived its reason by exactly
# one release: run 33211929629 swept, went green, and published the same 101 cores as before,
# silently omitting swanstation, arduous and thepowdertoy, all three of which had built by hand
# that day. A core that builds and reaches no index is indistinguishable from one that does not
# build at all.
#
# The cost this used to worry about is real but bounded: every core, CMAKE included, is capped by
# --core-timeout, and one that fails records a verdict, which is data rather than damage.
# ⚠ ps4/shard-cores.sh MUST DRAW FROM THE SAME TWO FILES AND THE SAME TWO BUILD TYPES. Where the
# sweep and the sharder disagree, the difference is a core nobody ever sees.
if [[ $ALL -eq 1 ]]; then
  mapfile -t CORES < <(awk '!/^[[:space:]]*(#|$)/ && ($6=="GENERIC" || $6=="CMAKE") {print $1}' \
      "$RECIPE" ${RECIPE_EXTRA:+"$RECIPE_EXTRA"} | sort -u)

  # ⚠ AND THE BUILD TYPES core_make_flags() OVERRULES, WHICH THIS LINE USED TO DROP ON THE FLOOR.
  #
  # ps4/shard-cores.sh says at its top that "the set is not simply GENERIC, because
  # build-cores.sh's is not either" - and it was not true of THIS function. `--all` took GENERIC
  # and CMAKE only, so every GENERIC_GL core fell out of every sweep run on this machine:
  # 3dengine, ffmpeg, mupen64plus_next, parallel_n64, ppsspp. The sharder that CI uses adds them
  # back by parsing this file, so the two disagreed about what "all the cores" means, and the
  # sweep was the one that was wrong.
  #
  # ⚠ THAT IS HALF OF WHY mupen64plus_next HAS NEVER BEEN IN A RELEASE - the other half is the
  # GLES headers below. It builds fine when named, so it looked like a core nobody had got round
  # to rather than one the sweep could not see. N64 is a headline feature of this port.
  #
  # Parsed out of the function rather than listed here, for the reason shard-cores.sh gives: two
  # lists that have to agree are two lists that will not, and the failure is silent.
  mapfile -t _overrides < <(
    awk '/^core_make_flags\(\)/ {inf=1; next}
         inf && /^}/          {exit}
         inf && /^[[:space:]]*[A-Za-z0-9_|]+\)/ {
             line=$0
             sub(/^[[:space:]]*/, "", line)
             sub(/\).*$/, "", line)
             n = split(line, alt, "|")
             for (i = 1; i <= n; i++) if (alt[i] != "*") print alt[i]
         }' "$0"
  )
  [[ ${#_overrides[@]} -gt 0 ]] || {
    echo "build-cores: could not read core_make_flags() out of $0 - refusing to sweep a set" >&2
    echo "             that may be missing cores. See the note above this line." >&2
    exit 1
  }
  for _o in "${_overrides[@]}"; do
    awk -v c="$_o" '!/^[[:space:]]*(#|$)/ && $1==c {found=1} END{exit !found}' \
        "$RECIPE" ${RECIPE_EXTRA:+"$RECIPE_EXTRA"} && CORES+=("$_o")
  done
  mapfile -t CORES < <(printf '%s\n' "${CORES[@]}" | sort -u)
fi
[[ ${#CORES[@]} -gt 0 ]] || { echo "build-cores: name a core, or pass --all" >&2; exit 2; }

mkdir -p "$WORK" "$OUT"

# ⚠ -nostdsysteminc: THE BUILD HOST'S HEADERS ARE NOT PART OF THIS PLATFORM.
# -isysroot does NOT stop clang searching /usr/include. Measured directly:
#
#     clang --target=x86_64-pc-freebsd12-elf -isysroot $TOOLCHAIN ... -E
#       -> # 1 "/usr/include/GLES3/gl3.h"
#
# So a header the SDK, the overlay and Mesa all lack is silently taken from the machine doing
# the building - this Linux desktop - and the result compiles, links and runs. That is how
# mupen64plus_next built here for weeks and never once in CI, where there is no libgles-dev to
# fall back to. The accident held only because those particular headers are Khronos's and
# near-identical; nothing guarantees the next one will be.
#
# ⚠ -nostdinc, NOT -nostdsysteminc. The latter is a -cc1 flag the driver rejects, and
# `-Xclang -nostdsysteminc` is accepted while doing nothing - measured, the host GLES header
# still resolved through it. -nostdinc also drops clang's own builtin directory, so that one is
# added back explicitly, and LAST: ahead of the SDK it would answer <stddef.h> from clang's copy
# instead of the SDK's and quietly change what this port is built against.
ORBIS_ARCH=(--target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables
            -isysroot "$TOOLCHAIN" -nostdinc
            -DORBIS -D__ORBIS__ -D__PS4__ -DPS4 -D_BSD_SOURCE=1)

# ⚠ THE INCLUDE ORDER IS NOT A PREFERENCE, AND C++ NEEDS A DIFFERENT ONE FROM C.
#
# C: the overlay ahead of the SDK, so its corrections win - it defines musl's own __DEFINED_<name>
# guards before bits/alltypes.h is reached, and behind the SDK it would compile and do nothing.
# (Not the mmap constants: the SDK's own bits/mman.h already redefines those to FreeBSD's values.)
#
# C++: libc++ FIRST, then the overlay, then the SDK. Getting this wrong is not a link error, it
# is `cmath:341: no member named 'abs' in the global namespace` - libc++'s <cmath> hoists the C
# library's abs into std:: and needs the C headers underneath it. This file had c++/v1 appended
# LAST on its first draft, which is the trap Makefile.orbis and ps4-mesa-docs docs/retroarch/HANDOFF.md both already
# describe. Writing a new tool next to a documented trap is not protection from it.
# ⚠ THE GL HEADERS COME FROM MESA, AND WITHOUT THEM clang QUIETLY USES THE BUILD HOST'S.
#
# GLES3/gl3.h and its EGL neighbours live in the Mesa tree - $(ORBIS_MESA_SRC)/include, the same
# path Makefile.orbis:392 gives the frontend. They are NOT in the SDK and NOT in the overlay.
#
# Leaving them out does not fail on a developer machine, which is the whole problem. Measured:
#
#     clang --target=x86_64-pc-freebsd12-elf -isysroot $TOOLCHAIN ... -E
#       -> # 1 "/usr/include/GLES3/gl3.h"
#
# -isysroot does not stop clang falling back to /usr/include, so every GL core built here has
# been compiling against this Linux desktop's GLES headers. It works, because those headers are
# Khronos's and largely identical - it is an accident that happens to hold. On a runner with no
# libgles-dev there is nothing to fall back to and the core fails with 'GLES3/gl3.h' file not
# found, which is how mupen64plus_next has never once been in a release while building fine
# on this machine.
MESA_INCLUDES=()
if [[ -n "${ORBIS_MESA_SRC:-}" && -f "$ORBIS_MESA_SRC/include/GLES3/gl3.h" ]]; then
  MESA_INCLUDES=(-isystem "$ORBIS_MESA_SRC/include")
else
  echo "build-cores: ⚠ ORBIS_MESA_SRC is unset or has no GLES headers - GL cores will fall back" >&2
  echo "             to whatever this machine has in /usr/include, or fail on a machine that" >&2
  echo "             has none. Point it at a Mesa tree or bundle." >&2
fi

CLANG_RESOURCE_INC="$(clang -print-resource-dir)/include"

# ⚠ THE RUNTIME'S include/ SITS BESIDE THE OVERLAY'S, so that `#include <orbis_jit.h>` in a core
# patch resolves exactly as it did while the arena was a member of liborbis-compat.a. Eight patches
# in the registry say that line and none of them had to change on 2026-09-20.
C_INCLUDES=(-isystem "$ORBIS_COMPAT_DIR/include" -isystem "$ORBIS_RUNTIME_DIR/include"
            "${MESA_INCLUDES[@]}"
            -isystem "$TOOLCHAIN/include" -isystem "$CLANG_RESOURCE_INC")
CXX_INCLUDES=(-isystem "$TOOLCHAIN/include/c++/v1"
              -isystem "$ORBIS_COMPAT_DIR/include" -isystem "$ORBIS_RUNTIME_DIR/include"
              "${MESA_INCLUDES[@]}"
              -isystem "$TOOLCHAIN/include" -isystem "$CLANG_RESOURCE_INC"
              -include orbis_prefix.h)
CC_ORBIS="clang ${ORBIS_ARCH[*]} ${C_INCLUDES[*]}"
CXX_ORBIS="clang++ ${ORBIS_ARCH[*]} ${CXX_INCLUDES[*]}"

# ⚠ THE CMake TOOLCHAIN FILE IS GENERATED HERE RATHER THAN CHECKED IN, AND THAT IS THE POINT.
#
# A core built through CMake must see the SAME target, the SAME sysroot and the SAME include order
# as one built through make - otherwise this harness has two definitions of what this platform is,
# and the second one will drift out of date silently, which is the failure mode every ⚠ above is
# about. So the file is written from $ORBIS_ARCH and $C_INCLUDES/$CXX_INCLUDES, the arrays that
# already decided it, and there is nothing to keep in step.
#
# ⚠ IT IS NOT orbis-compat/cmake/ps4-openorbis.cmake AND MUST NOT BE. That file is for
# EXECUTABLES - Tempest, OpenGothic, VK-GL-CTS. It links crt1.o, puts the overlay on the link line
# with --whole-archive, and forces BUILD_SHARED_LIBS OFF. A libretro core is none of those things:
# its own link is EXPECTED to fail, the objects are collected and linked below against the module
# script, and crt1.o in the middle of that would be an entry point in a thing that has none.
# It also does not pass -nostdinc, so it reaches this desktop's /usr/include - see the block above.
#
# ⚠ FreeBSD, NOT Generic, AS THE SYSTEM NAME. Generic leaves UNIX unset, and a libretro
# CMakeLists.txt routinely branches on if(UNIX) for its threading, its dynamic loader and its
# endianness - taking the Windows arm instead is not a build failure, it is a wrong build. The
# triple is x86_64-pc-freebsd12-elf, so FreeBSD is also the truthful answer.
#
# ⚠ try_compile LINKS A REAL EXECUTABLE HERE, AND THE SHORTCUT THAT AVOIDS THAT IS A TRAP.
#
# CMake proves a compiler works by linking a little executable, and the documented escape for a
# target with no runnable link is CMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY. It configures, and
# it is wrong twice over:
#
#   * NOTHING LINKS, SO EVERY check_function_exists() SAYS YES. A core asking whether shm_open or
#     posix_memalign exists gets told yes because the reference compiled, and finds out at the real
#     link - or does not, and quietly configures a code path this platform has no symbol for.
#   * CMake FEEDS THE EXECUTABLE LINKER FLAGS TO THE ARCHIVER. The static library rule is
#     "<CMAKE_AR> qc <TARGET> <LINK_FLAGS> <OBJECTS>" and llvm-ar reads a leading word as operation
#     LETTERS, so yaps2's own compiler-flag probes came out as
#         /usr/bin/llvm-ar: error: unknown option n      <- a -n... flag
#         /usr/bin/llvm-ar: error: unknown option f      <- a -f... flag
#     reported as a COMPILE failure in a try_compile, about as far from the cause as a message gets.
#
# So the link line below is the real one - the SDK's crt1.o, its libraries, and this overlay's
# corrected linker script - and CMake's checks answer truthfully. It is the same recipe as
# orbis-compat/cmake/ps4-openorbis.cmake, which is the file this port uses for EXECUTABLES; a core
# is not one, and its own link is still discarded, but a try_compile IS an executable and wants an
# executable's link line.
CMAKE_TOOLCHAIN="$WORK/orbis-core.cmake"
# Only if it has been built - a missing archive would fail every check for a reason none of them
# are about, and the overlay carries interposers rather than symbols the checks need.
ORBIS_COMPAT_LINK=""
[[ -f "$ORBIS_COMPAT_DIR/build/liborbis-compat.a" ]] \
  && ORBIS_COMPAT_LINK="-L$ORBIS_COMPAT_DIR/build -lorbis-compat"
# And the runtime archive on the same line, for the same reason: a core's CMake try_compile links an
# executable, and a core whose configure step compiles a probe calling orbis_jit_alloc has to resolve
# it. It is always present by now - the block near the top builds it.
[[ -f "$ORBIS_RUNTIME_LIB" ]] && ORBIS_COMPAT_LINK="$ORBIS_COMPAT_LINK $ORBIS_RUNTIME_LIB"
cat > "$CMAKE_TOOLCHAIN" <<EOF
# GENERATED by ps4/build-cores.sh on each run - edit that script, not this file.
set(CMAKE_SYSTEM_NAME      FreeBSD)
set(CMAKE_SYSTEM_VERSION   12)
set(CMAKE_SYSTEM_PROCESSOR x86_64)

set(CMAKE_C_COMPILER   clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_ASM_COMPILER clang)
set(CMAKE_AR       $(command -v llvm-ar)       CACHE FILEPATH "")
set(CMAKE_RANLIB   $(command -v llvm-ranlib)   CACHE FILEPATH "")
set(CMAKE_NM       $(command -v llvm-nm)       CACHE FILEPATH "")
set(CMAKE_OBJDUMP  $(command -v llvm-objdump)  CACHE FILEPATH "")

set(CMAKE_C_FLAGS_INIT   "${ORBIS_ARCH[*]} ${C_INCLUDES[*]}")
set(CMAKE_CXX_FLAGS_INIT "${ORBIS_ARCH[*]} ${CXX_INCLUDES[*]}")
set(CMAKE_ASM_FLAGS_INIT "${ORBIS_ARCH[*]} ${C_INCLUDES[*]}")

# The executable link line, which is what CMake's own checks use. --script is this overlay's
# corrected copy of the SDK's link.x and --no-rosegment keeps the loader from rejecting the image;
# orbis-compat/cmake/ps4-openorbis.cmake carries both reasons in full. crt1.o goes LAST, the order
# the SDK's own link rule uses.
#
# ⚠ THE CORE'S OWN SHARED/MODULE LINK IS STILL EXPECTED TO FAIL and is left alone deliberately -
# build-cores.sh collects the objects and links them against ps4/orbis-module.ld itself.
set(CMAKE_EXE_LINKER_FLAGS_INIT "-nostdlib -fuse-ld=lld -pie -Wl,-m,elf_x86_64 -Wl,--script=$ORBIS_EXE_LINK_SCRIPT -Wl,--eh-frame-hdr -Wl,--no-rosegment -L$TOOLCHAIN/lib $ORBIS_COMPAT_LINK")
set(CMAKE_C_STANDARD_LIBRARIES   "-lc -lkernel -lc++ $TOOLCHAIN/lib/crt1.o")
set(CMAKE_CXX_STANDARD_LIBRARIES "-lc -lkernel -lc++ $TOOLCHAIN/lib/crt1.o")

# NEVER for programs: a core's build may want pkg-config, python or a shader compiler, and those
# are the HOST's. ONLY for libraries and headers: anything found outside the sysroot would be this
# desktop's, which is the whole reason -nostdinc is on the compile line.
set(CMAKE_FIND_ROOT_PATH "$TOOLCHAIN;$ORBIS_COMPAT_DIR${ORBIS_PORTLIBS_DIR:+;$ORBIS_PORTLIBS_DIR}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

# ⚠ BOTH REFERENCES ARE DEFAULTED, AND THE ONE THAT WAS NOT KILLED THE WHOLE SWEEP. This heredoc is
# unquoted, so every dollar-brace in it expands in THIS shell, under \`set -u\` from line 93 - and an
# undefaulted reference to the portlibs prefix, on a machine that has never run \`cmake --install\`,
# aborts the script before a single core is attempted: "ORBIS_PORTLIBS_DIR: unbound variable", a
# zero-byte toolchain file, exit 1.
#
# ⚠ AND THIS PARAGRAPH IS WHY IT IS SPELLED OUT IN WORDS. Written with the braces in it, the comment
# EXPLAINING that everything here expands was itself expanded, and bash answered "bad substitution" -
# a comment inside an unquoted heredoc is not a comment to the shell, it is text with substitutions in
# it. Measured 2026-09-20, one edit after the defect this paragraph describes.
# That is the exact case the commit introducing it promised to support, and the empty-file guard below
# caught the symptom while blaming backticks. Measured by review on 2026-09-20 against an SDK tree with
# portlibs/ removed.
#
# ⚠ THE PREFIX HAS TO BE ON CMAKE_FIND_ROOT_PATH AS WELL AS ON CMAKE_PREFIX_PATH, and
# leaving it off the first is indistinguishable from not installing it. MODE_PACKAGE is ONLY above,
# which is deliberate - a package found outside the sysroot would be this desktop's - and ONLY means
# find_package() searches the re-rooted prefixes and nothing else. A prefix named on CMAKE_PREFIX_PATH
# but absent from CMAKE_FIND_ROOT_PATH is therefore never looked in, and find_package(SDL2 CONFIG)
# reports exactly what it reports when the package does not exist. Measured by the same trap in the
# kit's toolchain file on 2026-09-20; the estimate there was "+2 lines" and it was three.
set(CMAKE_PREFIX_PATH  "${ORBIS_PORTLIBS_DIR:-}")
set(CMAKE_FIND_PACKAGE_PREFER_CONFIG TRUE)
EOF

# ⚠ CHECK THE FILE THAT WAS JUST WRITTEN, BECAUSE AN EMPTY ONE IS NOT AN ERROR ANYWHERE ELSE.
#
# The heredoc above is UNQUOTED - it has to be, that is how the flag arrays reach it - so every
# backtick and every $ in it is live. A pair of backticks in one of its comments turned the whole
# body into a command substitution and left this file ZERO BYTES, and nothing said so: CMake reads
# an empty toolchain file happily, falls back to /usr/bin/c++ and the host's headers, and builds a
# core for THIS DESKTOP that ld.lld then links and create-fself then accepts, because the host and
# the console are both x86-64. The verdict was OK. The tell was in the link of the NEXT core:
#
#     undefined symbol: std::cerr        _ZSt4cerr, which is libstdc++'s mangling
#                                        libc++.a has _ZNSt3__14cerrE
#
# So a green core built against the wrong C++ library entirely. Anything written by an unquoted
# heredoc has to be looked at afterwards.
if ! grep -q CMAKE_CXX_FLAGS_INIT "$CMAKE_TOOLCHAIN"; then
  echo "build-cores: the generated $CMAKE_TOOLCHAIN is empty or truncated." >&2
  echo "   An unquoted heredoc wrote it - check it for backticks and for a stray \$." >&2
  exit 1
fi

# ⚠ THE libretro ABI HAS TO BE NAMED OR LTO THROWS IT AWAY, AND THE BUILD STILL SUCCEEDS.
#
# Several cores compile with -flto under platform=unix, so their .o files are LLVM bitcode -
# llvm-nm prints dashes where the address would be. ld.lld links bitcode, runs LTO, and
# internalises everything unreachable from an entry point. A module has no entry point, so
# "everything" is everything: snes9x2010 linked to a 915 KiB ELF with ZERO retro_* symbols and
# ld.lld reported success. Naming them with -u makes them GC roots.
LIBRETRO_ABI=(retro_init retro_deinit retro_api_version
              retro_get_system_info retro_get_system_av_info
              retro_set_environment retro_set_video_refresh
              retro_set_audio_sample retro_set_audio_sample_batch
              retro_set_input_poll retro_set_input_state
              retro_set_controller_port_device retro_reset retro_run
              retro_serialize_size retro_serialize retro_unserialize
              retro_cheat_reset retro_cheat_set
              retro_load_game retro_load_game_special retro_unload_game
              retro_get_region retro_get_memory_data retro_get_memory_size)
KEEP_SYMS=()
for _s in "${LIBRETRO_ABI[@]}"; do KEEP_SYMS+=(-u "$_s"); done

# ⚠ THE FRONTEND'S libretro-common, AS AN ARCHIVE, AFTER the core's own objects.
#
# Cores call retro_vfs_*_impl and cdrom_* without building them, because on a normal platform the
# shared object resolves them lazily against the frontend at load time. A .prx has its own symbol
# table and cannot. An ARCHIVE and not a list of objects, deliberately: members are pulled only
# for symbols still undefined, so a core that DID build its own copy keeps it and nothing is
# duplicated. The frontend's copy is also the one fixed for this console.
COMMON_LIB="$WORK/liborbis-retro-common.a"
if [[ ! -f "$COMMON_LIB" ]]; then
  mapfile -t _common < <(find "$ROOT/libretro-common" -name '*.o' -type f | sort)
  if [[ ${#_common[@]} -eq 0 ]]; then
    echo "build-cores: no libretro-common objects in $ROOT - build the frontend first" >&2
    exit 1
  fi
  _extra="$WORK/common-extra"; mkdir -p "$_extra"
  _built=0; _failed=0
  while IFS= read -r csrc; do
    [[ -f "${csrc%.c}.o" ]] && continue
    _obj="$_extra/$(echo "${csrc#$ROOT/libretro-common/}" | tr '/' '_')"; _obj="${_obj%.c}.o"
    if [[ ! -f "$_obj" ]]; then
      if $CC_ORBIS -O2 -I"$ROOT/libretro-common/include" -c -o "$_obj" "$csrc" >/dev/null 2>&1
      then _built=$((_built+1)); else rm -f "$_obj"; _failed=$((_failed+1)); continue; fi
    fi
    _common+=("$_obj")
  done < <(find "$ROOT/libretro-common" -name '*.c' -type f | sort)
  llvm-ar rcs "$COMMON_LIB" "${_common[@]}"
  echo "== libretro-common fallback: ${#_common[@]} objects ($_built built here, $_failed would not)"
fi

# ⚠ A PLAIN OBJECT, NOT AN ARCHIVE MEMBER, AND THE DIFFERENCE IS THE WHOLE POINT. An UNDEFINED
# WEAK symbol does not trigger archive extraction - that is what weak means, so putting these
# stubs in liborbis-retro-common.a left every reference exactly as undefined as before and
# create-fself went on refusing the module. Passed directly, the definitions are always present.
# See ps4/orbis_weak_stubs.c for why create-fself cares when the linker does not.
# ⚠ THE LINKER SCRIPT IS OURS, NOT THE TOOLCHAIN'S, AND ps4/orbis-module.ld SAYS WHY IN FULL.
# The short version: OpenOrbis's link.x collects .init_array and defines no symbols around it,
# while crtlib.o carries __init_array_start/__init_array_end as BSS VARIABLES eight bytes apart.
# A module linked with the stock script therefore reports an empty constructor list.
WEAK_STUBS="$WORK/orbis_weak_stubs.o"
if [[ ! -f "$WEAK_STUBS" || "$HERE/orbis_weak_stubs.c" -nt "$WEAK_STUBS" ]]; then
  $CC_ORBIS -O2 -c -o "$WEAK_STUBS" "$HERE/orbis_weak_stubs.c" \
    || { echo "build-cores: could not build the weak stubs" >&2; exit 1; }
fi

# ⚠ AN ARCHIVE, AND FOR THE OPPOSITE REASON TO THE ONE ABOVE. The weak stubs must be present
# unconditionally; these must NOT be. orbis_gl_forward.c defines a hundred and forty-two GL and EGL
# entry points, and a core that references none of them has no
# business carrying them. Archive members are pulled only for symbols still undefined, so each core
# takes exactly what it asked for and nothing else.
#
# The extraction works here where it failed for the weak stubs because these references are STRONG:
# glsm calls glBindFramebuffer because it means to. See ps4/orbis_gl_forward.c, which forwards to
# the frontend's context rather than answering itself.
#
# ⚠ orbis_exec_mem.c IS GONE, DELETED 2026-09-20, and this paragraph is its obituary because the
# shape is worth keeping. It was a hand-rolled executable-memory arena in a frontend's tree with no
# header, which a game emulator four submodules away had to declare `extern "C"` to use - so a PS4
# build of Panda3DS linked only inside this harness, against whichever of two hand-rolled arenas
# this tree happened to carry. Every caller now includes <orbis_jit.h> and takes orbis_jit_* from
# liborbis-runtime.a: the kit's patch registry on 2026-09-19, then mupen64plus_next/0002 and
# Panda3DS's shader_rec_emitter_x64.cpp on 2026-09-20. The file spent its last day as four forwards
# onto the thing it used to be.
#
# ⚠ AND ITS POSITION ON THE LINK LINE IS LEAD, NOT DECORATION. orbis_abort_report.c does not add a
# missing symbol - it REPLACES two the toolchain has, abort_message from libc++.a and __assert_fail
# from libc.a, so that a core's dying words reach a channel this console actually reads. That works
# only while this archive is searched before -lc and -lc++, which is how the ld.lld line below is
# ordered. Move it after them and the override silently stops happening.
CORE_SUPPORT_LIB="$WORK/liborbis-core-support.a"
# ⚠ CACHED IN $WORK, WHICH SURVIVES EVERYTHING - SO IT HAS TO BE CHECKED AGAINST ITS SOURCES.
# `[[ ! -f ]]` alone was enough while these files never changed. The day orbis_gl_forward.c grew
# three entry points, every core in the cache would have gone on linking against the archive
# built before them, and the symptom would have been `undefined symbol: glClearDepth` in a core
# whose thunk was sitting in the tree. Any source newer than the archive rebuilds it.
_support_stale=0
[[ -f "$CORE_SUPPORT_LIB" ]] || _support_stale=1
for _s in orbis_gl_forward.c orbis_abort_report.c orbis_profile.c \
          orbis_thread_atexit.c orbis_cxa_guard.c orbis_cv_fix.cpp; do
  [[ -f "$CORE_SUPPORT_LIB" && "$HERE/$_s" -nt "$CORE_SUPPORT_LIB" ]] && _support_stale=1
done
if [[ $_support_stale -eq 1 ]]; then
  rm -f "$CORE_SUPPORT_LIB"
  _sup=()
  # ⚠ orbis_thread_atexit FILLS A HOLE BETWEEN TWO SDK LIBRARIES AND NOT ONE IN ANY CORE:
  # libc++.a's __cxa_thread_atexit forwards to __cxa_thread_atexit_impl, which every other libc
  # exports and this one does not, so the first core with a thread_local destructor (flycast) got
  # `undefined symbol: __cxa_thread_atexit_impl ... in archive .../libc++.a`. Archive member, like
  # the rest of these: a core with no thread-locals does not carry it. See that file for why it is
  # a real implementation rather than a stub that returns 0.
  # ⚠ orbis_cxa_guard REPLACES libc++abi's FUNCTION-LOCAL-STATIC GUARDS, and it is a correction
  # rather than a preference. This SDK's headers alias SYS_gettid to __NR_getpid, so libc++abi's
  # PlatformThreadID() compiles to syscall(20) and hands back the PROCESS id - the same value on
  # every thread. Its recursion check then reads "the thread initialising this static is me" for
  # ANY two threads, and melondsds aborted on hardware with
  #     [orbis] libc++abi: __cxa_guard_acquire detected recursive initialization
  # 6.5 seconds into content load, with no recursive initialization anywhere in the module - it
  # was melonDS's renderer thread and the main thread contending on one static, which is the case
  # guards exist to handle. The number is baked into the PREBUILT libc++.a, so correcting the SDK
  # header fixes nothing; the three entry points have to be defined ahead of it. See that file.
  for _s in orbis_gl_forward.c orbis_abort_report.c orbis_profile.c orbis_thread_atexit.c orbis_cxa_guard.c orbis_cv_fix.cpp; do
    # ⚠ orbis_cv_fix REPLACES A MEMBER OF libc++.a AND SO MUST BE COMPILED THE SAME WAY THE CORES
    # ARE - libc++'s own headers first. It defines std::condition_variable's members, so a
    # different <condition_variable> than the cores see would be a different class.
    case "$_s" in
      *.cpp) _cc="$CXX_ORBIS -std=gnu++11" ;;
      *)     _cc="$CC_ORBIS" ;;
    esac
    $_cc -O2 -c -o "$WORK/${_s%.*}.o" "$HERE/$_s" \
      || { echo "build-cores: could not build $_s" >&2; exit 1; }
    _sup+=("$WORK/${_s%.*}.o")
  done
  llvm-ar rcs "$CORE_SUPPORT_LIB" "${_sup[@]}"
fi

# ⚠ SOME CORES NEED FLAGS THE RECIPE DOES NOT CARRY, and one needs its build type overruled.
#
# The recipe's build type is about the machine libretro-super was written for, not about this one.
# mupen64plus_next is GENERIC_GL there, and that turned out to be right for this console too -
# but only after the frontend grew an OpenGL context driver. Until then the flags below asked for
# paraLLEl-RDP over Vulkan, which was the only renderer that could run at all.
#
# ⚠ THAT IS NO LONGER TRUE AND THE FLAGS OUTLIVED IT. Measured on hardware, Shadows of the
# Empire: GLideN64 with the HLE RSP is 60.41 fps and 5.2 ms of work in a 16.7 ms frame;
# paraLLEl-RDP is 43 ms a frame. And the paraLLEl configuration does not even link here -
# HAVE_PARALLEL_RDP=1 drops libretro-common/glsm from the build while GLideN64's sources, which
# are compiled either way, still call glsm_ctl. It built on this machine only because a clone
# from an earlier GLideN64 run still had glsm.o lying in it; a fresh clone in CI reported
# "undefined symbol: glsm_ctl" and mupen64plus_next has never been in a release.
#
# So: no HAVE_PARALLEL_RDP, which is also what makes the patch tree's fallback choose
# RDP_PLUGIN_GLIDEN64 (see 0002, guarded on that same define), and no LLE, because the HLE RSP is
# what GLideN64 draws from - paraLLEl-RDP implements only the low-level entry point and pairs
# with an HLE RSP as a black screen.
#
# Anything listed here is built whatever its build type says. The flags are the recipe's own for
# that core, minus the ones platform=unix already sets.
core_make_flags() {
  case "$1" in
    # ⚠ FORCE_GLES3 IS THE ONE FLAG HERE THAT FOLLOWS THE FRONTEND. Without it the core's
    # `unix` arm leaves both GLES and GLES3 unset and takes its desktop-GL path (Makefile:96-103,
    # GL_LIB := -lGL - the library name is inert here, the harness links the objects itself).
    # GLideN64 then compiles its desktop shaders instead of its ES ones. Which of the two is
    # correct is not a property of this core: it is which frontend the .prx will be loaded by,
    # and a mismatch is refused by runloop.c before the renderer is ever reached.
    # ⚠ THE THREE FLAGS BACK ON THIS LINE ARE WHAT THE 60 fps RUN WAS BUILT WITH, and dropping them
    # is why N64 went black on 2026-09-20. d7ccfa43e (28 Aug) built this core with
    # HAVE_PARALLEL_RDP=1 HAVE_PARALLEL_RSP=1 LLE=1 and CORE-STATUS.md recorded the result on
    # hardware: 60 fps, GLideN64 + HLE RSP, 8.3M. 182e863ed (the same day, hours later) dropped all
    # three while fixing something else, and no console run followed - the core shrank to 5.7M and
    # every build since, ours and CI's, carried the smaller one. Measured on hardware 2026-09-20:
    # SIGSEGV at fault address 0x10 inside GBIInfo::loadMicrocode (GLideN64/src/GBI.cpp), with
    # gliden64 having already reported "GL 4.6 core ... fbEmulation 1". The console's own config
    # asks for rdp-plugin=gliden64 and rsp-plugin=hle, which is exactly what the 28 Aug run used,
    # so this is the build and not the selection.
    #
    # FORCE_GLES3 is NOT restored with them: it left on 2026-08-31 with the switch to desktop GL
    # over zink, which is a deliberate and tested change (aec5d30ec).
    mupen64plus_next) echo "HAVE_PARALLEL_RDP=1 HAVE_PARALLEL_RSP=1 LLE=1 HAVE_THR_AL=1 WITH_DYNAREC=x86_64$([[ $GL_FLAVOUR == es ]] && echo ' FORCE_GLES3=1')" ;;
    parallel_n64)     echo "HAVE_PARALLEL=1 HAVE_PARALLEL_RSP=1 HAVE_THR_AL=1 WITH_DYNAREC=x86_64" ;;
    # ⚠ TWO VARIABLES THIS CORE SPELLS DIFFERENTLY FROM THE REST, AND BOTH ARE PLATFORM FACTS.
    #
    # HAVE_PHYSICAL_CDROM=0: the harness's blanket HAVE_CDROM=0 above does nothing here, because
    # pcsx_rearmed gates the feature on its OWN variable and only defines -DHAVE_CDROM downstream
    # of it (Makefile:438). Left at its default 1, it compiles deps/libretro-common/cdrom/cdrom.c,
    # whose send-command call is written as an #if ladder over __linux__ / _WIN32 / __APPLE__ with
    # no #else - so on this console the `if (...)` vanishes and the compiler meets a bare `else`:
    #
    #     deps/libretro-common/cdrom/cdrom.c:894:7: error: expected expression
    #
    # Every console arm in Makefile.libretro already sets this to 0. It is passthrough to a HOST
    # CD device, which this console does not have.
    #
    # LIGHTREC_CUSTOM_MAP=0: the unix arm turns it on whenever `uname` says Linux (Makefile.libretro
    # :161) - a test about the BUILD machine, not the target - and it selects libpcsxcore/lightrec/
    # mem.c, which is Linux-only source: MAP_HUGETLB, MAP_HUGE_SHIFT and SYS_memfd_create, none of
    # which exist here.
    #
    #     libpcsxcore/lightrec/mem.c:51:15: error: use of undeclared identifier 'MAP_HUGETLB'
    #     libpcsxcore/lightrec/mem.c:82:25: error: use of undeclared identifier 'SYS_memfd_create'
    #
    # Turning it off is the same choice osx and every console but the Wii U make. What it costs is
    # the four mirrors of the emulated machine's RAM at 0x00000000/0x200000/0x400000/0x600000, which
    # lightrec then reaches through its lookup tables instead (DISABLE_MEM_LUTS=0 is already in the
    # recipe's flags). What it does NOT cost is the recompiler: the code buffer moves to
    # lightrec_plugin_init's own allocation, and patch 0001 gives that one a PS4 arm.
    pcsx_rearmed)     echo "HAVE_PHYSICAL_CDROM=0 LIGHTREC_CUSTOM_MAP=0" ;;
    # ⚠ FOUR VARIABLES, AND THE FIRST IS A CORRECTNESS BUG THAT COMPILES SILENTLY.
    #
    # BUILD_64BIT=1: the libretro backend's Makefile decides word size from the NAME of the
    # platform - `ifeq (,$(findstring 64,$(platform) $(TOOLSET)))` at Makefile:21 - and
    # `platform=unix` contains no "64", so it settles on 32 and emits -DSIZEOF_SIZE_T=4 with no
    # -DSCUMM_64BITS. The uname fallback that would have got this right sits in the `else` arm
    # that naming a platform explicitly skips. Nothing fails: ScummVM's Common::String, its
    # serializer and its savegame code just get told size_t is four bytes on a target where it is
    # eight. `Platform is unix 32bit` in the log is the only tell. This is x86_64.
    #
    # LITE=1: builds the engine set in backends/platform/libretro/lite_engines.list - SCUMM,
    # SCI, AGI, AGOS, Kyra, Sky, Sword 1/2, Gob, Saga, Tinsel and the rest of the classic
    # adventures, 32 of them. The full set is 2069 -> 8500 translation units, four times the
    # build for engines that are mostly not what anyone reaches for this core to play. It is
    # upstream's own supported subset and not a workaround; drop it the day the sweep has the
    # clock for the whole tree.
    #
    # FORCE_OPENGLNONE=1: the unix arm sets HAVE_OPENGL := 1 - DESKTOP GL, resolved at runtime by
    # GLAD - and this port has no desktop GL at all, only GLES 3.1 through zink. FORCE_OPENGLES2=1
    # is the other arm and may well be the better answer one day; the surface renderer is what
    # gets this core to a first working build, and libretro-graphics-surface.o is built either way.
    #
    # ⚠ USE_IMGUI=, AND THE EMPTY VALUE IS THE WHOLE POINT - USE_IMGUI=0 TURNS IT ON.
    # backends/module.mk:558 adds the ImGui objects under `ifdef USE_IMGUI`, which in make asks
    # whether the variable is NON-EMPTY, not whether it is true. Makefile.common:133 knows that
    # and rewrites a non-1 value to the empty string - but a variable set on the COMMAND LINE
    # outranks every assignment in a makefile, so USE_IMGUI=0 survives that line, stays non-empty,
    # and builds the whole of ImGui while -DUSE_IMGUI is correctly absent from the compile line.
    # Measured: the objects were there and the link failed exactly as it had before.
    #
    # ⚠ AND IT IS THE OTHER HALF OF FORCE_OPENGLNONE RATHER THAN A SEPARATE CHOICE.
    # ScummVM's ImGui layer is its developer debugger overlay and it draws through the OpenGL
    # backend, which the line above just turned off - so it is dead weight here whatever it does.
    # Left on it is also the ONLY thing that stopped this core linking:
    #
    #     undefined symbol: FT_GlyphSlot_Embolden      backends/imgui/misc/freetype/
    #     undefined symbol: FT_GlyphSlot_Oblique       imgui_freetype.cpp
    #
    # Both live in freetype's src/base/ftsynth.c, which dependencies.mk does NOT list among the
    # freetype objects it builds. That is invisible on a desktop, where sharedlibs_is_lib_available
    # finds a system -lfreetype and links the whole library; here nothing outside the sysroot is
    # linkable, every one of those probes answers "no", and the build gets exactly the object list
    # that file names. No engine asks for component_imgui, so nothing is lost.
    # ⚠ AND FORCE_OPENGLNONE FOLLOWS THE FRONTEND TOO, for the reason its paragraph gives: the
    # unix arm sets HAVE_OPENGL := 1, which is DESKTOP GL resolved at runtime by GLAD. Under a
    # GLES frontend there is no desktop GL to resolve against and the surface renderer is the only
    # answer. Under the desktop-GL one that ships, the unix arm's own default is the right one and
    # GLAD resolves through the frontend's proc-address exactly as it was written to.
    # ⚠ FORCE_OPENGLNONE=1 ON BOTH FLAVOURS, AND MAKING IT CONDITIONAL COST THE CORE ITS PICTURE.
    # ScummVM's own OpenGL backend draws through backends/graphics/opengl/pipelines/shader.cpp with
    # no vertex array object bound. That is legal in GLES2 and in a compatibility context, and it is
    # GL_INVALID_OPERATION in a core profile - which is what this port gives a core since
    # 2026-08-31. Measured on the console 2026-09-20, hundreds of times in one run:
    #
    #     GL ERROR: GL_INVALID_OPERATION on glad_glDrawArrays(0x0005, 0, 4)
    #       backends/graphics/opengl/pipelines/shader.cpp:100
    #
    # Sound, input and save games all worked; the screen stayed black. With the flag, ScummVM keeps
    # its software renderer and hands finished frames to the libretro video callback, which is how
    # this core was built until aec5d30ec made the flag follow the GL flavour - and it is the shape
    # every other 2D core here uses. A GL path for this core is a separate piece of work: it needs a
    # VAO bound around its draws, upstream, not a build flag.
    scummvm)          echo "BUILD_64BIT=1 LITE=1 FORCE_OPENGLNONE=1 USE_IMGUI= DEBUG_ALLOW_DIRTY_SUBMODULES=1" ;;
    *)                echo "" ;;
  esac
}

# ⚠ AND THE SAME FOR CMake CORES, WHERE THE RECIPE'S ARGUMENTS ARE WRITTEN FOR A LINUX DESKTOP.
#
# Appended after the recipe's own -D arguments, so these win.
#
# play: USE_GLES=ON. Left to its default, deps/Framework/build_cmake/FrameworkOpenGl decides GLES
# by platform name - Android, iOS, ARM, Emscripten - and this console is none of them, so it takes
# the desktop arm: find_package(GLEW), then a bundled glew-2.0.0 whose CMakeLists does
# find_package(OpenGL REQUIRED), which wants GLX. That is what stopped the core configuring:
#
#     Could NOT find OpenGL (missing: OPENGL_opengl_LIBRARY OPENGL_glx_LIBRARY OPENGL_INCLUDE_DIR)
#     deps/Dependencies/glew-2.0.0/CMakeLists.txt:20 (find_package)
#
# ⚠ IT IS NOT A WORKAROUND, IT IS THE TRUTHFUL ANSWER. This port has no desktop GL and no GLX; it
# has GLES 3.1 through zink, which is exactly the arm USE_GLES selects - no glew, no
# find_package(OpenGL), and GLESv2 on the link line. The variable is a CACHE BOOL, so a -D wins.
# ⚠ BUILD THE CORE'S TARGET, NOT `all` - A CMake TREE SHIPS PROGRAMS AS WELL AS THE CORE.
#
# Everything under the build directory is swept up for the link, and a source tree that also
# builds tools and test suites contributes their entry points. play, from `all`:
#
#     ld.lld: error: duplicate symbol: main
#       >>> .../CodeGen/CMakeFiles/CodeGenTestSuite.dir/tests/Main.cpp.o
#       >>> .../tools/NamcoSys147NANDTools/CMakeFiles/NamcoSys147NANDTools.dir/Main.cpp.o
#
# and the recipe already passes -DBUILD_TESTS=no, which those two did not honour. libretro CMake
# cores name their target <core>_libretro - the same convention this file already relies on for
# the .prx filename - so when that target exists it is the one to build, and `all` is the fallback
# for a core that names its target something else.
#
# ⚠ AND NO `grep -q` IN THE PIPELINE, for the reason this file already records at the retro_run
# check: grep -q exits on its first match, cmake gets SIGPIPE, and under `set -o pipefail` the
# PIPELINE fails even though the target was found. Written that way first, it answered `all` every
# time and the duplicate `main` above never went away.
cmake_build_target() { # -> the target to build, from $core and $cbuild in scope
  local targets
  targets="$(cmake --build "$cbuild" --target help 2>/dev/null)"
  if [[ "$targets" == *"... ${core}_libretro"$'\n'* ]]; then
    echo "${core}_libretro"
  else
    echo all
  fi
}

core_cmake_flags() { # core -> extra -D arguments, appended after the recipe's
  case "$1" in
    play) echo "-DUSE_GLES=ON" ;;
    # ⚠ THIS WAS -DUSE_GLES=ON FIRST, AND THAT ANSWERED THE WRONG QUESTION. The wall is
    # flycast's GL backend chain (CMakeLists.txt around line 220): `ANDROID OR USE_GLES` takes
    # GLES3 and never looks for a library, `elseif(USE_OPENGL)` calls find_package(OpenGL
    # REQUIRED), and on a Linux host that means libGLX and an X11 this SDK does not have.
    # USE_GLES=ON short-circuits the arm before it runs, so it configured and built - and then
    # died on hardware after 1856 frames:
    #
    #     fatal: signal 11 - SIGSEGV, si_code 1 (SEGV_MAPERR), fault address 0x54
    #     ... backtrace frame 0x800b2733a = retro_run+0x29a, the return address of
    #         `callq glsm_ctl` in `if (isOpenGL(config::RendererType)) glsm_ctl(UNBIND, nullptr)`
    #
    # ⚠ BECAUSE USE_GLES LEFT USE_OPENGL ON, AND USE_OPENGL IS WHAT PICKS THE DEFAULT RENDERER.
    # core/cfg/option.h:416 reads, in this order: USE_DX11, USE_DX9, `!defined(USE_OPENGL)` ->
    # Vulkan, else -> OpenGL. With USE_OPENGL defined the default RendererType is OpenGL, and
    # `#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES)` compiles a glsm_ctl BIND/UNBIND pair
    # into retro_run that fires whenever RendererType is OpenGL or OpenGL_OIT. The frontend had
    # negotiated Vulkan and retro_vk_context_reset had run, so glsm's rglgen table was never
    # resolved and every entry point in it was still null.
    #
    # ⚠ AND THE RENDERER THIS CONSOLE SHOULD USE IS VULKAN, NOT GLES, WHICH MAKES THE FIX THE
    # HONEST CONFIGURATION RATHER THAN A DODGE. GL here is Mesa's zink, which is a translation
    # layer ON TOP OF the same Vulkan; a GLES flycast would go through zink to reach the driver
    # the Vulkan renderer talks to directly. The Vulkan path is also the one already proven on
    # hardware - retro_vk_context_reset, 1856 frames presented, 16-31 ms a frame, GPU never
    # waiting. So: no GL at all.
    #
    # -DUSE_OPENGL=OFF does the whole job at once, and USE_GLES stays at its OFF default:
    #   - the find_package(OpenGL) arm is skipped, which is what USE_GLES was hired for;
    #   - HAVE_OPENGL and HAVE_OPENGLES go undefined, so the glsm_ctl calls in retro_run and the
    #     whole GL context_reset path are not compiled - the crash site ceases to exist rather
    #     than being null-checked;
    #   - core/rend/CMakeLists.txt and core/wsi/CMakeLists.txt drop the GL renderer, the GL WSI
    #     and glsm.c/glsym_es3.c;
    #   - and the RendererOption default becomes RenderType::Vulkan, so even a path that leaves
    #     it untouched now lands on the renderer this console actually has.
    # HAVE_OIT survives: every use of it that matters is `defined(HAVE_OIT) || defined(HAVE_VULKAN)
    # || defined(HAVE_D3D11)`, and USE_VULKAN is on.
    flycast) echo "-DUSE_OPENGL=OFF" ;;
    # ⚠ FOUR CAPABILITY STATEMENTS, AND -D IS THE ONLY LEVER THERE IS. melondsds pulls melonDS,
    # libretro-common, libslirp and zlib in with FetchContent, so their sources live under
    # build/_deps and only exist AFTER configure - the patch step below runs before that, from the
    # clone root, and cannot reach them. Anything wrong in a fetched dependency has to be turned
    # off at configure time or not at all.
    #
    #   ENABLE_OPENGL=OFF - it is what the configure decides on its own anyway (no GL library and
    #     no GL headers in the SDK, so HAVE_OPENGL comes out empty), but it decides too late.
    #     melonds-ds sets ENABLE_OGLRENDERER from ENABLE_OPENGL's DEFAULT before it fetches
    #     melonDS, and melonDS's own option() honours that normal variable - so the renderer's
    #     sources are already in the `core` target by the time HAVE_OPENGL is FORCEd off, and they
    #     compile without the include directory the same `if (HAVE_OPENGL)` would have added:
    #         .../src/PlatformOGL.h:14:10: fatal error: 'PlatformOGLPrivate.h' file not found
    #     Five files, and the header is right there in src/libretro. -D on the command line seeds
    #     the cache before that first set() reads it, which is early enough.
    #   ENABLE_JIT=OFF - melonDS's x64 recompiler catches its own page faults and resumes them by
    #     writing the saved program counter, which it reaches through a per-OS CONTEXT_PC macro:
    #         ARMJIT_Memory.cpp:214:34: error: no member named 'CONTEXT_PC' in '__ucontext'
    #     This SDK's ucontext is neither the Linux nor the BSD shape melonDS knows, and a console
    #     that maps nothing W+X would not run the recompiler even if it named the field right.
    #   HAVE_GETADDRINFO=1 - ⚠ ANSWERING A CONFIGURE CHECK BY HAND, WHICH THIS FILE OTHERWISE
    #     REFUSES TO DO, so here is the measurement. The check comes out EMPTY, libretro-common
    #     then takes its HAVE_SOCKET_LEGACY arm and declares a `struct addrinfo` of its own, and
    #     the SDK's netdb.h has already declared one:
    #         net_compat.h:263:8: error: redefinition of 'addrinfo'
    #     But getaddrinfo IS in libc.a, and it links - what it does not link against is the check's
    #     link line. libc's getaddrinfo drags in resolvconf.c, which calls sceNetGetDnsInfo, and
    #     that lives in libSceNet:
    #         ld.lld: error: undefined symbol: sceNetGetDnsInfo
    #         >>> referenced by resolvconf.c in archive .../lib/libc.a
    #     The CORE's link line below carries -lSceNet and the CHECK's does not, so the check is
    #     answering about a link nothing here performs. Reproduced by hand both ways: the same
    #     translation unit fails without -lSceNet and links with it.
    #     ⚠ AND ENABLE_NETWORKING=OFF IS NOT THE WAY OUT - it is not a configuration melonDS DS
    #     supports. src/libretro/CMakeLists.txt adds melonDS's src/net to the include path only
    #     inside `if (HAVE_NETWORKING)`, while ten of the core's own sources - libretro.cpp among
    #     them - include <Net.h> unconditionally, so turning it off costs the entry points:
    #         libretro.cpp:1:10: fatal error: 'Net.h' file not found
    #     ⚠ THE GENERAL FIX IS THE CHECK LINK LINE, NOT THIS -D. Putting -lSceNet (and
    #     -lSceUserService) into CMAKE_C_STANDARD_LIBRARIES above would make every core's checks
    #     answer about the link this harness actually performs. That changes what EVERY CMake core
    #     configures to, so it is written down here rather than done in passing.
    # ⚠ AND ENABLE_DYNAMIC STAYS ON, WHICH IS THE OPPOSITE OF WHAT ITS ERRORS SUGGEST. The
    # fetched libretro-common's dylib.c does not build here, and turning HAVE_DYNAMIC off to be
    # rid of it also turns off HAVE_NETWORKING_DIRECT_MODE, which is what puts melonDS's pcap
    # header on the include path - and the core's own net/net.cpp and platform/lan.cpp name
    # melonDS::AdapterData and PCAP_IF_* whether that mode is configured or not. dylib.c is
    # dropped from the source list by this core's patch instead; ps4/core-patches/melondsds
    # carries the reason.
    # ⚠ ENABLE_OPENGL IS WHY THE SHIPPING FRONTEND IS DESKTOP GL. melonDS DS's renderer asks for
    # RETRO_HW_CONTEXT_OPENGL_CORE 3.2 (src/libretro/render/opengl.cpp) - not GLES - so under a
    # GLES frontend the request is refused by runloop.c and the OFF above is the honest setting.
    # Under the desktop-GL one that context is exactly what the frontend provides, measured at
    # 3.3 core on hardware, so the renderer is built. The paragraph below about the renderer's
    # sources being in the `core` target before HAVE_OPENGL is FORCEd off still applies in the
    # OFF case and is why the -D has to be on the command line rather than left to configure.
    # ⚠ AND ON THE DESKTOP SIDE, DROPPING ENABLE_OPENGL=OFF IS NOT ENOUGH - MEASURED, IT FAILS
    # THE SAME WAY THE OFF CASE WOULD HAVE. With the flag simply removed, ENABLE_OPENGL takes its
    # ON default, melonDS's `core` target compiles GPU3D_TexcacheOpenGL.cpp and OpenGLSupport.cpp,
    # and every one of them dies on
    #     _deps/melonds-src/src/PlatformOGL.h:14:10: fatal error: 'PlatformOGLPrivate.h' not found
    # because cmake/ConfigureDependencies.cmake adds src/libretro to `core`'s include path only
    # inside `if (HAVE_OPENGL OR HAVE_OPENGLES)`, and HAVE_OPENGL comes from
    # `if (OpenGL_OpenGL_FOUND)` in ConfigureFeatures.cmake - a find_package(OpenGL) that cannot
    # succeed here because there IS no libGL to find. The build then reached the link and failed
    # on `undefined symbol: retro_vlog`, which is not a GL symbol at all: it is what is left when
    # the entire src/libretro object set is missing from a link that still has libslirp's stub.
    #
    # ⚠ SO HAVE_OPENGL IS ANSWERED BY HAND, and the measurement that justifies it is melonDS DS's
    # own comment at src/libretro/CMakeLists.txt:222:
    #     "OpenGL is deliberately not linked; every OpenGL function (even the ancient 1.0/1.1
    #      ones) is loaded at runtime through the frontend's get_proc_address."
    # The only thing find_package(OpenGL) would have contributed is OPENGL_INCLUDE_DIR, and that
    # is supplied below from the Mesa tree this port builds against. The check is asking "is there
    # a libGL to link against", and for this platform the correct answer is "no, and none is
    # needed" - which is a different answer from the one the check can give.
    #
    # ⚠ OPENGL_INCLUDE_DIR MUST BE NON-EMPTY. target_include_directories() with an empty string is
    # a hard CMake error, so if ORBIS_MESA_SRC is unset this stays on the ES arrangement rather
    # than configuring into a failure.
    melondsds)
      if [[ $GL_FLAVOUR == desktop && ${#MESA_INCLUDES[@]} -gt 0 ]]; then
        echo "-DHAVE_OPENGL=ON -DOPENGL_INCLUDE_DIR=$ORBIS_MESA_SRC/include -DHAVE_GETADDRINFO=1"
      else
        echo "-DENABLE_OPENGL=OFF -DHAVE_GETADDRINFO=1"
      fi ;;
    # ⚠ ORBIS IS NOT A VARIABLE CMake KNOWS - IT IS THE ONE THE PATCH BELOW READS. Panda3DS's
    # glad builds src/glad_glx.c for every non-Windows, non-Android, non-Apple system, and GLX
    # means <X11/X.h>, which this SDK does not have. CMAKE_SYSTEM_NAME is FreeBSD here and real
    # FreeBSD does have GLX, so keying the patch on that would be a lie about a whole platform;
    # this says what is actually true - the same thing -D__ORBIS__ on the compile line says.
    # ⚠ AND RENDERDOC OFF, WHICH IS A CAPABILITY STATEMENT RATHER THAN A WORKAROUND. Panda3DS
    # defaults ENABLE_RENDERDOC_API to ON, and third_party/renderdoc/renderdoc_app.h ends its
    # calling-convention chain in `#error "Unknown platform"` for anything that is not Windows,
    # Linux, FreeBSD or Apple. RenderDoc is a desktop GPU debugger that attaches over a loaded
    # .so; there is nothing on this console for it to attach to, so the honest configuration is
    # the one that does not compile its API at all.
    # ⚠ USE_SYSTEM_SDL2 TAKES SDL OUT OF THIS CORE'S SUBMODULES. Panda3DS/CMakeLists.txt:60 has the
    # option and :180-182 already does find_package(SDL2 CONFIG REQUIRED) + SDL2::SDL2, so the whole
    # switch is this flag plus a prefix on CMAKE_FIND_ROOT_PATH above. Without the prefix the option
    # turns a working build into a configure error, which is why the two changes are one commit.
    trident) echo "-DORBIS=ON -DENABLE_RENDERDOC_API=OFF -DUSE_SYSTEM_SDL2=ON" ;;
    # ⚠ WITHOUT THIS THE CORE HAS NO LANGUAGE RUNTIME AT ALL, AND IT IS A SEGFAULT RATHER
    # THAN A MISSING FEATURE. BUILD_STATIC defaults ON only for ANDROID, EMSCRIPTEN, the 3DS, the
    # Switch and BAREMETALPI (CMakeLists.txt:28); CMAKE_SYSTEM_NAME is FreeBSD here, so it came
    # out OFF and TIC-80 built its script backends as SEPARATE SHARED OBJECTS for a frontend to
    # dlopen. Nothing dlopens anything in a .prx.
    #
    # OFF also leaves TIC_RUNTIME_STATIC undefined, and src/script.c puts the WHOLE Scripts[]
    # initialiser behind it - so the table is all NULL, tic_add_script() is never called, and
    # tic_get_script() falls through to its last line:
    #
    #     static const tic_script empty;          // zero-filled: every function pointer NULL
    #     return *Scripts ? *Scripts : &empty;
    #
    # tic_core_tick then runs tic_init_vm(core, code, &empty), which calls config->init - a null
    # function pointer - for EVERY cart. Measured on hardware: SIGSEGV, SEGV_MAPERR, fault
    # address 0x28 at the `callq *0x28(%rax)` that ends retro_run, %rax = core->currentScript,
    # 0x28 = tic_script::close. -flto (TIC-80 puts it in CMAKE_C_FLAGS_RELEASE itself) had turned
    # the guaranteed null call into `unreachable` and erased the `if(core->currentVM)` guard and
    # the whole tail of tic_core_tick with it, so the crash landed one call EARLIER than the
    # source suggests. The same core.c at -O3 without LTO still emits the guard.
    #
    # ⚠ SO THE FIX IS THE CONFIGURATION, NOT A NULL CHECK. Guarding the deref would only move
    # the failure to config->init being null a few lines later; a TIC-80 with no script backend
    # cannot run a cart at all. ON links lua+luaapi into tic80core and defines both
    # TIC_RUNTIME_STATIC and TIC_BUILD_WITH_LUA, which is what puts Lua in Scripts[].
    #
    # ⚠ AND WASM, BECAUSE THE CARTS THIS CONSOLE WILL BE FED ARE NOT ALL LUA. BUILD_WITH_WASM
    # defaults to BUILD_WITH_ALL, which is OFF, so a plain BUILD_STATIC build understands Lua and
    # nothing else. Every cart written in Nim, C, Rust or Zig - all four of TIC-80's own
    # templates/ trees - compiles to a wasm3 module and is stored in the cart as CHUNK_BINARY
    # (type 19); templates/nim/demo/bunny.tic is 14401 bytes of it. Those carts do not crash
    # without this, tic_get_script falls back to *Scripts and Lua reports a syntax error, but a
    # core that cannot open four of the five templates upstream ships is not finished. wasm3 is
    # vendored (vendor/wasm3) and portable C.
    tic80) echo "-DBUILD_STATIC=ON -DBUILD_WITH_WASM=ON" ;;
    *)    echo "" ;;
  esac
}

# ⚠ THE OBJECT SWEEP BELOW HAS NO ARCHIVE SEMANTICS, AND SOME TREES CARRY A LIBRARY TWICE.
#
# A real link hands ld a few objects and then some .a files, and an archive member is pulled in
# ONLY if it still resolves something undefined. This harness links every .o under the tree
# directly, which is what makes a partial `-k` build collectable - and it also means a second,
# unused copy of a library stops being lazy and becomes a duplicate definition.
#
# flycast: the core target compiles core/deps/lzma (the full 7-Zip SDK, for .7z ROMs) and also
# links chdr-static, whose own tree builds core/deps/libchdr/deps/lzma-24.05 into a static
# `lzma`. Eleven of those sources overlap and seven of them collide -
#
#     ld.lld: error: duplicate symbol: LzmaDec_DecodeToDic
#       >>> .../CMakeFiles/flycast_libretro.dir/core/deps/lzma/LzmaDec.c.o
#       >>> .../core/deps/libchdr/deps/lzma-24.05/CMakeFiles/lzma.dir/src/LzmaDec.c.o
#
# 57 symbols over Alloc, Delta, LzFind, Lzma86Dec, LzmaDec, LzmaEnc and Sort.
#
# ⚠ DROPPING THE ARCHIVE'S COPY IS NOT A COIN TOSS - IT IS WHAT UPSTREAM'S OWN LINK DOES. The
# core's objects come first on every real flycast link, so they define those symbols before lld
# ever opens lzma.a, and not one of those members is extracted on Linux or Android either. Keeping
# the other side would be the deviation.
#
# ⚠ AND THIS IS PER-CORE ON PURPOSE, NOT A GENERAL "SAME BASENAME WINS" RULE. The sweep already
# de-duplicates two targets that built one source list side by side (the zlib/zlibstatic shape
# noted below); this is the other shape - two DIFFERENT vendored copies of one upstream library,
# in different directories, at different versions - and there is no way to tell it apart from two
# genuinely unrelated files that happen to share a name without knowing the tree.
# ⚠ ONE FILE, AND IT IS NOT A HEADER - IT IS A PLAIN TEXT FILE CALLED `version`.
#
# scummvm vendors libretro-deps and puts that directory on the include path with -I. libmad ships a
# file named `version` holding the string "0.15.1b". libc++'s <cstddef> includes <version>, `-I`
# outranks `-isystem`, and the compiler therefore parses a version number as C++:
#
#     .../deps/libretro-deps/libmad/version:1:1: error: expected unqualified-id
#         1 | 0.15.1b
#
# 346 objects compiled, Tables.o did not, and the link reported one undefined symbol -
# MT32Emu::Tables::getInstance() - which says nothing about the cause. Measured 2026-09-20 with
# clang 23.1.1; upstream moved to a tree that fetches these deps and CI's older clang did not
# include <version> from that header.
#
# It cannot be a patch in the registry: deps/ is fetched by the core's own build and is not in
# scummvm's git, so `git apply` has nothing to apply against. Nothing includes the file either -
# libmad's own version macros live in version.h - so removing it costs nothing and restores a core
# that has been in the index since August.
core_pre_build_fixups() { # core, source dir, build dir -> remove what cannot be patched
  case "$1" in
    scummvm)
      local _deps="$2/backends/platform/libretro/deps/libretro-deps"
      local _v="$_deps/libmad/version"
      # ⚠ THE DEPS ARE FETCHED WHILE make PARSES, SO THE DELETE HAS TO HAPPEN BETWEEN TWO make RUNS.
      # dependencies.mk calls configure_submodules.sh from a $(shell ...) at parse time, so the tree
      # does not exist before the build and IS restored by it: that script resets a submodule whose
      # `git diff` is not empty, which a deleted file makes it. `make -n` parses the makefile -
      # configuring the submodules - and compiles nothing, which is the gap this needs.
      #
      # ⚠ AND THE RESET IS THEN DECLINED BY ITS OWN SWITCH. DEBUG_ALLOW_DIRTY_SUBMODULES=1 is the
      # script's fourth argument; with it the dirty tree is left alone and the deletion survives the
      # real build's own parse. That flag is in scummvm's core_make_flags for the same reason.
      ( cd "$3" && make -n DEBUG_ALLOW_DIRTY_SUBMODULES=1 >/dev/null 2>&1 ) || true
      if [[ -f "$_v" && ! -d "$_v" ]]; then
        rm -f "$_v"
        echo "   note: removed libmad's plain-text 'version' file, which shadows <version>"
      fi
      ;;
  esac
}

core_object_excludes() { # core -> find(1) path globs whose objects must not be linked
  case "$1" in
    flycast) echo '*/libchdr/deps/lzma-24.05/*' ;;
    *)       echo "" ;;
  esac
}

# ⚠ A PER-CORE WALL-CLOCK CAP, BECAUSE ONE CORE MUST NOT SPEND THE WHOLE SHARD'S BUDGET.
#
# Run 32944175297, shard 0: frodo finished at 07:45:37 and the NEXT line in the log is at
# 08:43:01. kronos held one `make` open for 57 minutes, the runner was reclaimed underneath the
# job ("The runner has received a shutdown signal"), and fourteen other cores in that shard - and
# the publish job behind them - were lost to one core that would not stop.
#
# ⚠ THE NUMBER COMES FROM THE MEASUREMENT, NOT FROM TASTE. Timing every core in all eight shards
# of that run (the gaps between consecutive report lines) puts the slowest SUCCESSFUL core at
# mednafen_saturn, 831s. Next behind it: same_cdi 204s, mame2003 105s, puae 99s. The slowest
# FAILING core that failed honestly was mame2015 at 245s. So the whole recipe fits under ~14
# minutes per core, with one core defining that ceiling on its own.
#
#     1500s = 25 min = 1.8x mednafen_saturn.
#
# The headroom is for a slower runner and a cold clone, not for a second mednafen_saturn - and it
# is still 1/2.3 of what kronos spent. --core-timeout 0 turns it off for a hand-run build.
#
# ⚠ AND IT KILLS THE PROCESS GROUP, NOT ONLY THE CHILD. `make -j4` leaves clang++ processes
# behind: the same log ends with the runner reaping "orphan process: pid (6929) (make)" and three
# stray clang++. GNU timeout WITHOUT --foreground puts itself and the command in a fresh process
# group and signals the whole group on expiry; with --foreground it signals the command alone.
# Measured here against a fake Makefile whose recipe backgrounds a `sh -c sleep 300`:
#
#     plain timeout        -> rc=124, 0 survivors
#     timeout --foreground -> rc=124, 3 survivors
#
# So: no --foreground, ever, and -k to follow the TERM with a KILL for anything that ignores it.
#
# ⚠ AND THE SAME NEW PROCESS GROUP HAS TO BE KILLED BY HAND WHEN THE *RUNNER* CANCELS US. That
# group is what insulates make from a signal aimed at this script's group - which is the whole
# point on expiry and exactly wrong on a cancel, where make would be left running until the
# runner's own orphan reaper found it. So the pid is written down while the command runs and
# on_signal() below kills its group. Backgrounding it and waiting is not decoration either: bash
# defers a trap until the current FOREGROUND command returns, so a script sitting in a 25-minute
# `make` would not run its handler until that make was done.
CORE_DEADLINE=0
CAPPED_PID_FILE=""
capped() { # capped <cmd>... - run it inside what is left of this core's budget
  if [[ "$CORE_TIMEOUT" -eq 0 ]]; then "$@"; return; fi
  local left=$(( CORE_DEADLINE - SECONDS ))
  [[ "$left" -gt 0 ]] || return 124
  timeout -k "$CORE_TIMEOUT_KILL" -s TERM "$left" "$@" &
  local tpid=$! rc
  printf '%s\n' "$tpid" > "$CAPPED_PID_FILE"
  wait "$tpid"; rc=$?
  : > "$CAPPED_PID_FILE"
  return "$rc"
}
# ⚠ THE GUARD IS pgid == pid, AND IT IS NOT PARANOIA - THIS IS `kill` ON A NEGATIVE NUMBER. GNU
# timeout makes itself the LEADER of the group it creates, so its pgid equals its pid; a pid that
# has been recycled into something else almost never satisfies that, and the file is emptied the
# moment each capped command returns.
# shellcheck disable=SC2329  # run from the traps below, which shellcheck cannot follow
kill_capped() {
  local p g
  p="$(cat "$CAPPED_PID_FILE" 2>/dev/null)" || return 0
  [[ "$p" =~ ^[0-9]+$ ]] || return 0
  g="$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' ')"
  [[ "$g" == "$p" ]] || return 0
  kill -TERM "-$g" 2>/dev/null
  sleep 2
  kill -KILL "-$g" 2>/dev/null
  : > "$CAPPED_PID_FILE"
}
# 124 is timeout's own verdict; 128+9 is what it reports when -k had to escalate to SIGKILL.
timed_out() { [[ "$1" -eq 124 || "$1" -eq 137 ]]; }

MANIFEST="$OUT/cores.manifest"
: > "$MANIFEST.new"
CAPPED_PID_FILE="$WORK/.capped.pid"
: > "$CAPPED_PID_FILE"

# ⚠ MERGE ON THE WAY OUT, NOT AT THE END OF THE LOOP. A sweep of 162 cores takes hours and the
# first one was stopped partway through: 64 cores built, every one of them missing from the
# manifest, because the merge was the last statement in the file. Work that is done but unrecorded
# gets done again. A trap records it however the run ends.
#
# MERGE and not replace, too: building one core must not delete the record of the other hundred.
# shellcheck disable=SC2329  # run from the traps below, which shellcheck cannot follow
merge_manifest() {
  [[ -s "$MANIFEST.new" ]] || { rm -f "$MANIFEST.new"; return; }
  if [[ -f "$MANIFEST" ]]; then
    awk -F'\t' 'NR==FNR{seen[$1]=1; print; next} !($1 in seen)' "$MANIFEST.new" "$MANIFEST" \
        | sort > "$MANIFEST.merged"
    mv "$MANIFEST.merged" "$MANIFEST"
  else
    sort "$MANIFEST.new" > "$MANIFEST"
  fi
  rm -f "$MANIFEST.new"
  # ⚠ THE COUNT IS PRINTED HERE AND NOWHERE ELSE. It used to be the last line of the file, which
  # runs BEFORE an EXIT trap - so it read a manifest that had not been written yet and reported
  # zero on a run that had just built a core.
  echo "== manifest: $MANIFEST ($(wc -l < "$MANIFEST" 2>/dev/null || echo 0) cores recorded)"
}
# ⚠ THE GUARD IS NOT PARANOIA, IT IS THE COST OF BEING WRONG. This is an `rm -rf` whose path
# comes from field two of a recipe file. A blank or `.` there would make $src the work directory
# itself - the clones, the manifest, liborbis-retro-common.a, and $OUT with every .prx already
# built in this run. So it deletes only a non-empty child of $WORK, never $WORK, never $OUT.
CLONE_TO_DROP=""
drop_clone() {
  local victim="$CLONE_TO_DROP"
  CLONE_TO_DROP=""
  [[ -n "$victim" && -d "$victim" ]] || return 0
  [[ "$victim" == "$WORK/"?* ]] || return 0
  [[ "$victim" != *"/."* ]] || return 0
  [[ "$victim" != "$OUT" && "$OUT" != "$victim/"* ]] || return 0
  rm -rf "$victim"
}

# shellcheck disable=SC2329  # run from the traps below, which shellcheck cannot follow
on_exit() { drop_clone; merge_manifest; }

# ⚠ A SIGNAL HAS TO END THE RUN, NOT JUST RUN THE HANDLER AND CARRY ON. `trap on_exit TERM` does
# NOT stop the script: bash runs the handler and resumes at the next statement. Run 32944175297
# shard 0 shows exactly what that costs. The runner's SIGTERM killed kronos's make, on_exit
# deleted the kronos clone and merged the manifest - and then the loop RESUMED, found no objects
# in a directory that had just been removed ("find: '/mnt/ps4-cores/libretro-kronos': No such
# file or directory"), and recorded `kronos COMPILE` for a core it never finished compiling.
# Then it went on to clone mame2003_plus and recorded `mame2003_plus CLONE` for a clone the
# cancel interrupted. Two fabricated verdicts, both of which read as broken cores.
# shellcheck disable=SC2329  # run from the traps below, which shellcheck cannot follow
on_signal() { # on_signal <name> <exit status>
  trap - EXIT INT TERM
  echo "build-cores: caught SIG$1 - stopping, the results so far stand" >&2
  kill_capped
  on_exit
  exit "$2"
}
trap on_exit EXIT
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM

printf '%-24s %-9s %-9s %-8s %s\n' CORE RESULT SIZE COMMIT NOTE
printf '%-24s %-9s %-9s %-8s %s\n' ------------------------ --------- --------- -------- ----

N_OK=0; N_FORK=0; N_BAD=0; N_SKIP=0; FAILED=()
report() { # core result size commit note
  printf '%-24s %-9s %-9s %-8s %s\n' "$1" "$2" "$3" "$4" "$5"
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >> "$MANIFEST.new"
  case "$2" in
    OK)   N_OK=$((N_OK + 1)) ;;
    FORK) N_FORK=$((N_FORK + 1)) ;;   # built on purpose and deliberately not written
    SKIP) N_SKIP=$((N_SKIP + 1)) ;;   # not in the recipe, or a build type this port cannot use
    DROP) N_SKIP=$((N_SKIP + 1)) ;;   # deliberately not offered - see PS4_CORE_DROP
    *)    N_BAD=$((N_BAD + 1)); FAILED+=("$1($2)") ;;
  esac
}

# ⚠ PS4_CORE_DROP IS ABOUT THE MENU, NOT ABOUT THE BUILD.
#
# Everything else that does not reach the index failed to get there. These built fine and are
# withheld anyway, because a core list is a recommendation: every name in it reads as a choice
# somebody vouched for, and a new user picks by name.
#
# mednafen_psx is upstream Beetle PSX with none of this port's work - no ORBIS platform arm, no
# ps4/orbis_lightrec_mem.c, so no executable code buffer and no recompiler. It runs the MIPS
# interpreter, which was measured at ~38% of realtime on Spyro 3 while the fork it sits beside
# holds full speed. Two entries a letter apart, one of them slow for a reason no menu can show.
# PS4_CORE_FORKS already stops it OVERWRITING mednafen_psx_hw; this stops it being offered.
#
# swanstation WAS withheld here from the first sweep until 2026-08-31, with the note "remove the
# name here the day it boots a game". That day came: it runs, and the maintainer played through a
# level at 2x upscale with 2xMLAA at 30-90 fps, then at 32x SSAA. The last fault was not the core's
# at all - src/common/page_fault_handler.cpp has arms for __linux__/__ANDROID__/__APPLE__/__FreeBSD__
# and none of them is true here (libc++'s __config #undefs __FreeBSD__), so fastmem's handler could
# never install, its LUT was never allocated, and the recompiler baked a null base into every block.
# Patch 0007 turns fastmem off where its handler cannot exist. See ps4-mesa-docs for the account.
#
# ⚠ ONE FAILURE FROM THAT DAY IS STILL UNEXPLAINED: after several minutes and three graphics-context
# resets, the GPU VA arena refused a 2 MiB request. It has not reproduced across six resets since,
# and orbis-drm now reports the arena's shape every 5 s and at any failure, so the next occurrence
# names itself. It is offered anyway - it is now a better PlayStation core than several already in
# the list, and mednafen_psx_hw stays beside it.
#
# play is the PlayStation 2 core, and it is withheld for a different reason: it WORKS and it is
# too slow to be worth anyone's time. Measured on hardware, Grand Theft Auto III: 4-12 fps, with
# CPS2VM::UpdateEe taking 93% of a 178 ms frame. Play! runs EE, both vector units and the IOP in
# one thread, so the other five Jaguar cores cannot help. Offering it would cost every user who
# tries it an hour and teach them this port is slow. It is kept building because the four patches
# under it are real platform findings - see ps4-mesa-docs - and because PS5 changes the arithmetic.
#
# ⚠ Dropping a core does not remove what is already published. The publish job prunes bucket
# objects the new index does not name, so the removal happens on the next full run - and only a
# full run, because a subset run publishes nothing.
core_dropped() { # core -> 0 if this core is deliberately withheld
  case " ${PS4_CORE_DROP-mednafen_psx play} " in *" $1 "*) return 0 ;; esac
  return 1
}

for core in "${CORES[@]}"; do
  CORE_DEADLINE=$(( SECONDS + CORE_TIMEOUT ))
  if core_dropped "$core"; then
    report "$core" DROP - - "withheld on purpose - PS4_CORE_DROP"
    continue
  fi
  # ⚠ REFUSED RATHER THAN BUILT AND SHIPPED WRONG. Play!'s bundled glew is GLX-only: it includes
  # <GL/glx.h> and resolves through glXGetProcAddress, and this Mesa is built -Dglx=disabled on a
  # console with no X server. The core is on GLES here through USE_GLES=ON, and there is nothing
  # to switch it to for the desktop frontend - which, since RTRG00001 went away, is the only one
  # that ships. Building it into the desktop set would produce a .prx that looks like the others
  # and cannot get a context.
  if [[ "$GL_FLAVOUR" == desktop && "$core" == play ]]; then
    report "$core" SKIP - - "GLES only - bundled glew needs GLX (see --gl in the header)"
    continue
  fi
  line="$(recipe_line "$core")"
  [[ -n "$line" ]] || { report "$core" SKIP - - "not in the recipe"; continue; }
  read -r _name dir url branch _fetch buildtype makefile subdir _rest <<<"$line"

  # GENERIC_GL wants an OpenGL context this port does not have. CMAKE is driven through the
  # generated toolchain file above. Unless core_make_flags names the core - see the comment there
  # for why the recipe's build type is not the last word on whether a core can render here.
  makeflags="$(core_make_flags "$core")"
  [[ "$buildtype" == GENERIC || "$buildtype" == CMAKE || -n "$makeflags" ]] \
    || { report "$core" SKIP - - "build type $buildtype"; continue; }

  # Whatever the previous core left behind goes now, before this one's clone lands beside it.
  drop_clone

  src="$WORK/$dir"
  [[ $DROP_CLONES -eq 1 ]] && CLONE_TO_DROP="$src"
  if [[ ! -d "$src/.git" ]]; then
    rm -rf "$src"
    # Capped too, and not only the make: the log gives no way to tell which of the two ate
    # kronos's 57 minutes, because a quiet clone prints nothing until it is done.
    capped git clone -q --depth 1 --recursive -b "$branch" "$url" "$src" 2>"$WORK/$core.clone"
    rc=$?
    if timed_out "$rc"; then
      report "$core" TIMEOUT - - "clone ran past ${CORE_TIMEOUT}s"
      continue
    elif [[ "$rc" -ne 0 ]]; then
      report "$core" CLONE - - "$(tail -1 "$WORK/$core.clone" | cut -c1-46)"
      continue
    fi
  elif [[ $UPDATE -eq 1 ]]; then
    git -C "$src" fetch -q --depth 1 origin "$branch" 2>>"$WORK/$core.clone" || true
  fi

  # ⚠ RESET THEN PATCH, EVERY TIME, so a build is a function of (upstream ref, patch tree) and
  # nothing else. --keep opts out for the edit-compile loop, where re-applying a patch that is
  # already applied would fail and reverting local edits would be infuriating.
  npatch=0
  if [[ $KEEP -eq 0 ]]; then
    git -C "$src" reset -q --hard "origin/$branch" 2>/dev/null \
      || git -C "$src" reset -q --hard 2>/dev/null || true
    git -C "$src" clean -qfd 2>/dev/null || true
    # ⚠ NEITHER reset NOR clean REACHES INTO A SUBMODULE, AND THAT MAKES A BUILD UNREPEATABLE.
    #
    # `git reset --hard` in a superproject restores the RECORDED COMMIT of each submodule, not the
    # files inside one, and `git clean -fd` skips them entirely. Play! keeps deps/Framework and
    # deps/Dependencies as submodules, so an edit made inside either survives every reset - which
    # is how a patch that contained no changes at all appeared to work: the file it was supposed to
    # change had been edited by hand and nothing ever put it back. `git diff` in the superproject
    # records such an edit as `-Subproject commit <sha>` / `+Subproject commit <sha>-dirty` and
    # NOTHING ELSE, so the patch was a one-line no-op that git apply later refused outright.
    #
    # ⚠ A PATCH THAT TOUCHES A SUBMODULE HAS TO BE GENERATED FROM INSIDE IT:
    #     git -C deps/<sub> diff --src-prefix=a/deps/<sub>/ --dst-prefix=b/deps/<sub>/
    # git apply from the clone root then finds the file by path, which is all it needs.
    git -C "$src" submodule foreach -q --recursive \
        'git reset -q --hard 2>/dev/null; git clean -qfd 2>/dev/null' 2>/dev/null || true
    # ⚠ BOTH TREES, IN THIS ORDER: the kit's registry, then this frontend's own. See the block
    # beside PATCHES above for why the order is fixed. A tree that is empty or absent is skipped, and
    # if --patches happens to name this frontend's own tree it is applied once, not twice - the
    # second pass would fail on an already-applied hunk and read as a broken patch.
    ptree_seen=""
    for ptree in "$PATCHES" "$LOCAL_PATCHES"; do
      [[ -n "$ptree" && -d "$ptree/$core" ]] || continue
      ptree_real="$(cd "$ptree" && pwd -P)"
      case " $ptree_seen " in *" $ptree_real "*) continue ;; esac
      ptree_seen="$ptree_seen $ptree_real"
      for p in "$ptree/$core"/*.patch; do
        [[ -e "$p" ]] || continue
        if git -C "$src" apply --whitespace=nowarn "$p" 2>>"$WORK/$core.patch"; then
          npatch=$((npatch+1))
        else
          report "$core" PATCH - "$(git -C "$src" rev-parse --short HEAD)" "$(basename "$p") would not apply"
          npatch=-1; break 2
        fi
      done
    done
  fi
  [[ $npatch -lt 0 ]] && continue
  commit="$(git -C "$src" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  [[ $npatch -gt 0 ]] && commit="$commit+$npatch"

  bdir="$src/${subdir:-.}"; [[ -d "$bdir" ]] || bdir="$src"

  # ⚠ THE OBJECTS ARE NOT NECESSARILY UNDER THE BUILD DIRECTORY, and assuming they were cost
  # three cores a wrong verdict. gearboy builds from platforms/libretro with sources named
  # ../../src/*.cpp, so `$(SOURCES_CXX:.cpp=.o)` puts every object in src/ - one level ABOVE the
  # directory make ran in. Searching only there found one stray object, the link failed on the
  # core's own classes, and it read as a core that will not compile. It compiles fine.
  #
  # So the clone root is the search root, both for the clean and for the collection.
  [[ $KEEP -eq 0 ]] && find "$src" -name '*.o' -type f -delete 2>/dev/null

  # ⚠ HAVE_CDROM=0, AND IT IS A CORRECTNESS ARGUMENT RATHER THAN A CONVENIENCE.
  #
  # It gates passthrough to a HOST CD device - a real drive the frontend opens by path. This
  # console has none, so the feature could not work here whatever it linked. Left on, it also
  # adds a `cdrom` member to libretro_vfs_implementation_file, so the flag decides a STRUCT
  # LAYOUT shared between the core's objects and anything else handling that type. Seven cores
  # so far fail with `undefined symbol: cdrom_lba_to_msf` - their vfs is built expecting the
  # member while cdrom.c never joins the source list - and satisfying that from a shared archive
  # would put two layouts of one struct in a single link. That is silent and much worse than a
  # missing symbol. Turning it off makes both sides agree and loses nothing that exists here.
  if [[ "$buildtype" == CMAKE ]]; then
    # ⚠ FIELD 8 MEANS SOMETHING ELSE HERE. For a GENERIC core it is a SOURCE subdirectory to run
    # make in; for a CMAKE core it is a BUILD directory that does not exist yet - "build" for all
    # of them but tic80, which says "builddir". So $bdir above is not the answer and is not used.
    cbuild="$src/${subdir:-build}"

    # ⚠ A STALE CMakeCache.txt SURVIVES `git clean -fd` AND SILENTLY PINS THE OLD FLAGS.
    # Every core here gitignores its build directory, and clean does not touch ignored paths
    # without -x. CMAKE_CXX_FLAGS_INIT is only consulted on the FIRST configure, so a cache left
    # from a previous run keeps the flags that run was given: correcting the toolchain file and
    # rebuilding changed nothing, twice, and the compiler errors were identical each time -
    # which reads as a fix that does not work rather than a fix that was never applied.
    # RESET THEN CONFIGURE, for the same reason the patch loop resets before it patches.
    [[ $KEEP -eq 0 ]] && rm -rf "$cbuild"

    # ⚠ THE RECIPE'S ARGUMENTS ARE NOT ALL CMake ARGUMENTS, AND TWO OF THEM WOULD UNDO THIS FILE.
    #
    #   ishiiruka  -DCMAKE_CXX_COMPILER=g++-7 -DCMAKE_C_COMPILER=gcc-7
    #   flycast    HAVE_OIT=1
    #
    # The first pair names a HOST compiler and would build a Linux core with a PS4 toolchain file
    # attached, which is not a failure until the link. The second is a make variable that wandered
    # into a CMake line: cmake reads a bare word as a source directory, so it would silently
    # configure the wrong tree. Only -D arguments are passed, and not those two.
    cargs=()
    # shellcheck disable=SC2086  # the recipe's tail is a list of arguments and must word-split
    for a in $_rest; do
      a="${a//\"/}"
      case "$a" in
        -DCMAKE_C_COMPILER=*|-DCMAKE_CXX_COMPILER=*|-DCMAKE_TOOLCHAIN_FILE=*) ;;
        -D*) cargs+=("$a") ;;
        *) ;;
      esac
    done
    # shellcheck disable=SC2086  # a list of -D arguments, and must word-split
    for a in $(core_cmake_flags "$core"); do cargs+=("$a"); done

    # ⚠ Unix Makefiles EXPLICITLY, EVEN WHERE ninja IS INSTALLED. Two reasons, both about this
    # harness rather than about taste: `-k` past a failure is what leaves a partial build's objects
    # on disk for the collection below, and the object layout under CMakeFiles/<target>.dir is what
    # the exclusions there are written against. A generator chosen by whatever the runner happens
    # to have installed is a build that differs between machines for no stated reason.
    # ⚠ pkg-config IS A HOST PROGRAM AND IT ANSWERS WITH HOST PATHS. CMAKE_FIND_ROOT_PATH keeps
    # find_library and find_path inside the sysroot, and has no say over what pkg-config reports:
    # yaps2's configure printed `Found Freetype: /usr/lib/libfreetype.so` and `Found WebP:
    # /usr/include` - this desktop's, for a console build. That is the same accident as the GLES
    # headers above, one layer out, and it ends in a core that links a host shared object.
    # PKG_CONFIG_LIBDIR REPLACES the default search path rather than adding to it, so pointing it
    # at the SDK means pkg-config finds what the SDK ships and otherwise finds nothing.
    ( export PKG_CONFIG_LIBDIR="$TOOLCHAIN/lib/pkgconfig${ORBIS_PORTLIBS_DIR:+:$ORBIS_PORTLIBS_DIR/lib/pkgconfig}" \
             PKG_CONFIG_SYSROOT_DIR="$TOOLCHAIN" \
      && capped cmake -S "$src" -B "$cbuild" -G "Unix Makefiles" \
          -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" -DCMAKE_BUILD_TYPE=Release \
          -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
          -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "${cargs[@]}" \
      && capped cmake --build "$cbuild" -j"$JOBS" --target "$(cmake_build_target)" -- -k \
      ) >"$WORK/$core.log" 2>&1
    rc=$?
  else
    # $makeflags is a list of make variables and must word-split - hence the disable below.
    # shellcheck disable=SC2086
    # ⚠ ARCH IS TOLD, NOT ASKED, AND WITHOUT THIS THE HOST DECIDES THE TARGET. Core Makefiles read
    # `ARCH = $(shell uname -m)` (mupen64plus_next/Makefile:63 is one) and then key real build
    # decisions off it. On an x86_64 Linux runner the answer happens to match the target and nothing
    # shows; on an Apple Silicon Mac it is arm64, and two cores break in two different ways:
    #
    #   mupen64plus_next  its `ifeq ($(ARCH), x86_64)` arm never fires, so ASFLAGS stays at the
    #                     32-bit default and nasm refuses the 64-bit dynarec assembly outright:
    #                     "linkage_x64.asm:162: error: instruction not supported in 32-bit mode".
    #   pcsx_rearmed      libchdr turns on -DZ7_LZMA_DEC_OPT and adds Asm/arm64/LzmaDecOpt.o for
    #                     aarch64 (Makefile:339-341), which removes LZMA's C decoder in favour of
    #                     an arm64 object nothing assembles for this target:
    #                     "undefined symbol: LzmaDec_DecodeReal_3".
    #
    # Both measured 2026-09-20 on this host with nasm 3.02 installed, so neither was a missing
    # assembler. This is the same family as flycast baking the host's page size into a cross build:
    # the host leaking into a decision that belongs to the target. A variable on make's command line
    # overrides `ARCH = $(shell ...)` inside the Makefile, which is why it goes here and not in
    # core_make_flags() - a core that wants something else can still override it there.
    # ⚠ AND TWO CORES MUST NOT BE TOLD. mame and hbmame do `ifneq ($(ARCH),) ... ARCH :=` with the
    # comment "GENIE makefiles use this variable for something else, unset if set" (mame.mk:48-55,
    # hbmame.mk:48-55, and mame.mk:20 exports it). A variable given on make's command line CANNOT be
    # cleared by an assignment inside the makefile - proved with a two-file reproduction: `make
    # ARCH=x86_64` prints x86_64 in the outer make AND the sub-make after `ARCH :=` has run. So the
    # value we set to fix nasm's output format would leak into MAME's GENie build as compiler flags,
    # in cores that were building correctly before, because ARCH was unset here and that block never
    # ran. mame2016 is safe - mame2016.mk:325 passes ARCH="" on its own sub-make line.
    _arch_flag="ARCH=x86_64"
    case "$core" in mame|hbmame) _arch_flag="" ;; esac
    core_pre_build_fixups "$core" "$src" "$bdir"
    # shellcheck disable=SC2086
    ( cd "$bdir" && capped make -f "${makefile:-Makefile}" platform=unix $_arch_flag HAVE_CDROM=0 $makeflags \
          CC="$CC_ORBIS" CXX="$CXX_ORBIS" AR=llvm-ar -k -j"$JOBS" ) >"$WORK/$core.log" 2>&1
    rc=$?
  fi
  # ⚠ TIMEOUT IS ITS OWN VERDICT AND NOT "COMPILE". A core that ran out of clock has objects
  # half-written and a log that ends mid-sentence; calling that a compile failure sends whoever
  # reads the manifest looking for an error message that was never printed. The two want
  # different follow-up - one wants a patch, the other wants a profile or a bigger cap.
  if timed_out "$rc"; then
    report "$core" TIMEOUT - "$commit" "make ran past ${CORE_TIMEOUT}s, killed with its children"
    continue
  fi

  # ⚠ NOT EVERY .o UNDER A CMake TREE BELONGS TO THE CORE, AND THE STRAYS DEFINE main().
  #
  # Three kinds, and it took a link failure to find the third. CMake proves the compiler works by
  # building CMakeFiles/<version>/CompilerId*/CMakeC*CompilerId.o and leaves it there; its feature
  # checks leave objects in CMakeScratch/ and CMakeTmp/; and check_ipo_supported() configures and
  # builds AN ENTIRE SUB-PROJECT under CMakeFiles/_CMakeLTOTest-C/, whose objects sit in a
  # perfectly ordinary-looking boo.dir/. swanstation:
  #
  #     ld.lld: error: duplicate symbol: main
  #       >>> .../CMakeFiles/_CMakeLTOTest-C/bin/CMakeFiles/boo.dir/main.c.o
  #       >>> .../CMakeFiles/_CMakeLTOTest-CXX/bin/CMakeFiles/boo.dir/main.cpp.o
  #
  # ⚠ SO "IT IS IN A <target>.dir" IS NOT THE TEST, and that was the first rule written here. What
  # every one of these has in common is a component under CMakeFiles/ that is not a target: a
  # version number, or a name CMake prefixes with an underscore for exactly this reason.
  #
  # ⚠ AND A FOURTH KIND: ONE SOURCE COMPILED TWICE, BY TWO TARGETS IN THE SAME DIRECTORY. Not a
  # stray this time - both copies are real, wanted objects of a real target, and both define every
  # symbol in the file. The classic is a dependency that adds a shared and a static library from
  # one source list; zlib's CMakeLists does exactly that, `zlib` beside `zlibstatic`, and a core
  # that pulls zlib in through FetchContent gets both object sets under _deps/zlib-build.
  # melondsds:
  #
  #     ld.lld: error: duplicate symbol: adler32_z
  #       >>> .../_deps/zlib-build/CMakeFiles/zlib.dir/adler32.c.o
  #       >>> .../_deps/zlib-build/CMakeFiles/zlibstatic.dir/adler32.c.o
  #
  # 105 of those, the whole of zlib twice. The rule below keeps ONE object per (binary directory,
  # path under the target dir) and drops the rest, first in sort order winning so the choice does
  # not depend on the order `find` walked the tree. It fires only where two sibling targets built
  # the SAME relative source, which is the shape above and is a link error as it stands - on a core
  # with no such pair it removes nothing, and it cannot remove an object that has no twin.
  # ⚠ THE KEY IS THE BINARY DIRECTORY, NOT THE TARGET, and it has to stay that way: matching on the
  # target name is what lets `zlib` and `zlibstatic` look like two unrelated targets. And it is
  # scoped to one CMakeFiles/ deliberately - two targets built from one source list are added by
  # one CMakeLists and land side by side, while the same file name under two different binary
  # directories is two different sources and both are kept.
  # ⚠ AND IT STILL SEARCHES $src, NOT $cbuild - see the note above about gearboy.
  # $(core_object_excludes) is a list of globs and must word-split - hence the disable below.
  # shellcheck disable=SC2086
  objexcl=(); for p in $(core_object_excludes "$core"); do objexcl+=(-not -path "$p"); done
  mapfile -t objs < <(find "$src" -name '*.o' -type f \
      -not -path '*/CMakeFiles/[0-9]*.[0-9]*/*' -not -path '*/CMakeFiles/_*/*' \
      -not -path '*/CMakeScratch/*' -not -path '*/CMakeTmp/*' \
      ${objexcl[@]+"${objexcl[@]}"} | sort \
    | awk 'match($0, /\/CMakeFiles\/[^\/]+\.dir\//) {
             key = substr($0, 1, RSTART) substr($0, RSTART + RLENGTH)
             if (key in seen) next
             seen[key] = 1
           } { print }')
  if [[ ${#objs[@]} -eq 0 ]]; then
    err="$(grep -m1 -E 'error:|CMake Error|No such file|No rule' "$WORK/$core.log" | cut -c1-46)"
    report "$core" COMPILE - "$commit" "${err:-no objects; single-shot link?}"
    continue
  fi

  # ⚠ --error-limit=0, AND IT CHANGES WHAT THE VERDICT MEANS. ld.lld stops REPORTING after twenty
  # errors and says so in a line easy to miss. mupen64plus_next's first link here printed twenty
  # undefined glXxx symbols and not one of the twenty-two its recompiler was missing, which reads
  # as "a GL core, otherwise complete" - the opposite of the truth. The note below quotes the first
  # symbol either way, but the log has to hold all of them for anyone to work from.
  capped ld.lld "${objs[@]}" "$WEAK_STUBS" "${KEEP_SYMS[@]}" --error-limit=0 -o "$WORK/$core.elf" \
        -m elf_x86_64 -pie --script "$ORBIS_MODULE_LINK_SCRIPT" --eh-frame-hdr --no-rosegment \
        -L"$TOOLCHAIN/lib" -L"$ORBIS_COMPAT_DIR/build" "$COMMON_LIB" "$CORE_SUPPORT_LIB" \
        -lorbis-compat "$ORBIS_RUNTIME_LIB" -lc -lkernel -lc++ -lSceNet -lSceUserService \
        "$TOOLCHAIN/lib/crtlib.o" >"$WORK/$core.link" 2>&1
  rc=$?
  if timed_out "$rc"; then
    report "$core" TIMEOUT "${#objs[@]}o" "$commit" "the link ran past ${CORE_TIMEOUT}s"
    continue
  elif [[ "$rc" -ne 0 ]]; then
    # ⚠ sed, NOT `grep -oP`. BSD grep has no -P, and it does not merely miss the symbol: it writes
    # "grep: invalid option -- P" plus a usage block INTO THE REPORT, and the verdict degrades to
    # the bare "link failed". Measured 2026-09-20 on trident, whose real cause - two undefined
    # orbis_exec_mem_* - was sitting in the .link file the whole time.
    err="$(sed -n 's/.*undefined symbol: //p' "$WORK/$core.link" | head -1 | cut -c1-46)"
    report "$core" LINK "${#objs[@]}o" "$commit" "${err:-link failed}"
    continue
  fi

  # ⚠ AN EMPTY .init_array IS A LINK DEFECT, NOT A PROPERTY OF THE CORE, AND IT IS SILENT.
  #
  # The loader walks __init_array_start..__init_array_end to run a module's global constructors.
  # Linked with the wrong script those two are crtlib.o's BSS variables, eight bytes apart, and the
  # walk runs nothing: the core loads, starts, and dies later on a zeroed global - measured as
  # SIGSEGV at fault address 0x10 inside a std::list walk in GLideN64 on 2026-09-20. Nothing about
  # that failure mentions constructors, which is why the check belongs here, one line after the
  # link, where the answer is cheap and unambiguous.
  #
  # A C core legitimately has an empty array, so an empty one is reported and not fatal; what is
  # fatal is the shape that says the SYMBOLS came from crtlib.o rather than from the script - the
  # two of them eight bytes apart in .bss.
  _ia_start="$(llvm-nm "$WORK/$core.elf" 2>/dev/null | awk '$3=="__init_array_start"{print $1}')"
  _ia_end="$(llvm-nm "$WORK/$core.elf" 2>/dev/null | awk '$3=="__init_array_end"{print $1}')"
  _ia_kind="$(llvm-nm "$WORK/$core.elf" 2>/dev/null | awk '$3=="__init_array_start"{print $2}')"
  if [[ -n "$_ia_start" && -n "$_ia_end" ]]; then
    _ia_n=$(( (0x$_ia_end - 0x$_ia_start) / 8 ))
    if [[ "$_ia_kind" == "B" || "$_ia_kind" == "b" ]]; then
      report "$core" CTORS "${#objs[@]}o" "$commit" \
             "__init_array_start is in .bss - linked with the executable script, constructors will not run"
      continue
    fi
    [[ "$_ia_n" -gt 0 ]] || echo "   note: $core has an empty .init_array (no global constructors)"
  fi

  # ⚠ -k KEEPS GOING PAST A FAILURE, so a partial build still leaves objects and would link into
  # a module missing its own entry points. retro_run is the test: without it this is not a core,
  # whatever it built.
  # ⚠ NO `grep -q` IN A PIPELINE UNDER pipefail. grep -q exits the moment it matches, which closes
  # the pipe, which sends llvm-nm SIGPIPE, which makes the PIPELINE fail even though the symbol was
  # found. Whether it happens depends on whether the symbol dump fits the pipe buffer, so it looked
  # like a real verdict: gearboy and nestopia were reported as "linked without retro_run" while the
  # ELF beside them contained it, and cores with smaller symbol tables passed. A false failure that
  # scales with the size of the core is the worst kind - it condemns the big ones.
  syms="$(llvm-nm "$WORK/$core.elf" 2>/dev/null)"
  if [[ "$syms" != *" T retro_run"* ]]; then
    report "$core" NO-ABI "${#objs[@]}o" "$commit" "linked without retro_run"
    continue
  fi

  # ⚠ NEVER OVERWRITE A HAND-PORTED CORE. The harness clones UPSTREAM, so its
  # mednafen_psx_hw_libretro.prx is plain upstream Beetle - no orbis platform arm, no
  # ps4/orbis_lightrec_mem.c, no ORBIS dynarec default - and it lands on the same filename as the
  # fork in ~/src-ps4/beetle-psx-libretro. It did: Spyro went from the recompiler and the Vulkan
  # renderer back to whatever platform=unix leaves you with, and it read as a mysterious
  # slowdown rather than as a file being replaced.
  #
  # PS4_CORE_FORKS names the cores that have a fork of their own. The harness builds them and
  # says so, but will not write over the result.
  name="${core}_libretro"
  case " ${PS4_CORE_FORKS:-mednafen_psx_hw} " in
    *" $core "*)
      report "$core" FORK "${#objs[@]}o" "$commit" "built, NOT written - $core has a port of its own"
      continue ;;
  esac
  ( cd "$WORK" && export OO_PS4_TOOLCHAIN="$TOOLCHAIN" && capped "$CREATE_FSELF" \
      -in="$core.elf" -out="$core.oelf" --lib="$name.prx" --paid 0x3800000000000011 ) >"$WORK/$core.fself" 2>&1
  rc=$?
  if timed_out "$rc"; then
    report "$core" TIMEOUT "${#objs[@]}o" "$commit" "create-fself ran past ${CORE_TIMEOUT}s"
    continue
  fi
  # ⚠ create-fself EXITS 0 WHEN IT REFUSES, so the file is the test, not the status. And it
  # refuses over a single unresolvable symbol, which its own message names - repeating that name
  # here is the difference between "it refused" and a verdict somebody can act on.
  if [[ ! -f "$WORK/$name.prx" ]]; then
    why="$(sed -n 's/.*missing library for symbol (\([^)]*\)).*/\1/p' "$WORK/$core.fself" 2>/dev/null | head -1)"
    # ⚠ BEFORE GUESSING, READ WHAT THE TOOL SAID. If create-fself could not run at all - a Linux
    # binary on a Mac, a missing file, a killed process - the capture holds that message and the
    # weak-symbol heuristic below would dress it up as a fact about the core. Measured: an
    # "Exec format error" was reported as "undefined weak: sceKernelInternalMemoryGetAvailableSize".
    if [[ -z "$why" ]]; then
      why="$(grep -m1 -iE 'exec format error|no such file|permission denied|cannot execute' "$WORK/$core.fself" 2>/dev/null)"
      [[ -n "$why" ]] && why="create-fself did not run: ${why##*: }"
    fi
    if [[ -z "$why" ]]; then
      why="$(llvm-nm -u "$WORK/$core.elf" 2>/dev/null | awk '$1=="w"{print $2; exit}')"
      [[ -n "$why" ]] && why="undefined weak: $why"
    fi
    report "$core" FSELF "${#objs[@]}o" "$commit" "${why:-create-fself refused it}"
    continue
  fi
  mv "$WORK/$name.prx" "$OUT/$name.prx"
  report "$core" OK "$(du -h "$OUT/$name.prx" | cut -f1)" "$commit" ""
done

# ⚠ THE EXIT STATUS ANSWERS "IS THE HARNESS BROKEN", NOT "DID EVERY CORE BUILD", AND THE DECISION
# LIVES HERE RATHER THAN IN THE WORKFLOW.
#
# The recipe carries 163 cores and only 101 have ever built anywhere. A core that will not compile
# is the STEADY STATE of this project, not an exception, so a shard that reddens over one of them
# takes the other fourteen - and the publish job behind them - down with it. Run 32944175297 lost
# a whole release that way.
#
# Every exit above this line is systemic: orbis-compat missing, no libretro-common objects to
# build the frontend archive from, the weak stubs or the support archive refusing to compile, a
# malformed argument. Those mean the next core would fail for the same reason as this one. A
# per-core COMPILE / LINK / CLONE / PATCH / FSELF / NO-ABI / TIMEOUT verdict does not: it is DATA,
# it is already in the manifest and in the table above, and the shard should upload what it built.
#
# The one per-core outcome that IS systemic is all of them at once. If nothing in the list
# produced a module, the cause is far more likely to be this harness or its toolchain than 15
# unrelated cores breaking on the same morning, and a green job with an empty out/ is the exact
# silent success this project has already paid for.
#
# ⚠ AND THE WORKFLOW MUST NOT SECOND-GUESS THIS BY PARSING THE MANIFEST FOR A PASS/FAIL. Two
# places deciding what counts as a failure is two places that will disagree, and the manifest
# cannot speak for the runs that died before writing one. The workflow READS the manifest - for
# the step summary, and to say which cores are missing from the index - and keys pass/fail on
# this status alone.
echo "== $N_OK built, $N_BAD failed, $N_SKIP skipped, $N_FORK left to a port of their own"
[[ "$N_BAD" -eq 0 ]] || echo "== did not build: ${FAILED[*]}"

if [[ $((N_OK + N_FORK)) -eq 0 ]]; then
  echo "build-cores: none of the ${#CORES[@]} core(s) asked for produced a module." >&2
  echo "   That is a broken harness far more often than it is $((N_BAD + N_SKIP)) core(s) all" >&2
  echo "   breaking on the same morning." >&2
  exit 1
fi
exit 0
