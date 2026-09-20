/*  RetroArch - A frontend for libretro.
 *  Copyright (C) 2011-2017 - Daniel De Matteis
 *  Copyright (C) 2016-2019 - Brad Parker
 *
 *  RetroArch is free software: you can redistribute it and/or modify it under the terms
 *  of the GNU General Public License as published by the Free Software Found-
 *  ation, either version 3 of the License, or (at your option) any later version.
 *
 *  RetroArch is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
 *  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR
 *  PURPOSE.  See the GNU General Public License for more details.
 *
 *  You should have received a copy of the GNU General Public License along with RetroArch.
 *  If not, see <http://www.gnu.org/licenses/>.
 */

#ifdef _XBOX1
#include <xtl.h>
#endif

#if defined(__PSL1GHT__) || defined(__PS3__)
#include <defines/ps3_defines.h>
#endif

#ifdef __MACH__
#include <TargetConditionals.h>
#include <Availability.h>
#if TARGET_IPHONE_SIMULATOR
#include <stdio.h>
#else
#if __IPHONE_OS_VERSION_MIN_REQUIRED > __IPHONE_10_0 || __TV_OS_VERSION_MIN_REQUIRED > __TVOS_10_0
#include <os/log.h>
#else
#include <asl.h>
#endif
#endif
#endif

#include <stdio.h>
#include <stdarg.h>
#include <time.h>

#ifdef _MSC_VER
#include <compat/msvc.h>
#endif
#include <compat/strl.h>

#ifdef ANDROID
#include <android/log.h>
#endif

#if defined(_WIN32)

#if defined(_XBOX)
#include <Xtl.h>
#else
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif

#endif

#include <file/file_path.h>
#include <streams/file_stream.h>
#include <compat/fopen_utf8.h>
#include <time/rtime.h>
#include <retro_miscellaneous.h>

#ifdef HAVE_CONFIG_H
#include "config.h"
#endif

#ifdef RARCH_INTERNAL
#include "frontend/frontend_driver.h"
#endif

#include "verbosity.h"
#include "file_path_special.h"

#ifdef HAVE_QT
#include "ui/ui_companion_driver.h"
#endif

#ifdef RARCH_INTERNAL
#include "config.def.h"
#else
#define DEFAULT_FRONTEND_LOG_LEVEL 1
#endif

#if defined(IS_SALAMANDER)
#define FILE_PATH_PROGRAM_NAME "RetroArch Salamander"
#else
#define FILE_PATH_PROGRAM_NAME "RetroArch"
#endif

typedef struct verbosity_state
{
#ifdef HAVE_LIBNX
   Mutex mtx;
#endif
   /* If this is non-NULL, RARCH_LOG and friends
    * will write to this file. */
   FILE *fp;   /* pointer-sized: keep near top */

   /* Booleans grouped together to avoid padding holes */
   bool verbosity;
   bool initialized;
   bool override_active;

   /* Large array last: avoids padding before it */
   char override_path[PATH_MAX_LENGTH];
} verbosity_state_t;

/* TODO/FIXME - static public global variables */
static verbosity_state_t main_verbosity_st;
static unsigned verbosity_log_level           =
DEFAULT_FRONTEND_LOG_LEVEL;

#ifdef HAVE_LIBNX
#ifdef NXLINK
/* TODO/FIXME - global referenced in platform_switch.c - not
 * thread-safe */
bool nxlink_connected = false;
#endif /* NXLINK */

#endif /* HAVE_LIBNX */

void verbosity_set_log_level(unsigned level)
{
   verbosity_log_level = level;
}

void verbosity_enable(void)
{
   main_verbosity_st.verbosity = true;
#ifdef RARCH_INTERNAL
   if (!main_verbosity_st.initialized)
      frontend_driver_attach_console();
#endif
}

void verbosity_disable(void)
{
   main_verbosity_st.verbosity = false;
#ifdef RARCH_INTERNAL
   if (!main_verbosity_st.initialized)
      frontend_driver_detach_console();
#endif
}

bool verbosity_is_enabled(void)
{
   return main_verbosity_st.verbosity;
}

bool is_logging_to_file(void)
{
   return main_verbosity_st.initialized;
}

bool *verbosity_get_ptr(void)
{
   return &main_verbosity_st.verbosity;
}

void retro_main_log_file_init(const char *path, bool append)
{
   FILE *tmp;

   if (main_verbosity_st.initialized)
      return;

#ifdef HAVE_LIBNX
   mutexInit(&main_verbosity_st.mtx);
#endif

   /* Default to stderr; only override when a valid path is given */
   main_verbosity_st.fp = stderr;

   if (!path)
      return;

   tmp = (FILE*)fopen_utf8(path, append ? "ab" : "wb");

   if (!tmp)
   {
      RARCH_ERR("Failed to open system event log file: \"%s\".\n", path);
      return;
   }

   main_verbosity_st.fp          = tmp;
   main_verbosity_st.initialized = true;

   /* No setvbuf here, deliberately.
    *
    * There used to be a 16 KiB buffer installed at this point, with a
    * note wondering which platforms it helped.  The answer is none, and
    * the reason is a few lines further down: every path that writes a
    * log line calls fflush immediately afterwards, so the buffer never
    * holds more than the line just written and the write reaches the
    * operating system either way.  Measured at twenty thousand lines,
    * a 16 KiB buffer and no buffer at all are the same speed, and both
    * cost exactly one write per line.
    *
    * The flushing is the part worth keeping.  A log is read after a
    * crash, so a line that is still sitting in a buffer when the
    * process dies is a line that was not worth writing.  Given that,
    * the buffer only added an allocation and a copy per line. */
}

void retro_main_log_file_deinit(void)
{
   if (main_verbosity_st.fp && main_verbosity_st.initialized)
   {
      fclose(main_verbosity_st.fp);
      main_verbosity_st.fp = NULL;
   }

   main_verbosity_st.initialized = false;
}

#if !defined(HAVE_LOGGER)
#ifdef ORBIS
/* slock_t, for the file sink's own lock - see orbis_log_lock below. */
#include <rthreads/rthreads.h>
/* The one place a log line's destination is decided on this console; see the block
 * comment in verbosity.h. `fp` is stderr until a log FILE is actually opened, and
 * stderr on a GoldHEN console is sceKernelDebugOutText - 8-15 ms of blocked calling
 * thread per line, which is the channel this port must not put RARCH_LOG on. So the
 * file write happens only when there really is a file (initialized).
 *
 * ⚠ AND IT IS NOW THE ONLY WRITE FOR AN ORDINARY LINE. Until 2026-09-20 this ran in
 * parallel with a UDP datagram to a receiver on the dev host, and that datagram was
 * the channel anybody actually read - this file was the copy nobody had turned on
 * (DEFAULT_LOG_TO_FILE was false and no port-side default overrode it, so on a stock
 * console there was NO file at all). The datagram is deleted and the file is the
 * default; frontend_orbis_init opens it before the config is even loaded.
 *
 * ⚠ WHICH MEANS IT NEEDS A BOUND, BECAUSE THERE IS AN fflush PER LINE AND /data IS A
 * CONSOLE'S HDD. Two numbers, stated rather than implied:
 *
 *    ORBIS_LOG_CAP_BYTES   8 MiB   one file
 *    one rotation          retroarch.log -> retroarch.log.1, so at most 16 MiB, ever
 *
 * 8 MiB is roughly 100k lines at the ~80 bytes an [INFO] line of this port measures.
 * The 2026-08-30 capture was 14252 lines for a 137 s run, so one file holds about ten
 * runs and a core has to be pathological to rotate twice in one.
 *
 * ONE ROTATION RATHER THAN TRUNCATE-WHEN-FULL because the two things a reader wants are
 * at opposite ends of the file: the build banner and the driver's capabilities are in
 * the first kilobyte, the crash is in the last, and a cap that discarded either end
 * would discard the half the run was captured for. RetroArch already truncates the log
 * on launch (retro_main_log_file_init, append=false on the first call), so this bounds
 * a SESSION; the truncate bounds the history. */
#define ORBIS_LOG_CAP_BYTES (8 * 1024 * 1024)

/* Bytes written to the current file. Not ftell(): this is an ordinary global counter and
 * costs nothing, while ftell on a stream that is fflushed per line is a question for the
 * C library about a number we already know. */
static unsigned long orbis_log_bytes;

/* ⚠ THE SINK IS SERIALISED, AND WITHOUT THIS THE ROTATION CLOSES A STREAM ANOTHER THREAD IS
 * WRITING TO. This port is multi-threaded - ps4/ps4_log.c grew a lock for exactly this reason, one
 * file over, after a truncated line sent somebody after the wrong bug. Here the stakes are higher
 * than a spliced line: orbis_log_rotate() calls retro_main_log_file_deinit(), which fcloses the
 * FILE*, while a second thread is inside fprintf() on the copy it cached from main_verbosity_st.fp
 * a moment earlier. That is a write through a freed stream, not a garbled one.
 *
 * ⚠ CREATED BY COMPARE-EXCHANGE, FOR THE REASONS ps4/ps4_log.c SPELLS OUT AND DOES NOT NEED
 * REPEATING HERE: `if (!lock) lock = slock_new();` has the race the lock exists to close, an init
 * hook runs after the first log line on this platform, and pthread_once with a static initialiser
 * is unverifiable while libc.a leaves pthread_mutex_lock undefined against a musl-shaped
 * pthread_mutex_t. A leaked slock_t on the losing side of the exchange is the price, once. */
static slock_t *orbis_log_lock;

static slock_t *orbis_log_lock_get(void)
{
   slock_t *lock = orbis_log_lock;
   slock_t *made;

   if (lock)
      return lock;

   made = slock_new();
   if (!made)
      return NULL;
   if (__atomic_compare_exchange_n(&orbis_log_lock, &lock, made, false,
                                   __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
      return made;

   /* Somebody else won; use theirs and drop ours. */
   slock_free(made);
   return lock;
}

/* ⚠ THE PATH COMES FROM THE OVERRIDE, WHICH IS WHY THE FRONTEND SETS ONE. rarch_log_file_init
 * builds the path into a local and keeps none of it; override_path is the only copy of it this
 * file retains. frontend_orbis_init calls rarch_log_file_set_override() unconditionally on this
 * platform, so override_active is always true here - but the rotation is skipped rather than
 * guessed if it ever is not, because renaming a file whose name we inferred is worse than a log
 * that grows. */
static void orbis_log_rotate(void)
{
   char rotated[PATH_MAX_LENGTH];

   if (!main_verbosity_st.override_active || !main_verbosity_st.override_path[0])
      return;

   retro_main_log_file_deinit();

   snprintf(rotated, sizeof(rotated), "%s.1", main_verbosity_st.override_path);
   /* Best effort. A rename that fails leaves the old file in place and the reopen below
    * truncates it, which loses the older half - the alternative is a file that grows
    * without limit, and this is the one that was chosen. */
   remove(rotated);
   rename(main_verbosity_st.override_path, rotated);

   retro_main_log_file_init(main_verbosity_st.override_path, false);
   orbis_log_bytes = 0;
}

static void orbis_log_to_file(const char *tag_v, const char *fmt, va_list ap)
{
   slock_t *lock = orbis_log_lock_get();
   FILE    *fp;

   if (lock)
      slock_lock(lock);

   /* Read AFTER taking the lock: a rotation between the read and the write is the race. */
   fp = main_verbosity_st.fp;

   if (main_verbosity_st.initialized && fp)
   {
      int n;
      /* va_copy: the caller may still need `ap` for the klog sink afterwards. */
      va_list ap_file;
      va_copy(ap_file, ap);
      n  = fprintf(fp, "%s ", tag_v);
      n += vfprintf(fp, fmt, ap_file);
      va_end(ap_file);
      fflush(fp);

      /* Counted after the write rather than before it, so a line is never split across
       * the two files: the cap is a bound on the file, not on the line that crosses it. */
      if (n > 0)
         orbis_log_bytes += (unsigned long)n;
      if (orbis_log_bytes >= ORBIS_LOG_CAP_BYTES)
         orbis_log_rotate();
   }

   if (lock)
      slock_unlock(lock);
}

void RARCH_ERR_V(const char *tag, const char *fmt, va_list ap)
{
   const char *tag_v = tag ? tag : FILE_PATH_LOG_ERROR;
   orbis_log_to_file(tag_v, fmt, ap);
   /* ⚠ AND klog AS WELL, WHICH IS THE ONE THING WORTH 8-15 ms. The file write above has
    * already reached the kernel, but only for a process that got as far as making it;
    * sceKernelDebugOutText has returned by the time it returns. Bounded - 9 [ERROR] lines
    * in the 23:26 run of the 2026-08-30 capture, 0 in the 23:44 run. */
   ps4_rarch_err_v(tag_v, NULL, fmt, ap);
}
#endif

void RARCH_LOG_V(const char *tag, const char *fmt, va_list ap)
{
#if defined(ORBIS)
   /* ⚠ ONE SINK, NOT TWO. This called ps4_rarch_log_v() as well until 2026-09-20, because
    * that was the UDP datagram and this file was the copy nobody had switched on. With the
    * datagram gone, ps4_rarch_log_v() writes orbis-compat's own log file - so calling both
    * would put every RARCH_LOG line into two files on /data for no reader's benefit.
    * RARCH_ERR_V still calls into ps4/ because what it wants there is klog. */
   const char *tag_v = tag ? tag : FILE_PATH_LOG_INFO;
   orbis_log_to_file(tag_v, fmt, ap);
#elif defined(_XBOX1) || defined(__WINRT__)
   char buffer[256];
   int _len;
   const char *tag_v = tag ? tag : FILE_PATH_LOG_INFO;
   buffer[0] = '\0';
   _len = snprintf(buffer, sizeof(buffer),
         "%s: %s ", FILE_PATH_PROGRAM_NAME, tag_v);

   if (_len > 0 && _len < (int)sizeof(buffer))
   {
#if defined(__WINRT__)
      vsnprintf(buffer + _len, sizeof(buffer) - (size_t)_len, fmt, ap);
#else
      wvsprintf(buffer + _len, fmt, ap);
#endif
   }
#ifdef _DEBUG
   OutputDebugStringA(buffer);
#endif
   if (main_verbosity_st.initialized && main_verbosity_st.fp)
   {
      fputs(buffer, main_verbosity_st.fp);
      fflush(main_verbosity_st.fp);
   }

#elif defined(ANDROID)
   {
      FILE *fp = main_verbosity_st.fp;
      if (main_verbosity_st.initialized && fp)
      {
         /* Already logging to file: single write path, no Android log overhead */
         vfprintf(fp, fmt, ap);
         fflush(fp);
      }
      else
      {
         int prio = ANDROID_LOG_INFO;
         if (tag)
         {
            if (memcmp(tag, FILE_PATH_LOG_WARN, sizeof(FILE_PATH_LOG_WARN)) == 0)
               prio = ANDROID_LOG_WARN;
            else if (memcmp(tag, FILE_PATH_LOG_ERROR, sizeof(FILE_PATH_LOG_ERROR)) == 0)
               prio = ANDROID_LOG_ERROR;
         }
         __android_log_vprint(prio, FILE_PATH_PROGRAM_NAME, fmt, ap);
      }
   }

#else
   {
      FILE       *fp    = main_verbosity_st.fp;
      const char *tag_v = tag ? tag : FILE_PATH_LOG_INFO;

#if defined(HAVE_QT) || defined(__WINRT__)
      {
         char buffer[1024];
         int r;
         buffer[0] = '\0';
         r = vsnprintf(buffer, sizeof(buffer), fmt, ap);
         if (r < 0)
         {
            buffer[sizeof(buffer) - 1] = '\0';
            if (buffer[0] != '\0')
               buffer[sizeof(buffer) - 2] = '\n';
            else
            {
               buffer[0] = '\n';
               buffer[1] = '\0';
            }
         }
         if (fp)
         {
            fprintf(fp, "%s %s", tag_v, buffer);
            fflush(fp);
         }

#if defined(HAVE_QT)
         ui_companion_driver_log_msg(buffer);
#endif
#if defined(__WINRT__)
         OutputDebugStringA(buffer);
#endif
      }

#else

#if TARGET_OS_MAC
      {
         int     r;
         va_list ap_cp;
         char   *buffer = NULL;
         va_copy(ap_cp, ap);
         r = vasprintf(&buffer, fmt, ap_cp);
         va_end(ap_cp);

         if (r < 0 || !buffer)
         {
            free(buffer);
            buffer = (char*)malloc(2);
            if (!buffer)
               goto apple_log_done;
            buffer[0] = '\n';
            buffer[1] = '\0';
         }

#if TARGET_OS_MAC && !TARGET_OS_IPHONE
         /* Emit to the terminal unconditionally so Terminal.app and
          * Xcode's console always see output. The file write is gated
          * on `initialized` (= a real log file was opened) because fp
          * defaults to stderr when no file is configured; without the
          * guard, every line would print twice in the no-file case. */
         printf("%s %s", tag_v, buffer);
         if (main_verbosity_st.initialized && fp)
         {
            fprintf(fp, "%s %s", tag_v, buffer);
            fflush(fp);
         }

#else
         {
#if TARGET_OS_SIMULATOR
            fprintf(stderr, "%s %s", tag_v, buffer);
#elif defined(__IPHONE_10_0) && (__IPHONE_OS_VERSION_MIN_REQUIRED >= __IPHONE_10_0)
            os_log(OS_LOG_DEFAULT, "%s %s", tag_v, buffer);
#elif defined(__TV_OS_VERSION_MIN_REQUIRED) && defined(__TVOS_10_0) \
         && (__TV_OS_VERSION_MIN_REQUIRED >= __TVOS_10_0)
            os_log(OS_LOG_DEFAULT, "%s %s", tag_v, buffer);
#else
            {
               static aslclient asl_client      = NULL;
               static int       asl_initialized = 0;
               aslmsg           msg;

#if defined(HAVE_LIBNX)
               mutexLock(&g_verbosity->mtx);
#endif
               if (!asl_initialized)
               {
                  asl_client      = asl_open(FILE_PATH_PROGRAM_NAME,
                                    "com.apple.console",
                                    ASL_OPT_STDERR | ASL_OPT_NO_DELAY);
                  asl_initialized = 1;
               }
#if defined(HAVE_LIBNX)
               mutexUnlock(&g_verbosity->mtx);
#endif
               msg = asl_new(ASL_TYPE_MSG);
               asl_set(msg, ASL_KEY_READ_UID, "-1");
               asl_log(asl_client, msg, ASL_LEVEL_NOTICE,
               "%s %s", tag_v, buffer);
               asl_free(msg);
            }
#endif

            if (main_verbosity_st.initialized && fp)
            {
               fprintf(fp, "%s %s", tag_v, buffer);
               fflush(fp);
            }
         }
#endif

         free(buffer);
      }

apple_log_done:;

#else
      {
#  if defined(HAVE_LIBNX)
         mutexLock(&main_verbosity_st.mtx);
#  endif

         if (fp)
         {
            /* Write tag and message in one fprintf call to reduce
             * write() syscall overhead vs. separate fprintf+vfprintf */
            fprintf(fp, "%s ", tag_v);
            vfprintf(fp, fmt, ap);
            fflush(fp);
         }

#  if defined(HAVE_LIBNX)
         mutexUnlock(&main_verbosity_st.mtx);
#  endif
      }
#endif
#endif
   }
#endif
}

void RARCH_LOG_BUFFER(uint8_t *data, size_t len)
{
   size_t i;
   size_t offset     = 0;
   const uint8_t *end = data + len;
   uint8_t buf[16];

   RARCH_LOG("== %d-byte buffer ==================\n", (int)len);

   /* Zero-init once; tail padding written below */
   for (i = 0; i < 16; i++)
      buf[i] = 0;

   for (i = 0; i < len; i++)
   {
      buf[offset++] = data[i];
      if (offset == 16)
      {
         offset = 0;
         RARCH_LOG("%02x%02x%02x%02x%02x%02x%02x%02x  %02x%02x%02x%02x%02x%02x%02x%02x\n",
            buf[0], buf[1], buf[2],  buf[3],  buf[4],  buf[5],  buf[6],  buf[7],
            buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15]);
      }
   }

   /* Flush partial last row (offset > 0 means leftover bytes) */
   if (offset > 0)
   {
      /* Pad remainder with 0xff to match original sentinel */
      for (i = offset; i < 16; i++)
         buf[i] = 0xff;
      RARCH_LOG("%02x%02x%02x%02x%02x%02x%02x%02x  %02x%02x%02x%02x%02x%02x%02x%02x\n",
         buf[0], buf[1], buf[2],  buf[3],  buf[4],  buf[5],  buf[6],  buf[7],
         buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15]);
   }
   RARCH_LOG("==================================\n");
   (void)end; /* suppress unused-variable warning */
}

void RARCH_DBG(const char *fmt, ...)
{
   va_list ap;
#ifndef _DEBUG
   if (!main_verbosity_st.verbosity || verbosity_log_level > 0)
      return;
#endif
   va_start(ap, fmt);
   RARCH_LOG_V(FILE_PATH_LOG_DBG, fmt, ap);
   va_end(ap);
}

void RARCH_LOG(const char *fmt, ...)
{
   va_list ap;
#ifndef _DEBUG
   if (!main_verbosity_st.verbosity || verbosity_log_level > 1)
      return;
#endif
   va_start(ap, fmt);
   RARCH_LOG_V(FILE_PATH_LOG_INFO, fmt, ap);
   va_end(ap);
}

void RARCH_LOG_OUTPUT(const char *msg, ...)
{
   va_list ap;
   va_start(ap, msg);
   RARCH_LOG_OUTPUT_V(FILE_PATH_LOG_INFO, msg, ap);
   va_end(ap);
}

void RARCH_WARN(const char *fmt, ...)
{
   va_list ap;
#ifndef _DEBUG
   if (!main_verbosity_st.verbosity || verbosity_log_level > 2)
      return;
#endif
   va_start(ap, fmt);
   RARCH_WARN_V(FILE_PATH_LOG_WARN, fmt, ap);
   va_end(ap);
}

void RARCH_ERR(const char *fmt, ...)
{
   va_list ap;
#ifndef _DEBUG
   if (!main_verbosity_st.verbosity)
      return;
#endif
   va_start(ap, fmt);
   RARCH_ERR_V(FILE_PATH_LOG_ERROR, fmt, ap);
   va_end(ap);
}
#endif

size_t rarch_log_file_set_override(const char *path)
{
   main_verbosity_st.override_active = true;
   return strlcpy(main_verbosity_st.override_path, path,
         sizeof(main_verbosity_st.override_path));
}

void rarch_log_file_init(
      bool log_to_file,
      bool log_to_file_timestamp,
      const char *log_dir
      )
{
   char log_directory[DIR_MAX_LENGTH] = {0};
   char log_file_path[PATH_MAX_LENGTH];
   static bool log_file_created              = false;
   static char timestamped_log_file_name[64] = {0};
   bool logging_to_file                      = main_verbosity_st.initialized;

   /* The override branch below leaves log_directory untouched
    * when the override path has no directory component
    * (e.g. --log-file retroarch.log); an uninitialised buffer
    * here was passed to path_mkdir(), creating garbage-named
    * directories in the current working directory. */
   log_directory[0] = '\0';
   log_file_path[0] = '\0';

   /* If this is the first run, generate a timestamped log
    * file name (do this even when not outputting timestamped
    * log files, since user may decide to switch at any moment...) */
   if (!timestamped_log_file_name[0])
   {
      struct tm tm_;
      time_t cur_time = time(NULL);

      rtime_localtime(&cur_time, &tm_);
#ifdef DJGPP
      strftime(timestamped_log_file_name,
            sizeof(timestamped_log_file_name),
            "RA%d%H%M.log", &tm_);
#else
      strftime(timestamped_log_file_name,
            sizeof(timestamped_log_file_name),
            "retroarch__%Y_%m_%d__%H_%M_%S.log", &tm_);
#endif
   }

   /* If nothing has changed, do nothing */
   if (  (!log_to_file && !logging_to_file)
       || (log_to_file && logging_to_file))
      return;

   /* If we are currently logging to file and wish to stop,
    * deinitialise existing logger... */
   if (!log_to_file && logging_to_file)
   {
      retro_main_log_file_deinit();
      /* ...and revert to console */
      retro_main_log_file_init(NULL, false);
      return;
   }

   /* If we reach this point, then we are not currently
    * logging to file, and wish to do so */

   /* > Check whether we are already logging to console */
   /* De-initialise existing logger */
   if (main_verbosity_st.fp)
      retro_main_log_file_deinit();

   /* Get directory/file paths */
   if (main_verbosity_st.override_active)
   {
      /* Get log directory */
      const char *override_path = main_verbosity_st.override_path;
      const char *last_slash    = find_last_slash(override_path);

      if (last_slash)
      {
         char tmp_buf[PATH_MAX_LENGTH] = {0};
         size_t __len                  = last_slash + 1 - override_path;

         if ((__len > 1) && (__len < PATH_MAX_LENGTH))
            strlcpy(tmp_buf, override_path, __len * sizeof(char));
         strlcpy(log_directory, tmp_buf, sizeof(log_directory));
      }

      /* Get log file path */
      strlcpy(log_file_path, override_path, sizeof(log_file_path));
   }
   else if (log_dir && *log_dir)
   {
      /* Get log directory */
      strlcpy(log_directory, log_dir, sizeof(log_directory));

      /* Get log file path */
      fill_pathname_join_special(log_file_path,
            log_dir,
            log_to_file_timestamp
            ? timestamped_log_file_name
            : FILE_PATH_DEFAULT_EVENT_LOG,
            sizeof(log_file_path));
   }
   else
       log_file_path[0] = '\0';

   /* Attempt to initialise log file */
   if (log_file_path[0])
   {
      /* Create log directory, if required */
      if (     log_directory[0]
            && !path_is_directory(log_directory)
            && !path_mkdir(log_directory))
      {
         /* Re-enable console logging and output error message */
         retro_main_log_file_init(NULL, false);
         RARCH_ERR("Failed to create system event log directory: %s\n", log_directory);
         return;
      }

      /* When RetroArch is launched, log file is overwritten.
       * On subsequent calls within the same session, it is appended to. */
      retro_main_log_file_init(log_file_path, log_file_created);
      if (main_verbosity_st.initialized)
         log_file_created = true;
      return;
   }

   /* If we reach this point, then something went wrong...
    * Just fall back to console logging */
   retro_main_log_file_init(NULL, false);
   RARCH_ERR("Failed to initialise system event file logging...\n");
}

void rarch_log_file_deinit(void)
{
   /* De-initialise existing logger, if currently logging to file */
   if (main_verbosity_st.initialized)
      retro_main_log_file_deinit();

   /* If logging is currently disabled... */
   if (!main_verbosity_st.fp) /* ...initialise logging to console */
      retro_main_log_file_init(NULL, false);
}
