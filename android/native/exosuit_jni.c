/*
 * JNI side of com.exosuit.mobile.HaxeonRuntime: loads the Haxe module (ui.hl) into the HashLink runtime, drives the
 * fast-path frame loop (UiBridge.frame), forwards commands (UiBridge.commandJSON), and manages the NativeKit GLES surface.
 * One module, one runtime; every entry point runs on the Activity's UI thread.
 */
#include <android/asset_manager.h>
#include <android/asset_manager_jni.h>
#include <android/log.h>
#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <hl.h>
#include <hlmodule.h>
#include <nativekit.h>
#include <nativekit_graphics.h>
#include <pthread.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <sys/mman.h>
#include <unistd.h>

#define TAG "ExosuitJNI"
#define NATIVE_STDIO_TAG "ExosuitNative"
#define COMMAND_LIMIT 65536
#define ASSET_LIMIT (128 * 1024 * 1024)
#define ENTRY_INIT 0
#define ENTRY_COMMAND 1
#define ENTRY_REQUEST 2
#define ENTRY_FRAME 3
#define ENTRY_COUNT 4
/* Optional live-patch hooks (UiBridge.liveRelease / liveRebuild), lines 5 and 6 of ui.entries; -1 when absent. */
#define HOOK_RELEASE 0
#define HOOK_REBUILD 1
#define REQUEST_CAPACITY (256 * 1024)
#define FRAME_HAS_REQUEST_BIT 0x40000000
#define FRAME_WAKE_MASK 0x3FFFFFFF
#define FRAME_WAKE_IDLE 0x3FFFFFFF

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static hl_runtime_module *module;
static int entries[ENTRY_COUNT] = {-1, -1, -1, -1};
static int hooks[2] = {-1, -1};
static int runtime_ready;
static vbyte *request_buffer;
static vdynamic *request_buffer_box;
static vdynamic *frame_time_box;
static int maybe_has_request = 1;
static char last_error[1024];

/* Persistent UI-thread HashLink registration (stays in hl_blocking(true) while in Java/ART). */
static pthread_t ui_thread_id;
static int ui_thread_registered = 0;

/* One-time stdout/stderr -> logcat redirector so UIKit fprintf(stderr, ...) and native diagnostics are never lost. */
static pthread_once_t stdio_redirect_once = PTHREAD_ONCE_INIT;

static void *stdio_logcat_thread(void *arg) {
    int read_fd = (int)(intptr_t)arg;
    pthread_setname_np(pthread_self(), "exosuit.stdio");
    char buf[1024];
    char line[2048];
    size_t line_len = 0;
    for (;;) {
        ssize_t n = read(read_fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        for (ssize_t i = 0; i < n; i++) {
            char c = buf[i];
            if (c == '\n') {
                if (line_len > 0 && line[line_len - 1] == '\r') line_len--;
                line[line_len] = '\0';
                __android_log_print(ANDROID_LOG_INFO, NATIVE_STDIO_TAG, "%s", line);
                line_len = 0;
            } else {
                if (line_len >= sizeof(line) - 1) {
                    line[line_len] = '\0';
                    __android_log_print(ANDROID_LOG_INFO, NATIVE_STDIO_TAG, "%s", line);
                    line_len = 0;
                }
                line[line_len++] = c;
            }
        }
    }
    if (line_len > 0) {
        line[line_len] = '\0';
        __android_log_print(ANDROID_LOG_INFO, NATIVE_STDIO_TAG, "%s", line);
    }
    close(read_fd);
    return NULL;
}

static void install_stdio_redirect_impl(void) {
    int pfd[2];
    if (pipe(pfd) != 0) return;
    fcntl(pfd[0], F_SETFD, FD_CLOEXEC);
    fcntl(pfd[1], F_SETFD, FD_CLOEXEC);

    /* Start the reader thread BEFORE redirecting stdout/stderr so a failed setup can never leave stdio on a broken pipe (SIGPIPE). */
    pthread_t tid;
    pthread_attr_t attr;
    int started = 0;
    if (pthread_attr_init(&attr) == 0) {
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&tid, &attr, stdio_logcat_thread, (void *)(intptr_t)pfd[0]) == 0) {
            started = 1;
        }
        pthread_attr_destroy(&attr);
    }
    if (!started) {
        close(pfd[0]);
        close(pfd[1]);
        return;
    }

    int saved_stdout = dup(STDOUT_FILENO);
    if (saved_stdout >= 0) fcntl(saved_stdout, F_SETFD, FD_CLOEXEC);
    if (dup2(pfd[1], STDOUT_FILENO) < 0) {
        if (saved_stdout >= 0) close(saved_stdout);
        close(pfd[1]);
        return;
    }
    if (dup2(pfd[1], STDERR_FILENO) < 0) {
        if (saved_stdout >= 0) {
            dup2(saved_stdout, STDOUT_FILENO);
            close(saved_stdout);
        }
        close(pfd[1]);
        return;
    }
    if (saved_stdout >= 0) close(saved_stdout);
    close(pfd[1]);
    setvbuf(stdout, NULL, _IOLBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
}

static void ensure_stdio_redirect(void) {
    pthread_once(&stdio_redirect_once, install_stdio_redirect_impl);
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
    (void)vm;
    (void)reserved;
    ensure_stdio_redirect();
    return JNI_VERSION_1_6;
}

typedef struct {
    unsigned char *data;
    int length;
    void *map_base;
    size_t map_length;
    int owned_malloc;
} asset_view;

static void free_asset_view(asset_view *view) {
    if (!view) return;
    if (view->map_base) {
        munmap(view->map_base, view->map_length);
    } else if (view->owned_malloc && view->data) {
        free(view->data);
    }
    memset(view, 0, sizeof(*view));
}

static int read_asset_view(AAssetManager *manager, const char *name, int limit, int prefer_mmap, asset_view *out) {
    memset(out, 0, sizeof(*out));
    AAsset *asset = AAssetManager_open(manager, name, prefer_mmap ? AASSET_MODE_UNKNOWN : AASSET_MODE_BUFFER);
    if (!asset) return 0;
    if (prefer_mmap) {
        off_t start = 0, len = 0;
        int fd = AAsset_openFileDescriptor(asset, &start, &len);
        if (fd >= 0) {
            if (len > 0 && len <= limit) {
                long ps = sysconf(_SC_PAGESIZE);
                size_t page = ps > 0 ? (size_t)ps : 4096;
                off_t map_offset = start & ~(off_t)(page - 1);
                size_t delta = (size_t)(start - map_offset);
                size_t map_len = delta + (size_t)len;
                void *mapped = mmap(NULL, map_len, PROT_READ, MAP_PRIVATE, fd, map_offset);
                close(fd);
                if (mapped != MAP_FAILED) {
                    AAsset_close(asset);
                    out->map_base = mapped;
                    out->map_length = map_len;
                    out->data = (unsigned char *)mapped + delta;
                    out->length = (int)len;
                    out->owned_malloc = 0;
                    __android_log_print(ANDROID_LOG_INFO, TAG, "%s mmap'd zero-copy (%d bytes)", name, (int)len);
                    return 1;
                }
            } else {
                close(fd);
            }
        }
    }
    off_t size = AAsset_getLength(asset);
    if (size <= 0 || size > limit) { AAsset_close(asset); return 0; }
    unsigned char *data = malloc((size_t)size + 1);
    if (!data) { AAsset_close(asset); return 0; }
    off_t total = 0;
    while (total < size) {
        int count = AAsset_read(asset, data + total, (size_t)(size - total));
        if (count <= 0) { free(data); AAsset_close(asset); return 0; }
        total += count;
    }
    AAsset_close(asset);
    data[size] = 0;
    out->data = data;
    out->length = (int)size;
    out->owned_malloc = 1;
    return 1;
}

#ifdef EXOSUIT_ALLOW_LIVE_PATCH
/* Debug builds only: the Activity passes <files>/dev when the app is debuggable; a file there replaces the APK asset
 * (scripts/dev.ps1 pushes a fresh ui.hl without rebuilding the APK). Release builds ignore override_directory. */
static int read_file_view(const char *directory, const char *name, int limit, asset_view *out) {
    memset(out, 0, sizeof(*out));
    char path[PATH_MAX];
    if (snprintf(path, sizeof path, "%s/%s", directory, name) >= (int)sizeof path) return 0;
    FILE *file = fopen(path, "rb");
    if (!file) return 0;
    if (fseek(file, 0, SEEK_END) != 0) { fclose(file); return 0; }
    long size = ftell(file);
    if (size <= 0 || size > limit || fseek(file, 0, SEEK_SET) != 0) { fclose(file); return 0; }
    unsigned char *data = malloc((size_t)size + 1);
    if (!data) { fclose(file); return 0; }
    if (fread(data, 1, (size_t)size, file) != (size_t)size) { free(data); fclose(file); return 0; }
    fclose(file);
    data[size] = 0;
    out->data = data;
    out->length = (int)size;
    out->owned_malloc = 1;
    __android_log_print(ANDROID_LOG_INFO, TAG, "%s loaded from %s", name, directory);
    return 1;
}
#endif

static int read_source_view(AAssetManager *manager, const char *directory, const char *name, int limit, int prefer_mmap, asset_view *out) {
#ifdef EXOSUIT_ALLOW_LIVE_PATCH
    if (directory && read_file_view(directory, name, limit, out)) return 1;
#else
    (void)directory;
#endif
    return read_asset_view(manager, name, limit, prefer_mmap, out);
}

/* ui.entries holds one entry function name per line (`UiBridge.init`), in the order of the ENTRY_ constants, then
 * optionally the two live hooks. The loader gives every function its stable id (HLI 4), so the names are resolved after the
 * module loads (`hl_runtime_module_function_id`). */
#define ENTRY_NAME_LIMIT 128
static int parse_entries(const unsigned char *text, int length, char names[][ENTRY_NAME_LIMIT], int *count) {
    int at = 0;
    *count = 0;
    while (at < length && *count < ENTRY_COUNT + 2) {
        int start = at;
        while (at < length && text[at] != '\n') {
            unsigned char c = text[at];
            if (c == '\r') { at++; continue; }
            if (!(c == '.' || c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return 0;
            at++;
        }
        int end = at;
        if (end > start && text[end - 1] == '\r') end--;
        int size = end - start;
        if (size == 0 || size >= ENTRY_NAME_LIMIT || at >= length) return 0;
        memcpy(names[*count], text + start, (size_t)size);
        names[*count][size] = 0;
        (*count)++;
        at++;
    }
    return at == length && *count >= ENTRY_COUNT;
}

/* Enters HashLink on the calling thread. The UI thread stays registered in hl_blocking(true) between JNI calls so
 * background Haxe threads can run GC without deadlocking, while eliminating per-frame TLAB alloc/free + GC lock churn. */
static int enter_hl_thread(int *marker, int *was_ui_thread) {
    hl_thread_info *t = hl_get_thread();
    if (t) {
        if (ui_thread_registered && pthread_equal(pthread_self(), ui_thread_id)) {
            *was_ui_thread = 1;
            hl_blocking(false);
            t->stack_top = marker;
            return 0;
        }
        *was_ui_thread = 0;
        return 0;
    }
    if (!ui_thread_registered) {
        ui_thread_id = pthread_self();
        hl_register_thread(marker);
        ui_thread_registered = 1;
        *was_ui_thread = 1;
        return 0;
    }
    hl_register_thread(marker);
    *was_ui_thread = 0;
    return 1;
}

static void leave_hl_thread(int registered_temp, int was_ui_thread) {
    if (registered_temp) {
        hl_unregister_thread();
    } else if (was_ui_thread) {
        hl_thread_info *t = hl_get_thread();
        if (t) {
            t->stack_top = NULL;
            hl_blocking(true);
        }
    }
}

static void clear_last_error(void) {
    last_error[0] = '\0';
}

/* Decodes UTF-8 (including 4-byte supplementary characters and truncated trailing bytes) into UTF-16 for JNI NewString. */
static jsize utf8_to_utf16(const char *src, jchar *dst, jsize dst_cap) {
    const unsigned char *p = (const unsigned char *)src;
    jsize out = 0;
    while (*p && out < dst_cap) {
        unsigned char b0 = p[0];
        if (b0 < 0x80) {
            dst[out++] = (jchar)b0;
            p += 1;
        } else if ((b0 & 0xE0) == 0xC0) {
            unsigned char b1 = p[1];
            if ((b1 & 0xC0) == 0x80) {
                uint32_t cp = ((uint32_t)(b0 & 0x1F) << 6) | (uint32_t)(b1 & 0x3F);
                if (cp >= 0x80) {
                    dst[out++] = (jchar)cp;
                    p += 2;
                    continue;
                }
            }
            dst[out++] = 0xFFFD;
            p += 1;
        } else if ((b0 & 0xF0) == 0xE0) {
            unsigned char b1 = p[1];
            unsigned char b2 = b1 ? p[2] : 0;
            if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80) {
                uint32_t cp = ((uint32_t)(b0 & 0x0F) << 12) | ((uint32_t)(b1 & 0x3F) << 6) | (uint32_t)(b2 & 0x3F);
                if (cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)) {
                    dst[out++] = (jchar)cp;
                    p += 3;
                    continue;
                }
            }
            dst[out++] = 0xFFFD;
            p += 1;
        } else if ((b0 & 0xF8) == 0xF0) {
            unsigned char b1 = p[1];
            unsigned char b2 = b1 ? p[2] : 0;
            unsigned char b3 = b2 ? p[3] : 0;
            if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80) {
                uint32_t cp = ((uint32_t)(b0 & 0x07) << 18) | ((uint32_t)(b1 & 0x3F) << 12) |
                              ((uint32_t)(b2 & 0x3F) << 6) | (uint32_t)(b3 & 0x3F);
                if (cp >= 0x10000 && cp <= 0x10FFFF) {
                    if (out + 2 > dst_cap) break;
                    cp -= 0x10000;
                    dst[out++] = (jchar)(0xD800 + (cp >> 10));
                    dst[out++] = (jchar)(0xDC00 + (cp & 0x3FF));
                    p += 4;
                    continue;
                }
            }
            dst[out++] = 0xFFFD;
            p += 1;
        } else {
            dst[out++] = 0xFFFD;
            p += 1;
        }
    }
    return out;
}

static void record_hl_failure(const char *context, hl_runtime_status status, vdynamic *exception) {
    if (exception != NULL) {
        hl_add_root(&exception);
        const uchar *ustr = hl_to_string(exception);
        const char *utf8 = ustr ? hl_to_utf8(ustr) : NULL;
        const char *msg = utf8 ? utf8 : "<null exception>";
        snprintf(last_error, sizeof(last_error), "%s threw: %s", context, msg);
        __android_log_print(ANDROID_LOG_ERROR, TAG, "%s (status %d)", last_error, (int)status);
        hl_print_uncaught_exception(exception);
        hl_remove_root(&exception);
    } else if (status != HL_RUNTIME_OK) {
        snprintf(last_error, sizeof(last_error), "%s failed (status %d)", context, (int)status);
        __android_log_print(ANDROID_LOG_ERROR, TAG, "%s", last_error);
    }
}

JNIEXPORT jstring JNICALL Java_com_exosuit_mobile_HaxeonRuntime_lastError(JNIEnv *env, jobject self) {
    (void)self;
    jchar utf16[sizeof(last_error)];
    jsize len = 0;
    pthread_mutex_lock(&lock);
    if (last_error[0]) {
        len = utf8_to_utf16(last_error, utf16, (jsize)(sizeof(utf16) / sizeof(utf16[0])));
    }
    pthread_mutex_unlock(&lock);
    return len > 0 ? (*env)->NewString(env, utf16, len) : NULL;
}

JNIEXPORT jint JNICALL Java_com_exosuit_mobile_HaxeonRuntime_load(JNIEnv *env, jobject self, jobject asset_manager, jstring override_directory) {
    (void)self;
    ensure_stdio_redirect();
    AAssetManager *assets = asset_manager ? AAssetManager_fromJava(env, asset_manager) : NULL;
    const char *override_path = override_directory ? (*env)->GetStringUTFChars(env, override_directory, NULL) : NULL;
    asset_view code = {0}, identity = {0}, entry_text = {0};
    int parsed[ENTRY_COUNT], parsed_hooks[2] = {-1, -1}, marker = 0, registered = 0, was_ui = 0;
    char names[ENTRY_COUNT + 2][ENTRY_NAME_LIMIT];
    int name_count = 0;
    jint answer = -1;
    if (!assets || !read_source_view(assets, override_path, "ui.hl", ASSET_LIMIT, 1, &code) ||
        !read_source_view(assets, override_path, "ui.hli", ASSET_LIMIT, 0, &identity) ||
        !read_source_view(assets, override_path, "ui.entries", 1024, 0, &entry_text) ||
        !parse_entries(entry_text.data, entry_text.length, names, &name_count)) {
        pthread_mutex_lock(&lock);
        snprintf(last_error, sizeof(last_error), "ui.hl, ui.hli or ui.entries is missing or malformed");
        pthread_mutex_unlock(&lock);
        __android_log_print(ANDROID_LOG_ERROR, TAG, "%s", last_error);
        goto cleanup;
    }
    pthread_mutex_lock(&lock);
    clear_last_error();
    /* Loaded by an earlier Activity instance in this process: the module and its init already ran, so loading is a no-op. */
    if (module) { answer = 0; goto unlock; }
    if (!runtime_ready) {
        hl_global_init();
        hl_setup.file_path = (pchar *)"ui.hl";
        hl_setup.sys_args = NULL;
        hl_setup.sys_nargs = 0;
        hl_sys_init();
        runtime_ready = 1;
    }
    registered = enter_hl_thread(&marker, &was_ui);
    hl_runtime_status status = hl_runtime_module_load(code.data, code.length, identity.data, identity.length, &module);
    if (status != HL_RUNTIME_OK || !module) {
        snprintf(last_error, sizeof(last_error), "module load failed (status %d)", (int)status);
        __android_log_print(ANDROID_LOG_ERROR, TAG, "%s", last_error);
        module = NULL;
    } else {
        /* The loader ran the module's initializer; the entries are found by name. */
        int missing = 0;
        for (int k = 0; k < ENTRY_COUNT; k++) {
            parsed[k] = hl_runtime_module_function_id(module, names[k]);
            if (parsed[k] < 0) {
                snprintf(last_error, sizeof(last_error), "entry %s is not in the module", names[k]);
                __android_log_print(ANDROID_LOG_ERROR, TAG, "%s", last_error);
                missing = 1;
            }
        }
#ifdef EXOSUIT_ALLOW_LIVE_PATCH
        for (int k = 0; k < 2; k++)
            parsed_hooks[k] = ENTRY_COUNT + k < name_count ? hl_runtime_module_function_id(module, names[ENTRY_COUNT + k]) : -1;
#endif
        vdynamic *exception = NULL;
        status = missing ? HL_RUNTIME_BAD_FORMAT : hl_runtime_module_call_void(module, parsed[ENTRY_INIT], &exception);
        if (status == HL_RUNTIME_OK) {
            memcpy(entries, parsed, sizeof(entries));
            memcpy(hooks, parsed_hooks, sizeof(hooks));
            if (!frame_time_box) {
                frame_time_box = hl_alloc_dynamic(&hlt_f64);
                hl_add_root(&frame_time_box);
            }
            maybe_has_request = 1;
            answer = 0;
        } else {
            record_hl_failure("UiBridge.init", status, exception);
            if (hl_runtime_module_release(module) == HL_RUNTIME_OK) module = NULL;
        }
    }
    leave_hl_thread(registered, was_ui);
unlock:
    pthread_mutex_unlock(&lock);
cleanup:
    if (override_path) (*env)->ReleaseStringUTFChars(env, override_directory, override_path);
    free_asset_view(&code);
    free_asset_view(&identity);
    free_asset_view(&entry_text);
    return answer;
}

/*
 * Fast-path primitive frame call (UiBridge.frame): zero Kotlin JSON allocation, zero UTF-8 copy, zero per-frame HL alloc.
 * Returns:
 *   0 = next vsync, > 0 = wake delay in ms, -1 = idle until external event, INT64_MIN = runtime/module failure.
 */
JNIEXPORT jlong JNICALL Java_com_exosuit_mobile_HaxeonRuntime_frame(JNIEnv *env, jobject self, jdouble now_seconds) {
    (void)env; (void)self;
    pthread_mutex_lock(&lock);
    jlong answer = INT64_MIN;
    if (module && entries[ENTRY_FRAME] >= 0) {
        int marker = 0, was_ui = 0;
        int registered = enter_hl_thread(&marker, &was_ui);
        if (!frame_time_box) {
            frame_time_box = hl_alloc_dynamic(&hlt_f64);
            hl_add_root(&frame_time_box);
        }
        frame_time_box->v.d = (double)now_seconds;
        vdynamic *exception = NULL;
        int code = -2;
        hl_runtime_status status = hl_runtime_module_call_i32_object(module, entries[ENTRY_FRAME], frame_time_box, &code, &exception);
        if (status != HL_RUNTIME_OK) {
            record_hl_failure("UiBridge.frame", status, exception);
            answer = INT64_MIN;
        } else if (code <= -2) {
            if (last_error[0] == '\0') snprintf(last_error, sizeof(last_error), "UiBridge.frame returned failure (%d)", code);
            answer = INT64_MIN;
        } else if (code < 0) {
            maybe_has_request = 0;
            answer = -1;
        } else {
            maybe_has_request = (code & FRAME_HAS_REQUEST_BIT) != 0 ? 1 : 0;
            int wake = code & FRAME_WAKE_MASK;
            answer = wake == FRAME_WAKE_IDLE ? -1 : (jlong)wake;
        }
        leave_hl_thread(registered, was_ui);
    }
    pthread_mutex_unlock(&lock);
    return answer;
}

/* Sends one JSON command (UiBridge.commandJSON); returns its result, or -1 if the runtime rejected the call. */
JNIEXPORT jint JNICALL Java_com_exosuit_mobile_HaxeonRuntime_command(JNIEnv *env, jobject self, jbyteArray json) {
    (void)self;
    if (!json) return -1;
    jsize n = (*env)->GetArrayLength(env, json);
    if (n < 0 || n > COMMAND_LIMIT) return -1;
    pthread_mutex_lock(&lock);
    jint answer = -1;
    if (module) {
        int marker = 0, was_ui = 0;
        int registered = enter_hl_thread(&marker, &was_ui);
        /* hl.Bytes argument: 4-byte big-endian length, then the JSON text. */
        vbyte *bytes = hl_alloc_bytes(n + 4);
        hl_add_root(&bytes);
        bytes[0] = (vbyte)(n >> 24); bytes[1] = (vbyte)(n >> 16); bytes[2] = (vbyte)(n >> 8); bytes[3] = (vbyte)n;
        if (n) (*env)->GetByteArrayRegion(env, json, 0, n, (jbyte *)(bytes + 4));
        vdynamic *box = hl_alloc_dynamic(&hlt_bytes);
        hl_add_root(&box);
        box->v.bytes = bytes;
        vdynamic *exception = NULL;
        int code = 0;
        hl_runtime_status status = hl_runtime_module_call_i32_object(module, entries[ENTRY_COMMAND], box, &code, &exception);
        if (status == HL_RUNTIME_OK) {
            answer = code;
            maybe_has_request = 1;
        } else {
            record_hl_failure("UiBridge.commandJSON", status, exception);
            answer = -1;
        }
        hl_remove_root(&box);
        hl_remove_root(&bytes);
        leave_hl_thread(registered, was_ui);
    }
    pthread_mutex_unlock(&lock);
    return answer;
}

/*
 * The next request the Haxe module has for the host (UiBridge.takeHostRequest), or null. The buffer is allocated once and
 * wiped after each copy: requests can carry credentials. Fast-exits with zero HL call when the last frame reported none.
 */
JNIEXPORT jbyteArray JNICALL Java_com_exosuit_mobile_HaxeonRuntime_takeRequest(JNIEnv *env, jobject self) {
    (void)self;
    jbyteArray out = NULL;
    pthread_mutex_lock(&lock);
    if (module && maybe_has_request) {
        int marker = 0, was_ui = 0;
        int registered = enter_hl_thread(&marker, &was_ui);
        if (!request_buffer) {
            request_buffer = hl_alloc_bytes(REQUEST_CAPACITY);
            hl_add_root(&request_buffer);
        }
        if (!request_buffer_box) {
            request_buffer_box = hl_alloc_dynamic(&hlt_bytes);
            hl_add_root(&request_buffer_box);
            request_buffer_box->v.bytes = request_buffer;
        }
        request_buffer[0] = (vbyte)(REQUEST_CAPACITY >> 24); request_buffer[1] = (vbyte)(REQUEST_CAPACITY >> 16);
        request_buffer[2] = (vbyte)(REQUEST_CAPACITY >> 8); request_buffer[3] = (vbyte)REQUEST_CAPACITY;
        vdynamic *exception = NULL;
        int length = 0;
        hl_runtime_status status = hl_runtime_module_call_i32_object(module, entries[ENTRY_REQUEST], request_buffer_box, &length, &exception);
        if (status != HL_RUNTIME_OK) {
            record_hl_failure("UiBridge.takeHostRequest", status, exception);
            maybe_has_request = 0;
        } else if (length > 0 && length <= REQUEST_CAPACITY - 4) {
            out = (*env)->NewByteArray(env, length);
            if (out) (*env)->SetByteArrayRegion(env, out, 0, length, (jbyte *)(request_buffer + 4));
            memset(request_buffer + 4, 0, (size_t)length);
        } else {
            maybe_has_request = 0;
        }
        leave_hl_thread(registered, was_ui);
    }
    pthread_mutex_unlock(&lock);
    return out;
}

/*
 * Debug builds only: applies one live patch (HLP bytes made by the desktop's `haxeon build --live`) to the running module
 * without restarting. Disabled in Release builds.
 */
JNIEXPORT jint JNICALL Java_com_exosuit_mobile_HaxeonRuntime_patch(JNIEnv *env, jobject self, jbyteArray hlp) {
#ifndef EXOSUIT_ALLOW_LIVE_PATCH
    (void)env; (void)self; (void)hlp;
    __android_log_print(ANDROID_LOG_WARN, TAG, "HaxeonRuntime.patch is disabled in Release builds");
    return -1;
#else
    (void)self;
    if (!hlp) return -1;
    jsize n = (*env)->GetArrayLength(env, hlp);
    if (n <= 0 || n > ASSET_LIMIT) return -1;
    unsigned char *bytes = malloc((size_t)n);
    if (!bytes) return -1;
    (*env)->GetByteArrayRegion(env, hlp, 0, n, (jbyte *)bytes);
    pthread_mutex_lock(&lock);
    jint answer = -1;
    if (module) {
        int marker = 0, was_ui = 0;
        int registered = enter_hl_thread(&marker, &was_ui);
        vdynamic *exception = NULL;
        if (hooks[HOOK_RELEASE] >= 0) {
            hl_runtime_status rstatus = hl_runtime_module_call_void(module, hooks[HOOK_RELEASE], &exception);
            if (rstatus != HL_RUNTIME_OK) record_hl_failure("UiBridge.liveRelease", rstatus, exception);
        }
        hl_runtime_status status = hl_runtime_module_apply_hlp(module, bytes, (int)n);
        exception = NULL;
        if (hooks[HOOK_REBUILD] >= 0) {
            hl_runtime_status bstatus = hl_runtime_module_call_void(module, hooks[HOOK_REBUILD], &exception);
            if (bstatus != HL_RUNTIME_OK) record_hl_failure("UiBridge.liveRebuild", bstatus, exception);
        }
        if (status != HL_RUNTIME_OK) {
            const uchar *message = hl_runtime_module_patch_message(module);
            char text[256] = {0};
            for (int i = 0; message && message[i] && i < 255; i++) text[i] = (char)(message[i] < 128 ? message[i] : '?');
            __android_log_print(ANDROID_LOG_ERROR, TAG, "patch rejected (status %d): %s", (int)status, text);
        }
        answer = (jint)status;
        leave_hl_thread(registered, was_ui);
    }
    pthread_mutex_unlock(&lock);
    free(bytes);
    return answer;
#endif
}

/* The runtime stays initialised after dispose: repeated hl_global_init/free across threads is not safe. */
JNIEXPORT jint JNICALL Java_com_exosuit_mobile_HaxeonRuntime_dispose(JNIEnv *env, jobject self) {
    (void)env; (void)self;
    pthread_mutex_lock(&lock);
    jint answer = 0;
    if (module) {
        int marker = 0, was_ui = 0;
        int registered = enter_hl_thread(&marker, &was_ui);
        if (hl_runtime_module_release(module) == HL_RUNTIME_OK) module = NULL; else answer = -1;
        leave_hl_thread(registered, was_ui);
    }
    pthread_mutex_unlock(&lock);
    return answer;
}

/* A GLES 3 surface on the NativeKit host (NativeKitHost.handle()). Returns the surface id, or 0. */
JNIEXPORT jlong JNICALL Java_com_exosuit_mobile_HaxeonRuntime_createSurface(JNIEnv *env, jobject self, jlong host, jint width, jint height) {
    (void)env; (void)self;
    if (host <= 0 || (uint64_t)host > UINT32_MAX || width <= 0 || height <= 0) return 0;
    nk_surface_options options = {0};
    nk_surface surface = NK_INVALID_HANDLE;
    options.struct_size = sizeof(options);
    options.api = NK_GRAPHICS_OPENGL_ES;
    options.major_version = 3;
    options.flags = NK_SURFACE_STENCIL;
    options.width = width;
    options.height = height;
    return nk_surface_create((nk_handle)host, &options, &surface) == NK_OK ? (jlong)surface : 0;
}

JNIEXPORT jint JNICALL Java_com_exosuit_mobile_HaxeonRuntime_resizeSurface(JNIEnv *env, jobject self, jlong surface, jint width, jint height) {
    (void)env; (void)self;
    if (surface <= 0 || (uint64_t)surface > UINT32_MAX || width <= 0 || height <= 0) return -1;
    return (jint)nk_surface_set_bounds((nk_surface)surface, 0, 0, width, height);
}
