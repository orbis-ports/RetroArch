/* Three names forwarded to orbis-compat's orbis_jit, and nothing else.
 *
 * ⚠ THIS FILE USED TO BE THE IMPLEMENTATION AND IS NOW A FORWARDER, BECAUSE TWO CONSUMERS THAT DO
 * NOT LIVE IN THIS DIRECTORY STILL CALL IT BY THESE NAMES:
 *
 *   ps4/core-patches/mupen64plus_next/0002-orbis-renderer-selection-and-recompiler-guard.patch
 *       calls orbis_exec_mem_promote() beside the cpucore option, to choose the interpreter before
 *       the recompiler is committed to.
 *   Panda3DS/src/core/PICA/dynapica/shader_rec_emitter_x64.cpp
 *       declares orbis_exec_mem_alloc/free and hands them to Xbyak::Allocator for the shader
 *       recompiler's 97 MiB of blocks. That reaches this archive through trident.
 *
 * Every OTHER caller moved to <orbis_jit.h> on 2026-09-19 - the seven patches in the kit's registry
 * whose `exit:` said orbis_jit would delete them, and the ARMJIT_Global promote in melondsds/0004.
 * ⚠ THIS FILE DIES WHEN THOSE TWO FOLLOW, which is two lines each: `#include <orbis_jit.h>` and
 * `orbis_jit_protect` in the mupen64plus_next patch, the same pair plus `orbis_jit_alloc(size,
 * ORBIS_JIT_NEAR_TEXT)` in Panda3DS. Neither file is inside the same ownership boundary as this
 * one, which is the only reason it is still here. Delete it and its two mentions in
 * ps4/build-cores.sh's support-archive list at the same time.
 *
 * ⚠ AND FORWARDING IS NOT MERELY TIDIER THAN THE 388 LINES IT REPLACES - IT REMOVES A LIVE DEFECT.
 * mupen64plus_next promotes g_dev.r4300.extra_memory TWICE: once through the patch above and once
 * in new_dynarec_init, which now calls orbis_jit_protect directly. Two independent per-range caches
 * meant two mprotects and two six-byte stubs written into the same buffer, and two module-wide
 * verdicts that could disagree. One table answers both.
 *
 * ⚠ AND orbis_exec_mem_alloc's OWN CONTRADICTION IS ANSWERED BY THE FORWARD. Its header argued at
 * length that a code buffer has to sit within +-2 GiB of the module's text for a rel32 emitter, and
 * then mapped with `at = NULL` and let the kernel choose - which is exactly how flycast ended up
 * with a cache at 0x899200000 against a module at 0x800870000 and aborted with `Xbyak::Error:
 * offset is too big`. Both surviving callers of this name are Xbyak consumers, so the forward asks
 * for ORBIS_JIT_NEAR_TEXT, which places the arena by address search and returns NULL rather than a
 * far pointer. A NULL is a shader recompiler that is switched off; a far pointer is a truncated
 * displacement and a jump to somewhere arbitrary.
 *
 * Everything this file used to explain - why not mmap, why read-write at map time and execute only
 * afterwards, why a granted protection is proved by executing six bytes rather than read back, the
 * 16 KiB granule and the outward rounding - is in orbis-porting-kit/runtime/include/orbis_jit.h
 * (orbis-compat/include/ until 2026-09-20), which is where
 * it belongs and where it is not the fourth copy.
 *
 * SPDX-License-Identifier: MIT
 */
#include <stddef.h>

#include <orbis_jit.h>

int orbis_exec_mem_promote(void *addr, size_t len)
{
   return orbis_jit_protect(addr, len);
}

int orbis_exec_mem_state(void)
{
   return orbis_jit_state();
}

void *orbis_exec_mem_alloc(size_t size)
{
   /* ORBIS_JIT_NEAR_TEXT: see the file header. Both callers of this name emit rel32. */
   return orbis_jit_alloc(size, ORBIS_JIT_NEAR_TEXT);
}

/* The length is accepted and ignored: orbis_jit keeps each block's length in a header in front of
 * it, because Xbyak::Allocator::free(uint8_t*) - the seam both consumers reach through - has no
 * size to pass on. */
void orbis_exec_mem_free(void *addr, size_t size)
{
   (void)size;
   orbis_jit_free(addr);
}
