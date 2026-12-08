#include <stdint.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wincodec.h>
#include <objidl.h>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <new>
#include <vector>
#define EXPORT extern "C" __declspec(dllexport)
#else
#define EXPORT extern "C" __attribute__((visibility("default")))
#endif

#ifdef _WIN32
static const int CLIPBOARD_IMAGE_PENDING = -3;

struct OwnedBitmap {
    HBITMAP handle = nullptr;
    OwnedBitmap() = default;
    explicit OwnedBitmap(HBITMAP h) noexcept : handle(h) {}
    ~OwnedBitmap() { reset(); }
    OwnedBitmap(const OwnedBitmap&) = delete;
    OwnedBitmap& operator=(const OwnedBitmap&) = delete;
    OwnedBitmap(OwnedBitmap&& other) noexcept : handle(other.handle) { other.handle = nullptr; }
    OwnedBitmap& operator=(OwnedBitmap&& other) noexcept {
        if (this != &other) {
            reset();
            handle = other.handle;
            other.handle = nullptr;
        }
        return *this;
    }
    void reset(HBITMAP next = nullptr) noexcept {
        if (handle) DeleteObject(handle);
        handle = next;
    }
};

static int encode_bitmap_impl(
    HBITMAP bitmap,
    uint8_t *output,
    int capacity,
    std::vector<uint8_t> *out_vec,
    const std::atomic<uint64_t> *cancel_gen = nullptr,
    uint64_t expected_gen = 0
) {
    auto is_cancelled = [&]() -> bool {
        return cancel_gen && cancel_gen->load(std::memory_order_acquire) != expected_gen;
    };
    BITMAP info = {};
    if (!bitmap || (!output && !out_vec) || capacity <= 0) return -2;
    if (!GetObject(bitmap, sizeof(info), &info)) return -2;
    if (info.bmWidth <= 0 || info.bmHeight <= 0 ||
        info.bmWidth > 4096 || info.bmHeight > 4096 || (int64_t)info.bmWidth * info.bmHeight > 16777216) return -1;
    if (is_cancelled()) return 0;

    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    IWICImagingFactory *factory = nullptr; IWICBitmap *source = nullptr;
    IWICBitmapEncoder *encoder = nullptr; IWICBitmapFrameEncode *frame = nullptr;
    IStream *stream = nullptr; IPropertyBag2 *properties = nullptr;
    int result = -2;
    try {
        HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory));
        if (SUCCEEDED(hr) && !is_cancelled()) hr = factory->CreateBitmapFromHBITMAP(bitmap, nullptr, WICBitmapIgnoreAlpha, &source);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = CreateStreamOnHGlobal(nullptr, TRUE, &stream);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = encoder->Initialize(stream, WICBitmapEncoderNoCache);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = encoder->CreateNewFrame(&frame, &properties);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = frame->Initialize(properties);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = frame->SetSize((UINT)info.bmWidth, (UINT)info.bmHeight);
        WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
        if (SUCCEEDED(hr) && !is_cancelled()) hr = frame->SetPixelFormat(&format);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = frame->WriteSource(source, nullptr);
        if (SUCCEEDED(hr) && !is_cancelled()) hr = frame->Commit();
        if (SUCCEEDED(hr) && !is_cancelled()) hr = encoder->Commit();
        if (is_cancelled()) {
            result = 0;
        } else if (SUCCEEDED(hr)) {
            STATSTG stat = {};
            hr = stream->Stat(&stat, STATFLAG_NONAME);
            if (SUCCEEDED(hr) && (stat.cbSize.HighPart > 0 || stat.cbSize.LowPart > 0)) {
                if (stat.cbSize.HighPart > 0 || stat.cbSize.LowPart > (ULONG)capacity) {
                    result = -1;
                } else {
                    ULONG size = stat.cbSize.LowPart;
                    LARGE_INTEGER zero = {};
                    ULONG read = 0;
                    uint8_t *dest = output;
                    if (out_vec) {
                        out_vec->resize((size_t)size);
                        dest = out_vec->data();
                    }
                    if (SUCCEEDED(stream->Seek(zero, STREAM_SEEK_SET, nullptr)) && SUCCEEDED(stream->Read(dest, size, &read)) && read == size) {
                        result = (int)size;
                    } else if (out_vec) {
                        out_vec->clear();
                    }
                }
            }
        }
    } catch (...) {
        if (out_vec) out_vec->clear();
        result = -2;
    }
    if (properties) properties->Release(); if (frame) frame->Release(); if (encoder) encoder->Release();
    if (stream) stream->Release(); if (source) source->Release(); if (factory) factory->Release();
    if (SUCCEEDED(init)) CoUninitialize();
    return result;
}

class ClipboardEncodeWorker {
public:
    int submit(OwnedBitmap bitmap, int capacity) {
        std::unique_lock<std::mutex> lock(mu_);
        if (!worker_started_) {
            HMODULE self = nullptr;
            if (!GetModuleHandleExW(
                    GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                    (LPCWSTR)(const void *)&ClipboardEncodeWorker::thread_proc, &self)) {
                return -2;
            }
            HANDLE thread = CreateThread(nullptr, 0, &ClipboardEncodeWorker::thread_proc, this, 0, nullptr);
            if (!thread) return -2;
            CloseHandle(thread);
            worker_started_ = true;
        }
        uint64_t gen = ++next_gen_;
        active_gen_ = gen;
        atomic_active_gen_.store(gen, std::memory_order_release);
        pending_bitmap_ = std::move(bitmap);
        pending_gen_ = gen;
        pending_capacity_ = capacity;
        has_pending_ = true;
        has_result_ = false;
        result_gen_ = 0;
        result_code_ = -2;
        result_data_.clear();
        result_data_.shrink_to_fit();
        lock.unlock();
        cv_.notify_one();
        return CLIPBOARD_IMAGE_PENDING;
    }

    int poll(uint8_t *output, int capacity) {
        int code = 0;
        std::vector<uint8_t> data;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (active_gen_ == 0) return 0;
            if (!has_result_ || result_gen_ != active_gen_) return CLIPBOARD_IMAGE_PENDING;
            code = result_code_;
            data = std::move(result_data_);
            has_result_ = false;
            result_gen_ = 0;
            result_code_ = -2;
            active_gen_ = 0;
            atomic_active_gen_.store(0, std::memory_order_release);
        }
        if (code > 0) {
            if (!output || code > capacity || (size_t)code > data.size()) return -1;
            memcpy(output, data.data(), (size_t)code);
        }
        return code;
    }

    void cancel() {
        std::lock_guard<std::mutex> lock(mu_);
        active_gen_ = 0;
        atomic_active_gen_.store(0, std::memory_order_release);
        has_pending_ = false;
        pending_bitmap_.reset();
        pending_gen_ = 0;
        pending_capacity_ = 0;
        has_result_ = false;
        result_gen_ = 0;
        result_code_ = -2;
        result_data_.clear();
        result_data_.shrink_to_fit();
    }

private:
    static DWORD WINAPI thread_proc(LPVOID param) {
        auto *self = static_cast<ClipboardEncodeWorker *>(param);
        if (self) self->run();
        return 0;
    }

    void run() noexcept {
        try {
            for (;;) {
                OwnedBitmap bitmap;
                uint64_t gen = 0;
                int capacity = 0;
                {
                    std::unique_lock<std::mutex> lock(mu_);
                    cv_.wait(lock, [this]() { return has_pending_; });
                    bitmap = std::move(pending_bitmap_);
                    gen = pending_gen_;
                    capacity = pending_capacity_;
                    has_pending_ = false;
                    pending_gen_ = 0;
                    pending_capacity_ = 0;
                }
                if (atomic_active_gen_.load(std::memory_order_acquire) != gen) {
                    bitmap.reset();
                    continue;
                }
                std::vector<uint8_t> encoded_data;
                int encoded = -2;
                try {
                    encoded = encode_bitmap_impl(bitmap.handle, nullptr, capacity, &encoded_data, &atomic_active_gen_, gen);
                } catch (...) {
                    encoded = -2;
                    encoded_data.clear();
                }
                bitmap.reset();
                std::lock_guard<std::mutex> lock(mu_);
                if (active_gen_ == gen) {
                    has_result_ = true;
                    result_gen_ = gen;
                    result_code_ = encoded;
                    result_data_ = std::move(encoded_data);
                }
            }
        } catch (...) {
        }
    }

    std::mutex mu_;
    std::condition_variable cv_;
    bool worker_started_ = false;
    uint64_t next_gen_ = 0;
    uint64_t active_gen_ = 0;
    std::atomic<uint64_t> atomic_active_gen_{0};

    bool has_pending_ = false;
    OwnedBitmap pending_bitmap_;
    uint64_t pending_gen_ = 0;
    int pending_capacity_ = 0;

    bool has_result_ = false;
    uint64_t result_gen_ = 0;
    int result_code_ = -2;
    std::vector<uint8_t> result_data_;
};

static std::mutex g_worker_init_mutex;
static ClipboardEncodeWorker *g_worker = nullptr;

static ClipboardEncodeWorker *get_worker(bool create) noexcept {
    try {
        std::lock_guard<std::mutex> lock(g_worker_init_mutex);
        if (!g_worker && create) g_worker = new (std::nothrow) ClipboardEncodeWorker();
        return g_worker;
    } catch (...) {
        return nullptr;
    }
}
#endif

// Returns zero when no image is present (including ordinary text), a positive
// PNG byte count, or a negative value for an image that could not be pasted.
EXPORT int exosuit_clipboard_image(uint8_t *output, int capacity) {
#ifdef _WIN32
    try {
        if (!output || capacity <= 0 || !OpenClipboard(nullptr)) return 0;
        if (IsClipboardFormatAvailable(CF_UNICODETEXT)) { CloseClipboard(); return 0; }
        UINT png = RegisterClipboardFormatW(L"PNG");
        if (png && IsClipboardFormatAvailable(png)) {
            HGLOBAL data = (HGLOBAL)GetClipboardData(png);
            if (!data) { CloseClipboard(); return -2; }
            SIZE_T size = GlobalSize(data);
            if (!size) { CloseClipboard(); return -2; }
            if (size > (SIZE_T)capacity) { CloseClipboard(); return -1; }
            void *p = GlobalLock(data);
            if (!p) { CloseClipboard(); return -2; }
            memcpy(output, p, size); GlobalUnlock(data); CloseClipboard(); return (int)size;
        }
        if (!IsClipboardFormatAvailable(CF_BITMAP)) { CloseClipboard(); return 0; }
        HBITMAP original = (HBITMAP)GetClipboardData(CF_BITMAP);
        if (!original) { CloseClipboard(); return -2; }
        BITMAP info = {};
        if (!GetObject(original, sizeof(info), &info)) { CloseClipboard(); return -2; }
        if (info.bmWidth <= 0 || info.bmHeight <= 0 ||
            info.bmWidth > 4096 || info.bmHeight > 4096 || (int64_t)info.bmWidth * info.bmHeight > 16777216) {
            CloseClipboard(); return -1;
        }
        OwnedBitmap bitmap((HBITMAP)CopyImage(original, IMAGE_BITMAP, 0, 0, LR_CREATEDIBSECTION));
        CloseClipboard();
        if (!bitmap.handle) return -2;
        return encode_bitmap_impl(bitmap.handle, output, capacity, nullptr);
    } catch (...) {
        return -2;
    }
#else
    (void)output; (void)capacity; return 0;
#endif
}

// Fast UI-thread check: returns 1 only when clipboard holds an image and no Unicode text.
EXPORT int exosuit_clipboard_has_image() {
#ifdef _WIN32
    if (!OpenClipboard(nullptr)) return 0;
    if (IsClipboardFormatAvailable(CF_UNICODETEXT)) { CloseClipboard(); return 0; }
    UINT png = RegisterClipboardFormatW(L"PNG");
    int has = ((png && IsClipboardFormatAvailable(png)) || IsClipboardFormatAvailable(CF_BITMAP)) ? 1 : 0;
    CloseClipboard();
    return has;
#else
    return 0;
#endif
}

// Fast UI-thread clipboard image read. Returns:
//   > 0 : PNG bytes copied immediately into output
//     0 : no image present (or Unicode text present)
//    -1 : image exceeds size/dimension limits
//    -2 : read failure
//    -3 : bitmap copied; PNG encoding is running on a worker thread (poll with exosuit_clipboard_image_poll)
EXPORT int exosuit_clipboard_image_begin(uint8_t *output, int capacity) {
#ifdef _WIN32
    try {
        if (!output || capacity <= 0 || !OpenClipboard(nullptr)) return 0;
        if (IsClipboardFormatAvailable(CF_UNICODETEXT)) { CloseClipboard(); return 0; }
        UINT png = RegisterClipboardFormatW(L"PNG");
        if (png && IsClipboardFormatAvailable(png)) {
            HGLOBAL data = (HGLOBAL)GetClipboardData(png);
            if (!data) { CloseClipboard(); return -2; }
            SIZE_T size = GlobalSize(data);
            if (!size) { CloseClipboard(); return -2; }
            if (size > (SIZE_T)capacity) { CloseClipboard(); return -1; }
            void *p = GlobalLock(data);
            if (!p) { CloseClipboard(); return -2; }
            memcpy(output, p, size); GlobalUnlock(data); CloseClipboard(); return (int)size;
        }
        if (!IsClipboardFormatAvailable(CF_BITMAP)) { CloseClipboard(); return 0; }
        HBITMAP original = (HBITMAP)GetClipboardData(CF_BITMAP);
        if (!original) { CloseClipboard(); return -2; }
        BITMAP info = {};
        if (!GetObject(original, sizeof(info), &info)) { CloseClipboard(); return -2; }
        if (info.bmWidth <= 0 || info.bmHeight <= 0 ||
            info.bmWidth > 4096 || info.bmHeight > 4096 || (int64_t)info.bmWidth * info.bmHeight > 16777216) {
            CloseClipboard(); return -1;
        }
        OwnedBitmap bitmap((HBITMAP)CopyImage(original, IMAGE_BITMAP, 0, 0, LR_CREATEDIBSECTION));
        CloseClipboard();
        if (!bitmap.handle) return -2;
        ClipboardEncodeWorker *worker = get_worker(true);
        if (!worker) return -2;
        return worker->submit(std::move(bitmap), capacity);
    } catch (...) {
        return -2;
    }
#else
    (void)output; (void)capacity; return 0;
#endif
}

// Polls the background bitmap PNG encode job. Returns -3 while still encoding, 0 if no job,
// > 0 when bytes were copied into output, or -1/-2 on failure.
EXPORT int exosuit_clipboard_image_poll(uint8_t *output, int capacity) {
#ifdef _WIN32
    try {
        ClipboardEncodeWorker *worker = get_worker(false);
        if (!worker) return 0;
        return worker->poll(output, capacity);
    } catch (...) {
        return -2;
    }
#else
    (void)output; (void)capacity; return 0;
#endif
}

EXPORT void exosuit_clipboard_image_cancel() {
#ifdef _WIN32
    try {
        ClipboardEncodeWorker *worker = get_worker(false);
        if (worker) worker->cancel();
    } catch (...) {
    }
#endif
}
