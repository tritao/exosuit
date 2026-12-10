#ifndef AGENTHOST_BUILDING
#define AGENTHOST_BUILDING 1
#endif
#if !defined(_WIN32)
#if defined(__linux__)
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#elif defined(__APPLE__)
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#elif !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include "agenthost.h"

#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <aclapi.h>
#include <wchar.h>
#else
#include <errno.h>
#include <signal.h>
#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L && !defined(__STDC_NO_ATOMICS__)
#include <stdatomic.h>
#endif
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#if defined(__linux__)
#include <stdio.h>
#include <sys/syscall.h>
#endif
#endif

#if defined(_WIN32) || (defined(__linux__) && defined(SYS_pidfd_open) && defined(SYS_pidfd_send_signal))
#define AGENTHOST_HAS_PROCESS_HANDLE 1
#else
#define AGENTHOST_HAS_PROCESS_HANDLE 0
#endif

#if AGENTHOST_HAS_PROCESS_HANDLE

#if defined(_WIN32)
static SRWLOCK table_mutex = SRWLOCK_INIT;
static void table_lock(void) { AcquireSRWLockExclusive(&table_mutex); }
static void table_unlock(void) { ReleaseSRWLockExclusive(&table_mutex); }
#else
#include <pthread.h>
static pthread_mutex_t table_mutex = PTHREAD_MUTEX_INITIALIZER;
static void table_lock(void) { pthread_mutex_lock(&table_mutex); }
static void table_unlock(void) { pthread_mutex_unlock(&table_mutex); }
#endif

#define AGENTHOST_MAX_PROCESSES 256u
#define AGENTHOST_SLOT_MASK (AGENTHOST_MAX_PROCESSES - 1u)
#define AGENTHOST_GEN_SHIFT 8u
#define AGENTHOST_GEN_MASK 0x00FFFFFFu

typedef struct agenthost_process_slot {
    uint32_t id;
    uint32_t generation;
#if defined(_WIN32)
    HANDLE process;
#else
    int fd;
#endif
} agenthost_process_slot;

static agenthost_process_slot process_slots[AGENTHOST_MAX_PROCESSES];

#if defined(_WIN32)
static uint32_t publish_process(HANDLE process) {
    uint32_t id = 0;
    table_lock();
    for (uint32_t slot = 0; slot < AGENTHOST_MAX_PROCESSES; slot++) {
        if (process_slots[slot].id != 0)
            continue;
        uint32_t gen = (process_slots[slot].generation + 1u) & AGENTHOST_GEN_MASK;
        if (gen == 0)
            gen = 1u;
        process_slots[slot].generation = gen;
        id = (gen << AGENTHOST_GEN_SHIFT) | slot;
        process_slots[slot].id = id;
        process_slots[slot].process = process;
        break;
    }
    table_unlock();
    return id;
}
#else
static uint32_t publish_process(int fd) {
    uint32_t id = 0;
    table_lock();
    for (uint32_t slot = 0; slot < AGENTHOST_MAX_PROCESSES; slot++) {
        if (process_slots[slot].id != 0)
            continue;
        uint32_t gen = (process_slots[slot].generation + 1u) & AGENTHOST_GEN_MASK;
        if (gen == 0)
            gen = 1u;
        process_slots[slot].generation = gen;
        id = (gen << AGENTHOST_GEN_SHIFT) | slot;
        process_slots[slot].id = id;
        process_slots[slot].fd = fd;
        break;
    }
    table_unlock();
    return id;
}
#endif

#endif /* AGENTHOST_HAS_PROCESS_HANDLE */

#if defined(_WIN32)

#define AGENTHOST_WIDE_PATH_CAP 32768

static wchar_t *utf16_from_utf8(const char *text) {
    if (!text)
        return NULL;
    int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, NULL, 0);
    if (length <= 0)
        return NULL;
    wchar_t *result = (wchar_t *)malloc((size_t)length * sizeof(wchar_t));
    if (!result)
        return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, result, length) != length) {
        free(result);
        return NULL;
    }
    return result;
}

static int current_user_sid(PSID *sid, void **storage) {
    HANDLE token = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token))
        return 0;
    DWORD needed = 0;
    GetTokenInformation(token, TokenUser, NULL, 0, &needed);
    if (needed == 0) {
        CloseHandle(token);
        return 0;
    }
    *storage = malloc(needed);
    if (*storage == NULL) {
        CloseHandle(token);
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    }
    int ok = GetTokenInformation(token, TokenUser, *storage, needed, &needed) != 0 ? 1 : 0;
    CloseHandle(token);
    if (ok)
        *sid = ((TOKEN_USER *)*storage)->User.Sid;
    return ok;
}

static int private_file_handle(HANDLE file) {
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle(file, &info) ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 ||
        info.nNumberOfLinks != 1)
        return 0;

    PSID owner = NULL, user = NULL;
    PACL dacl = NULL;
    PSECURITY_DESCRIPTOR security = NULL;
    void *user_storage = NULL;
    DWORD status = GetSecurityInfo(file, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                                   &owner, NULL, &dacl, NULL, &security);
    int valid = status == ERROR_SUCCESS && owner != NULL && dacl != NULL &&
                current_user_sid(&user, &user_storage) && EqualSid(owner, user);
    if (valid) {
        for (DWORD index = 0; index < dacl->AceCount; index++) {
            void *raw = NULL;
            if (!GetAce(dacl, index, &raw)) {
                valid = 0;
                break;
            }
            ACE_HEADER *header = (ACE_HEADER *)raw;
            if (header->AceType != ACCESS_ALLOWED_ACE_TYPE) {
                valid = 0;
                break;
            }
            ACCESS_ALLOWED_ACE *ace = (ACCESS_ALLOWED_ACE *)raw;
            if (!EqualSid(&ace->SidStart, user)) {
                valid = 0;
                break;
            }
        }
    }
    free(user_storage);
    if (security != NULL)
        LocalFree(security);
    return valid ? 1 : 0;
}

static int process_image_matches(HANDLE process, const wchar_t *expected) {
    wchar_t *actual = (wchar_t *)malloc(AGENTHOST_WIDE_PATH_CAP * sizeof(wchar_t));
    wchar_t *actual_path = (wchar_t *)malloc(AGENTHOST_WIDE_PATH_CAP * sizeof(wchar_t));
    wchar_t *expected_path = (wchar_t *)malloc(AGENTHOST_WIDE_PATH_CAP * sizeof(wchar_t));
    if (!actual || !actual_path || !expected_path) {
        free(actual);
        free(actual_path);
        free(expected_path);
        return 0;
    }
    int matched = 0;
    DWORD actual_length = AGENTHOST_WIDE_PATH_CAP;
    if (QueryFullProcessImageNameW(process, 0, actual, &actual_length)) {
        DWORD full_actual_length = GetFullPathNameW(actual, AGENTHOST_WIDE_PATH_CAP, actual_path, NULL);
        DWORD expected_length = GetFullPathNameW(expected, AGENTHOST_WIDE_PATH_CAP, expected_path, NULL);
        if (full_actual_length > 0 && full_actual_length < AGENTHOST_WIDE_PATH_CAP &&
            expected_length > 0 && expected_length < AGENTHOST_WIDE_PATH_CAP) {
            for (DWORD index = 0; index < full_actual_length; index++)
                if (actual_path[index] == L'/')
                    actual_path[index] = L'\\';
            for (DWORD index = 0; index < expected_length; index++)
                if (expected_path[index] == L'/')
                    expected_path[index] = L'\\';
            matched = CompareStringOrdinal(actual_path, (int)full_actual_length,
                                           expected_path, (int)expected_length, TRUE) == CSTR_EQUAL ? 1 : 0;
        }
    }
    free(actual);
    free(actual_path);
    free(expected_path);
    return matched;
}

static volatile LONG stop_requested_flag = 0;
static volatile LONG stop_handler_installed = 0;

static BOOL WINAPI console_ctrl_handler(DWORD ctrl_type) {
    switch (ctrl_type) {
        case CTRL_C_EVENT:
        case CTRL_BREAK_EVENT:
        case CTRL_CLOSE_EVENT:
        case CTRL_SHUTDOWN_EVENT:
            InterlockedExchange(&stop_requested_flag, 1);
            return TRUE;
        default:
            return FALSE;
    }
}

int agenthost_is_private_file(const char *path) {
    if (!path || !path[0])
        return 0;
    wchar_t *wide_path = utf16_from_utf8(path);
    if (!wide_path)
        return 0;
    HANDLE file = CreateFileW(wide_path, FILE_READ_ATTRIBUTES | READ_CONTROL,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                              FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    free(wide_path);
    if (file == INVALID_HANDLE_VALUE)
        return 0;
    int result = private_file_handle(file);
    CloseHandle(file);
    return result;
}

void agenthost_set_private_umask(void) {}

void agenthost_install_stop_signals(void) {
    InterlockedExchange(&stop_requested_flag, 0);
    if (InterlockedCompareExchange(&stop_handler_installed, 1, 0) == 0) {
        if (!SetConsoleCtrlHandler(console_ctrl_handler, TRUE))
            InterlockedExchange(&stop_handler_installed, 0);
    }
}

int agenthost_stop_requested(void) {
    return InterlockedCompareExchange(&stop_requested_flag, 0, 0) != 0 ? 1 : 0;
}

int agenthost_process_alive(int pid, const char *expected_executable) {
    if (pid <= 0)
        return 0;
    int has_synchronize = 1;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, (DWORD)pid);
    if (process == NULL) {
        if (GetLastError() != ERROR_ACCESS_DENIED)
            return 0;
        has_synchronize = 0;
        process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
        if (process == NULL)
            return GetLastError() == ERROR_ACCESS_DENIED ? 1 : 0;
    }
    DWORD status = 0;
    int alive = (GetExitCodeProcess(process, &status) && status == STILL_ACTIVE) ? 1 : 0;
    if (alive && has_synchronize && WaitForSingleObject(process, 0) == WAIT_OBJECT_0)
        alive = 0;
    if (alive && expected_executable != NULL && expected_executable[0] != '\0') {
        wchar_t *expected = utf16_from_utf8(expected_executable);
        wchar_t *actual = expected ? (wchar_t *)malloc(AGENTHOST_WIDE_PATH_CAP * sizeof(wchar_t)) : NULL;
        if (!expected || !actual) {
            free(expected);
            free(actual);
            CloseHandle(process);
            return 0;
        }
        DWORD length = AGENTHOST_WIDE_PATH_CAP;
        /* Only the file name is compared: another build's runtime may own the state. An image that cannot be read is not evidence of another process. */
        if (QueryFullProcessImageNameW(process, 0, actual, &length)) {
            const wchar_t *actual_name = wcsrchr(actual, L'\\');
            const wchar_t *actual_slash = wcsrchr(actual, L'/');
            if (actual_slash && (!actual_name || actual_slash > actual_name))
                actual_name = actual_slash;
            actual_name = actual_name == NULL ? actual : actual_name + 1;
            const wchar_t *expected_name = expected;
            const wchar_t *slash;
            while ((slash = wcspbrk(expected_name, L"\\/")) != NULL)
                expected_name = slash + 1;
            alive = _wcsicmp(actual_name, expected_name) == 0 ? 1 : 0;
        }
        free(expected);
        free(actual);
    }
    CloseHandle(process);
    return alive;
}

int agenthost_process_open(int pid, const char *expected_executable, agenthost_process *out_handle) {
    if (!out_handle)
        return AGENTHOST_ERROR;
    out_handle->id = 0;
    if (pid <= 0 || expected_executable == NULL || expected_executable[0] == '\0')
        return AGENTHOST_NOT_FOUND;
    wchar_t *expected = utf16_from_utf8(expected_executable);
    if (!expected)
        return AGENTHOST_NOT_FOUND;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | SYNCHRONIZE, FALSE, (DWORD)pid);
    if (process == NULL || GetProcessId(process) != (DWORD)pid || !process_image_matches(process, expected)) {
        free(expected);
        if (process != NULL)
            CloseHandle(process);
        return AGENTHOST_NOT_FOUND;
    }
    free(expected);
    uint32_t id = publish_process(process);
    if (id == 0) {
        CloseHandle(process);
        return AGENTHOST_ERROR;
    }
    out_handle->id = id;
    return AGENTHOST_OK;
}

int agenthost_process_terminate(agenthost_process handle) {
    if (handle.id == 0)
        return 0;
    uint32_t slot = handle.id & AGENTHOST_SLOT_MASK;
    table_lock();
    if (process_slots[slot].id != handle.id || process_slots[slot].process == NULL) {
        table_unlock();
        return 0;
    }
    HANDLE process = process_slots[slot].process;
    DWORD status = 0;
    if (!GetExitCodeProcess(process, &status)) {
        table_unlock();
        return AGENTHOST_ERROR;
    }
    if (status != STILL_ACTIVE) {
        table_unlock();
        return 0;
    }
    if (TerminateProcess(process, 0)) {
        table_unlock();
        return 1;
    }
    if (WaitForSingleObject(process, 0) == WAIT_OBJECT_0) {
        table_unlock();
        return 0;
    }
    table_unlock();
    return AGENTHOST_ERROR;
}

void agenthost_process_close(agenthost_process handle) {
    if (handle.id == 0)
        return;
    uint32_t slot = handle.id & AGENTHOST_SLOT_MASK;
    HANDLE process = NULL;
    table_lock();
    if (process_slots[slot].id == handle.id) {
        process = process_slots[slot].process;
        process_slots[slot].process = NULL;
        process_slots[slot].id = 0;
    }
    table_unlock();
    if (process != NULL)
        CloseHandle(process);
}

#else /* POSIX */

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L && !defined(__STDC_NO_ATOMICS__) && defined(ATOMIC_INT_LOCK_FREE) && ATOMIC_INT_LOCK_FREE == 2
static atomic_int stop_requested_flag;

static void stop_flag_set(int value) {
    atomic_store_explicit(&stop_requested_flag, value, memory_order_relaxed);
}

static int stop_flag_get(void) {
    return atomic_load_explicit(&stop_requested_flag, memory_order_relaxed);
}
#else
static volatile sig_atomic_t stop_requested_flag = 0;

static void stop_flag_set(int value) {
    stop_requested_flag = value;
}

static int stop_flag_get(void) {
    return stop_requested_flag != 0 ? 1 : 0;
}
#endif

static void handle_stop_signal(int signal_number) {
    (void)signal_number;
    stop_flag_set(1);
}

int agenthost_is_private_file(const char *path) {
    if (!path || !path[0])
        return 0;
    struct stat info;
    if (lstat(path, &info) != 0)
        return 0;
    return (S_ISREG(info.st_mode) && info.st_uid == geteuid() &&
            (info.st_mode & 077) == 0 && info.st_nlink == 1) ? 1 : 0;
}

void agenthost_set_private_umask(void) {
    (void)umask(0077);
}

void agenthost_install_stop_signals(void) {
    stop_flag_set(0);
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = handle_stop_signal;
    sigemptyset(&action.sa_mask);
    action.sa_flags = 0;
    (void)sigaction(SIGTERM, &action, NULL);
    (void)sigaction(SIGINT, &action, NULL);
}

int agenthost_stop_requested(void) {
    return stop_flag_get() != 0 ? 1 : 0;
}

int agenthost_process_alive(int pid, const char *expected_executable) {
    (void)expected_executable;
    if (pid <= 0)
        return 0;
    return (kill((pid_t)pid, 0) == 0 || errno == EPERM) ? 1 : 0;
}

#if AGENTHOST_HAS_PROCESS_HANDLE
static char *read_proc_exe(int pid) {
    char proc_exe[64];
    snprintf(proc_exe, sizeof(proc_exe), "/proc/%d/exe", pid);
    size_t cap = 4096;
    const size_t max_cap = 65536;
    while (cap <= max_cap) {
        char *buf = (char *)malloc(cap);
        if (!buf)
            return NULL;
        ssize_t len = readlink(proc_exe, buf, cap - 1);
        if (len < 0) {
            free(buf);
            return NULL;
        }
        if ((size_t)len < cap - 1) {
            buf[len] = '\0';
            return buf;
        }
        free(buf);
        if (cap == max_cap)
            return NULL;
        cap *= 2;
    }
    return NULL;
}

static int linux_process_image_matches(int pid, int fd, const char *expected_executable) {
    char *actual = read_proc_exe(pid);
    if (!actual)
        return 0;
    /* Re-verify the pidfd is still alive so `pid` could not have been recycled before readlink ran. */
    if (syscall(SYS_pidfd_send_signal, fd, 0, NULL, 0) != 0) {
        free(actual);
        return 0;
    }
    static const char deleted_suffix[] = " (deleted)";
    size_t actual_len = strlen(actual);
    size_t suffix_len = sizeof(deleted_suffix) - 1;
    if (actual_len >= suffix_len &&
        strcmp(actual + actual_len - suffix_len, deleted_suffix) == 0) {
        actual[actual_len - suffix_len] = '\0';
    }
    char *actual_real = realpath(actual, NULL);
    char *expected_real = realpath(expected_executable, NULL);
    int matched = 0;
    if (actual_real && expected_real)
        matched = strcmp(actual_real, expected_real) == 0 ? 1 : 0;
    else
        matched = strcmp(actual_real ? actual_real : actual,
                         expected_real ? expected_real : expected_executable) == 0 ? 1 : 0;
    free(actual_real);
    free(expected_real);
    free(actual);
    return matched;
}
#endif

int agenthost_process_open(int pid, const char *expected_executable, agenthost_process *out_handle) {
    if (!out_handle)
        return AGENTHOST_ERROR;
    out_handle->id = 0;
#if AGENTHOST_HAS_PROCESS_HANDLE
    if (pid <= 0 || expected_executable == NULL || expected_executable[0] == '\0')
        return AGENTHOST_NOT_FOUND;
    int fd = (int)syscall(SYS_pidfd_open, (pid_t)pid, 0);
    if (fd < 0) {
        if (errno == ESRCH || errno == ENOSYS || errno == EINVAL)
            return AGENTHOST_NOT_FOUND;
        return AGENTHOST_ERROR;
    }
    if (!linux_process_image_matches(pid, fd, expected_executable)) {
        close(fd);
        return AGENTHOST_NOT_FOUND;
    }
    uint32_t id = publish_process(fd);
    if (id == 0) {
        close(fd);
        return AGENTHOST_ERROR;
    }
    out_handle->id = id;
    return AGENTHOST_OK;
#else
    (void)pid;
    (void)expected_executable;
    return AGENTHOST_NOT_FOUND;
#endif
}

int agenthost_process_terminate(agenthost_process handle) {
#if AGENTHOST_HAS_PROCESS_HANDLE
    if (handle.id == 0)
        return 0;
    uint32_t slot = handle.id & AGENTHOST_SLOT_MASK;
    table_lock();
    if (process_slots[slot].id != handle.id || process_slots[slot].fd < 0) {
        table_unlock();
        return 0;
    }
    int fd = process_slots[slot].fd;
    if (syscall(SYS_pidfd_send_signal, fd, SIGTERM, NULL, 0) == 0) {
        table_unlock();
        return 1;
    }
    int err = errno;
    table_unlock();
    return err == ESRCH ? 0 : AGENTHOST_ERROR;
#else
    (void)handle;
    return 0;
#endif
}

void agenthost_process_close(agenthost_process handle) {
#if AGENTHOST_HAS_PROCESS_HANDLE
    if (handle.id == 0)
        return;
    uint32_t slot = handle.id & AGENTHOST_SLOT_MASK;
    int fd = -1;
    table_lock();
    if (process_slots[slot].id == handle.id) {
        fd = process_slots[slot].fd;
        process_slots[slot].fd = -1;
        process_slots[slot].id = 0;
    }
    table_unlock();
    if (fd >= 0)
        close(fd);
#else
    (void)handle;
#endif
}

#endif /* _WIN32 */
