/* RetroArch - A frontend for libretro.
 *
 * The PS4 log sink behind RARCH_ERR, and what is left of the one behind RARCH_LOG.
 *
 * ⚠ THIS FILE EXISTED TO KEEP LOG LINES OFF klog BY SENDING THEM OVER UDP, AND THE UDP HALF
 * IS GONE AS OF 2026-09-20. Everything measured below is unchanged and is why the file still
 * exists; only the cheap channel moved. The discipline it enforces now is "few lines, and to
 * a file":
 *
 *   RARCH_DBG / RARCH_LOG / RARCH_WARN / RARCH_LOG_OUTPUT  -> /data/retroarch.log, and
 *                                                             nothing else (verbosity.c)
 *   RARCH_ERR                                              -> /data/retroarch.log AND klog
 *
 * ⚠ THE MEASUREMENT THAT DECIDES ALL OF IT. The console's klog (sceKernelDebugOutText) costs
 * 8-15 ms per line - it blocks the calling thread until something drains the debug channel.
 * A frontend that puts RARCH_LOG on klog stops being a frontend. Fourteen 512-line samples
 * across a 137 s run put the figure at 8.3-14.9 ms, and the log's own timestamps agree
 * independently: 5591 inter-line gaps, median 8.0 ms, summing to 50.2 s of a 136.8 s run.
 * 37% of a run inside one syscall.
 *
 * The error path pays that cost on purpose: a line describing a process about to die cannot
 * go out over the cheap channel alone. That was true of the datagram - sceNetSendto handed it
 * to a stack that needed the process to survive long enough for it to leave - and it stays
 * true of a file, whose write reaches the kernel per line but still needs the process to get
 * as far as making it.
 *
 * ⚠ AND FOR A LONG TIME THAT TABLE WAS A DESCRIPTION OF NOTHING. The macros that were meant
 * to enforce it lived inside verbosity.h's `#if defined(HAVE_LOGGER)` block, and HAVE_LOGGER
 * is only set by HAVE_NETLOGGER=1, which Makefile.orbis does not set. So every RARCH_LOG and
 * every RARCH_ERR went to verbosity.c's ordinary sink instead - fprintf(stderr), i.e. klog and
 * only klog - while the ps4_log() calls that orbis-compat makes went to UDP and only UDP. Two
 * disjoint captures, and the last words of a dying process in whichever one the reader was not
 * grepping. Measured on the 2026-08-30 pair: 1305 [INFO] lines in the klog capture, zero in the
 * netlog capture beside it.
 *
 * The table is true now because verbosity.c has an ORBIS arm in RARCH_LOG_V and a real
 * RARCH_ERR_V. Nothing in verbosity.h routes PS4 log lines any more; if you are looking for
 * where a RARCH_LOG line goes, look there.
 *
 * ⚠ AND THE SECOND HALF OF THE TABLE WAS FALSE FOR A SECOND, INDEPENDENT REASON. Wiring
 * RARCH_ERR to ps4_rarch_err() only moves the line to whichever orbis-compat entry point
 * ps4_log_emit() picks, and it picked ps4_log() - which had been netlog-only on a console ever
 * since orbis-compat introduced klogWanted(). The klog half of the error channel therefore
 * existed on paper and nowhere else: zero "fatal:" lines in the 2026-08-30 klog capture against
 * four in the netlog capture beside it, for a real SIGSEGV. ps4_log_emit() calls ps4_log_fatal()
 * now; the note there carries the measurement.
 *
 * ⚠ AND A MISSING "[retroarch] " TAG IS NOT EVIDENCE OF A BYPASS. orbis-compat's tagLine()
 * prefixes the tag ONCE, to the front of the buffer, and RetroArch hands it messages that
 * already contain newlines - retroarch.c's build banner builds "Capabilities: ...\n[INFO]
 * Version: ...\n[INFO] Git: ...\n[INFO] Built: ...\n" and passes the lot to one
 * RARCH_LOG_OUTPUT. That was ONE datagram; the receiver split it, so lines 2..n arrived
 * untagged and with the first line's timestamp to the millisecond. Three such lines per run in
 * the 2026-08-30 netlog capture, all at 23:44:52.183 with the Capabilities line. They went
 * through the sink; only the tag did not repeat. A file keeps the embedded newlines as newlines
 * and the effect is the same, so the observation outlives the transport.
 *
 * ⚠ THERE ARE TWO LOG FILES ON /data AND THAT IS DELIBERATE, NOT A LEAK.
 *
 *     /data/retroarch.log        RARCH_* - verbosity.c's own sink, opened by
 *                                frontend_orbis_init, 8 MiB with one rotation
 *     /data/orbis-retroarch.log  orbis-compat's channel: the overlay's interposers, the
 *                                crash handlers, ps4_log() - optional/ps4_app.cpp, same cap
 *
 * They are two layers, not two copies. RARCH_LOG_V deliberately does NOT call into this file
 * any more, precisely so an ordinary frontend line lands in exactly one of them; only the
 * bounded error path is written to both, and only because what it wants from here is klog.
 * scripts/ps4/logs.sh fetches everything in /data matching *.log* in one pass, so a reader
 * gets both without having to know this.
 *
 * ⚠ NOT EVERY PS4 LINE COMES THROUGH HERE, AND THAT IS DELIBERATE TOO. ps4/orbis_report.h is a
 * separate, klog-first channel for code linked into CORES, where log_cb is NULL until after
 * global constructors and stderr goes nowhere - ps4/orbis_abort_report.c and ps4/orbis_profile.c
 * are what is left of its callers here. The executable-memory lines that used to be its main
 * traffic now come out of orbis-compat's orbis_jit through the overlay's own orbis_report, tagged
 * "jit" rather than "exec_mem", and they are quiet after the first arena. Those lines are
 * klog-first and reach a file second, at /data/orbis-abort.log rather than either of the two
 * above.
 */

#ifndef PS4_LOG_H__
#define PS4_LOG_H__

#include <stdarg.h>
#include <boolean.h>
#include <retro_common_api.h>

RETRO_BEGIN_DECLS

/* The cheap channel: orbis-compat's log file and nothing else. Safe from a render loop -
 * a write to /data cannot stall on an undrained debug buffer the way klog can.
 *
 * ⚠ verbosity.c NO LONGER CALLS THESE. RARCH_LOG writes /data/retroarch.log directly, and
 * routing it here as well would put the same line in two files. What is left calling them is
 * ps4/orbis_crash_handlers.c's non-fatal arm. */
void ps4_rarch_log(const char *level, const char *fmt, ...);
void ps4_rarch_log_v(const char *level, const char *tag,
      const char *fmt, va_list ap);

/* klog first, then orbis-compat's log file. For the lines that describe something going
 * wrong, and for the probes under ps4/ whose whole output is read out of klog while a
 * console is on the desk. 8-15 ms a line; keep the call sites bounded. */
void ps4_rarch_err(const char *level, const char *fmt, ...);
void ps4_rarch_err_v(const char *level, const char *tag,
      const char *fmt, va_list ap);

RETRO_END_DECLS

#endif
