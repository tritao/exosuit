#ifndef AGENTHOST_H
#define AGENTHOST_H

#include <stdint.h>

#if defined(_WIN32)
#  if defined(AGENTHOST_BUILDING)
#    define AGENTHOST_API __declspec(dllexport)
#  else
#    define AGENTHOST_API __declspec(dllimport)
#  endif
#else
#  define AGENTHOST_API __attribute__((visibility("default")))
#endif

#if defined(__clang__)
#  define AGENTHOST_UTF8 __attribute__((annotate("hxi:utf8")))
#  define AGENTHOST_OUT __attribute__((annotate("hxi:out")))
#  define AGENTHOST_OWNED __attribute__((annotate("hxi:owned")))
#  define AGENTHOST_HANDLE __attribute__((annotate("hxi:handle")))
#  define AGENTHOST_HANDLE_DESTROY(symbol) __attribute__((annotate("hxi:handle_destroy")))
#else
#  define AGENTHOST_UTF8
#  define AGENTHOST_OUT
#  define AGENTHOST_OWNED
#  define AGENTHOST_HANDLE
#  define AGENTHOST_HANDLE_DESTROY(symbol)
#endif

#ifdef __cplusplus
extern "C" {
#endif

/** An open OS process identity handle (Win32 HANDLE or Linux pidfd). Release with agenthost_process_close. */
typedef struct agenthost_process { uint32_t id; } agenthost_process
    AGENTHOST_HANDLE AGENTHOST_HANDLE_DESTROY(agenthost_process_close);

enum {
    AGENTHOST_ERROR = -1,
    AGENTHOST_OK = 0,
    AGENTHOST_NOT_FOUND = 1
};

/**
 * Returns 1 when `path` is a private regular file owned by this user (not a symlink/reparse point,
 * single link, no group/other mode bits on POSIX or user-only DACL on Windows), else 0.
 */
AGENTHOST_API int agenthost_is_private_file(const char *path AGENTHOST_UTF8);

/** Restricts default file creation permissions to this user (umask 0077 on POSIX; no-op on Windows). */
AGENTHOST_API void agenthost_set_private_umask(void);

/** Installs SIGINT/SIGTERM (POSIX) or console ctrl (Windows) stop handlers and clears the stop flag. */
AGENTHOST_API void agenthost_install_stop_signals(void);

/** Returns 1 once a stop signal/control event has been received since install, else 0. */
AGENTHOST_API int agenthost_stop_requested(void);

/**
 * Returns 1 while `pid` is running. On Windows, a non-empty `expected_executable` must also match the
 * process image basename (case-insensitively), preventing a reused PID from matching another program.
 */
AGENTHOST_API int agenthost_process_alive(int pid, const char *expected_executable AGENTHOST_UTF8);

/**
 * Pins a running process by `pid` and verifies its full image path matches `expected_executable` (Windows and Linux).
 * Returns AGENTHOST_OK (0) with `out_handle` populated, AGENTHOST_NOT_FOUND (1) if absent/mismatched/unsupported,
 * or AGENTHOST_ERROR (< 0) on system error.
 */
AGENTHOST_API int agenthost_process_open(int pid, const char *expected_executable AGENTHOST_UTF8,
                                         agenthost_process *out_handle AGENTHOST_OUT AGENTHOST_OWNED);

/**
 * Terminates the pinned process. Returns 1 if terminated, 0 if already exited or invalid,
 * or AGENTHOST_ERROR (< 0) on system error.
 */
AGENTHOST_API int agenthost_process_terminate(agenthost_process handle);

/** Closes and releases `handle`. Safe to call on an invalid or already-closed handle. */
AGENTHOST_API void agenthost_process_close(agenthost_process handle);

#ifdef __cplusplus
}
#endif

#endif
