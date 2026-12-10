/*
 * agenthost's contract: private file checks, private umask, stop signal handling,
 * process liveness checks, and process identity open/close safety.
 */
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

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <wchar.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

static int failures = 0;

static void require(int condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        failures++;
    }
}

#if defined(_WIN32)
static int utf8_from_utf16(const wchar_t *wide, char *out, size_t out_cap) {
    if (!wide || !out || out_cap == 0)
        return 0;
    int needed = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, -1, NULL, 0, NULL, NULL);
    if (needed <= 0 || (size_t)needed > out_cap)
        return 0;
    return WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, -1, out, needed, NULL, NULL) == needed;
}
#endif

static void test_private_file_and_umask(void) {
    require(agenthost_is_private_file(NULL) == 0, "NULL path is not a private file");
    require(agenthost_is_private_file("") == 0, "empty path is not a private file");
    require(agenthost_is_private_file("/nonexistent-agenthost-contract-path-xyz") == 0,
            "missing file is not a private file");

    agenthost_set_private_umask();

#if defined(_WIN32)
    wchar_t wide_temp[MAX_PATH + 2];
    DWORD len = GetTempPathW(MAX_PATH + 2, wide_temp);
    require(len > 0 && len < MAX_PATH + 2, "temp directory is available");
    if (len > 0 && len < MAX_PATH + 2) {
        char temp_dir[4096];
        int converted = utf8_from_utf16(wide_temp, temp_dir, sizeof(temp_dir));
        require(converted, "temp directory converts to UTF-8");
        if (converted)
            require(agenthost_is_private_file(temp_dir) == 0, "directory is not a private file");
    }
#else
    const char *tmp_root = getenv("TMPDIR");
    if (!tmp_root || !tmp_root[0])
        tmp_root = "/tmp";
    char dir_template[512];
    int written = snprintf(dir_template, sizeof(dir_template), "%s/agenthost-contract-XXXXXX", tmp_root);
    require(written > 0 && (size_t)written < sizeof(dir_template), "temp directory template fits");
    if (written <= 0 || (size_t)written >= sizeof(dir_template))
        return;
    char *dir = mkdtemp(dir_template);
    require(dir != NULL, "temp directory created");
    if (!dir)
        return;

    require(agenthost_is_private_file(dir) == 0, "directory is not a private file");

    char file_path[600];
    char link_path[600];
    char hard_path[600];
    snprintf(file_path, sizeof(file_path), "%s/secret.bin", dir);
    snprintf(link_path, sizeof(link_path), "%s/secret.link", dir);
    snprintf(hard_path, sizeof(hard_path), "%s/secret.hard", dir);

    int fd = open(file_path, O_CREAT | O_EXCL | O_WRONLY, 0666);
    require(fd >= 0, "private file created under private umask");
    if (fd >= 0) {
        close(fd);
        struct stat st;
        require(lstat(file_path, &st) == 0 && (st.st_mode & 077) == 0,
                "agenthost_set_private_umask strips group/other bits");
        require(agenthost_is_private_file(file_path) == 1, "umask-created file is private");

        require(chmod(file_path, 0644) == 0, "chmod to 0644 succeeds");
        require(agenthost_is_private_file(file_path) == 0, "world-readable file is not private");

        require(chmod(file_path, 0600) == 0, "chmod back to 0600 succeeds");
        require(agenthost_is_private_file(file_path) == 1, "0600 regular file is private");

        if (symlink(file_path, link_path) == 0) {
            require(agenthost_is_private_file(link_path) == 0, "symlink is not a private file");
            unlink(link_path);
        }
        if (link(file_path, hard_path) == 0) {
            require(agenthost_is_private_file(hard_path) == 0, "hard-linked file is not private");
            require(agenthost_is_private_file(file_path) == 0, "multi-linked target is not private");
            unlink(hard_path);
        }
        unlink(file_path);
    }
    rmdir(dir);
#endif
}

static void test_stop_signals(void) {
    agenthost_install_stop_signals();
    require(agenthost_stop_requested() == 0, "stop is initially not requested");
#if !defined(_WIN32)
    require(raise(SIGTERM) == 0, "raising SIGTERM succeeds");
    require(agenthost_stop_requested() == 1, "SIGTERM sets stop_requested");
    agenthost_install_stop_signals();
    require(agenthost_stop_requested() == 0, "reinstalling stop signals clears stop_requested");
    require(raise(SIGINT) == 0, "raising SIGINT succeeds");
    require(agenthost_stop_requested() == 1, "SIGINT sets stop_requested");
    agenthost_install_stop_signals();
    require(agenthost_stop_requested() == 0, "reinstalling after SIGINT clears stop_requested");
#endif
}

static void test_process_alive(int self_pid, const char *self_exe) {
    require(agenthost_process_alive(0, NULL) == 0, "pid 0 is not alive");
    require(agenthost_process_alive(-1, NULL) == 0, "pid -1 is not alive");
    require(agenthost_process_alive(0, self_exe) == 0, "pid 0 with executable is not alive");
    require(agenthost_process_alive(-42, self_exe) == 0, "negative pid with executable is not alive");

    require(agenthost_process_alive(self_pid, NULL) == 1, "current pid is alive without expected executable");
    require(agenthost_process_alive(self_pid, "") == 1, "current pid is alive with empty expected executable");
    require(agenthost_process_alive(self_pid, self_exe) == 1, "current pid is alive with matching executable");
#if defined(_WIN32)
    require(agenthost_process_alive(self_pid, "definitely-not-this-binary.exe") == 0,
            "current pid with wrong executable name is not alive on Windows");
#else
    require(agenthost_process_alive(self_pid, "definitely-not-this-binary") == 1,
            "POSIX process_alive ignores executable name and reports live pid");
#endif
}

static void test_process_open_and_close(int self_pid, const char *self_exe) {
    require(agenthost_process_open(self_pid, self_exe, NULL) == AGENTHOST_ERROR,
            "NULL out_handle returns AGENTHOST_ERROR");

    agenthost_process handle = { 999u };
    require(agenthost_process_open(0, self_exe, &handle) == AGENTHOST_NOT_FOUND && handle.id == 0,
            "pid 0 returns AGENTHOST_NOT_FOUND and zeroes handle");
    handle.id = 999u;
    require(agenthost_process_open(-1, self_exe, &handle) == AGENTHOST_NOT_FOUND && handle.id == 0,
            "pid -1 returns AGENTHOST_NOT_FOUND and zeroes handle");
    handle.id = 999u;
    require(agenthost_process_open(self_pid, NULL, &handle) == AGENTHOST_NOT_FOUND && handle.id == 0,
            "NULL expected_executable returns AGENTHOST_NOT_FOUND");
    handle.id = 999u;
    require(agenthost_process_open(self_pid, "", &handle) == AGENTHOST_NOT_FOUND && handle.id == 0,
            "empty expected_executable returns AGENTHOST_NOT_FOUND");
    handle.id = 999u;
    require(agenthost_process_open(self_pid, "/nonexistent/wrong-agenthost-binary", &handle) == AGENTHOST_NOT_FOUND &&
            handle.id == 0,
            "wrong executable returns AGENTHOST_NOT_FOUND");

    agenthost_process zero_handle = { 0 };
    agenthost_process_close(zero_handle);
    agenthost_process_close(zero_handle);
    require(agenthost_process_terminate(zero_handle) == 0, "terminating zero handle returns 0");

    agenthost_process bogus_handle = { 0x00ABCDEFu };
    agenthost_process_close(bogus_handle);
    require(agenthost_process_terminate(bogus_handle) == 0, "terminating unknown handle returns 0");

#if defined(_WIN32) || defined(__linux__)
    handle.id = 0;
    int status = agenthost_process_open(self_pid, self_exe, &handle);
#if defined(_WIN32)
    require(status == AGENTHOST_OK && handle.id != 0,
            "opening current process with matching executable succeeds on Windows");
#else
    if (status == AGENTHOST_OK) {
        require(handle.id != 0, "opened Linux pidfd handle has non-zero id");
    } else {
        require(status == AGENTHOST_NOT_FOUND && handle.id == 0,
                "unsupported Linux pidfd returns AGENTHOST_NOT_FOUND cleanly");
    }
#endif
    if (status == AGENTHOST_OK) {
        agenthost_process_close(handle);
        /* Closing the same handle twice and terminating after close must be safe no-ops. */
        agenthost_process_close(handle);
        require(agenthost_process_terminate(handle) == 0, "terminating a closed handle returns 0");
    }
#else
    handle.id = 999u;
    require(agenthost_process_open(self_pid, self_exe, &handle) == AGENTHOST_NOT_FOUND && handle.id == 0,
            "unsupported platform returns AGENTHOST_NOT_FOUND and zeroes handle");
#endif
}

#if defined(_WIN32)
static void test_live_child_terminate(const wchar_t *wide_exe, const char *self_exe) {
    if (!wide_exe || wide_exe[0] == L'\0') {
        require(0, "wide executable path is available for child terminate test");
        return;
    }
    size_t exe_len = wcslen(wide_exe);
    static const wchar_t suffix[] = L"\" --sleep";
    size_t suffix_len = (sizeof(suffix) / sizeof(suffix[0])) - 1;
    wchar_t *cmd = (wchar_t *)malloc((1 + exe_len + suffix_len + 1) * sizeof(wchar_t));
    require(cmd != NULL, "child command line allocation succeeds");
    if (!cmd)
        return;
    cmd[0] = L'"';
    memcpy(cmd + 1, wide_exe, exe_len * sizeof(wchar_t));
    memcpy(cmd + 1 + exe_len, suffix, (suffix_len + 1) * sizeof(wchar_t));

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    memset(&pi, 0, sizeof(pi));
    BOOL started = CreateProcessW(wide_exe, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi);
    free(cmd);
    require(started != 0, "spawning --sleep child succeeds on Windows");
    if (!started)
        return;

    agenthost_process handle = { 0 };
    int status = agenthost_process_open((int)pi.dwProcessId, self_exe, &handle);
    require(status == AGENTHOST_OK && handle.id != 0,
            "opening live child process succeeds on Windows");
    if (status == AGENTHOST_OK) {
        require(agenthost_process_terminate(handle) == 1,
                "first terminate on live child returns 1");
        require(WaitForSingleObject(pi.hProcess, 5000) == WAIT_OBJECT_0,
                "terminated child exits promptly on Windows");
        require(agenthost_process_terminate(handle) == 0,
                "second terminate on exited child returns 0");
        agenthost_process_close(handle);
    } else {
        TerminateProcess(pi.hProcess, 0);
        WaitForSingleObject(pi.hProcess, 5000);
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
}
#elif defined(__linux__)
static void test_live_child_terminate(const char *self_exe) {
    int ready_pipe[2];
    if (pipe(ready_pipe) != 0) {
        require(0, "pipe creation succeeds for child terminate test");
        return;
    }
    (void)fcntl(ready_pipe[1], F_SETFD, FD_CLOEXEC);
    pid_t child = fork();
    if (child < 0) {
        close(ready_pipe[0]);
        close(ready_pipe[1]);
        require(0, "fork succeeds for child terminate test");
        return;
    }
    if (child == 0) {
        close(ready_pipe[0]);
        signal(SIGTERM, SIG_DFL);
        char *child_argv[3];
        child_argv[0] = (char *)self_exe;
        child_argv[1] = (char *)"--sleep";
        child_argv[2] = NULL;
        execv(self_exe, child_argv);
        _exit(127);
    }
    close(ready_pipe[1]);
    char byte = 0;
    while (read(ready_pipe[0], &byte, 1) < 0 && errno == EINTR) {}
    close(ready_pipe[0]);

    agenthost_process handle = { 0 };
    int status = agenthost_process_open((int)child, self_exe, &handle);
    int wstatus = 0;
    if (status == AGENTHOST_OK) {
        require(handle.id != 0, "opened live child handle has non-zero id");
        require(agenthost_process_terminate(handle) == 1,
                "first terminate on live child returns 1");
        require(waitpid(child, &wstatus, 0) == child,
                "terminated child is reaped on Linux");
        require(agenthost_process_terminate(handle) == 0,
                "second terminate on exited child returns 0");
        agenthost_process_close(handle);
    } else {
        require(status == AGENTHOST_NOT_FOUND && handle.id == 0,
                "unsupported Linux pidfd returns AGENTHOST_NOT_FOUND for live child");
        kill(child, SIGTERM);
        (void)waitpid(child, &wstatus, 0);
    }
}
#endif

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--sleep") == 0) {
#if defined(_WIN32)
        Sleep(30000);
#else
        for (int i = 0; i < 30; i++)
            sleep(1);
#endif
        return 0;
    }

    char self_exe[4096];
    self_exe[0] = '\0';
#if defined(_WIN32)
    int self_pid = (int)GetCurrentProcessId();
    wchar_t wide_exe[4096];
    wide_exe[0] = L'\0';
    DWORD exe_len = GetModuleFileNameW(NULL, wide_exe, (DWORD)(sizeof(wide_exe) / sizeof(wide_exe[0])));
    if (exe_len > 0 && exe_len < (DWORD)(sizeof(wide_exe) / sizeof(wide_exe[0]))) {
        if (!utf8_from_utf16(wide_exe, self_exe, sizeof(self_exe)))
            snprintf(self_exe, sizeof(self_exe), "%s", argv[0]);
    } else {
        wide_exe[0] = L'\0';
        snprintf(self_exe, sizeof(self_exe), "%s", argv[0]);
    }
#elif defined(__linux__)
    int self_pid = (int)getpid();
    ssize_t exe_len = readlink("/proc/self/exe", self_exe, sizeof(self_exe) - 1);
    if (exe_len > 0 && (size_t)exe_len < sizeof(self_exe) - 1)
        self_exe[exe_len] = '\0';
    else
        snprintf(self_exe, sizeof(self_exe), "%s", argv[0]);
#else
    int self_pid = (int)getpid();
    snprintf(self_exe, sizeof(self_exe), "%s", argv[0]);
#endif

    test_private_file_and_umask();
    test_stop_signals();
    test_process_alive(self_pid, self_exe);
    test_process_open_and_close(self_pid, self_exe);
#if defined(_WIN32)
    test_live_child_terminate(wide_exe, self_exe);
#elif defined(__linux__)
    test_live_child_terminate(self_exe);
#endif

    if (failures == 0)
        printf("PASS: agenthost contract\n");
    return failures == 0 ? 0 : 1;
}
