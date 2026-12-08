#include <stdint.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wincodec.h>
#include <objidl.h>
#include <atomic>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>
#define EXPORT extern "C" __declspec(dllexport)
#else
#define EXPORT extern "C" __attribute__((visibility("default")))
#endif

#ifdef _WIN32
static const int CLIPBOARD_IMAGE_PENDING = -3;

struct AsyncClipboardEncode {
    std::atomic<bool> done{false};
    int result = -2;
    std::vector<uint8_t> data;
};

static std::mutex g_clipboard_encode_mutex;
static std::shared_ptr<AsyncClipboardEncode> g_clipboard_encode_job;

static int encode_bitmap(HBITMAP bitmap, uint8_t *output, int capacity) {
    BITMAP info = {};
    if (!bitmap || !output || capacity <= 0 || !GetObject(bitmap, sizeof(info), &info) || info.bmWidth <= 0 || info.bmHeight <= 0 ||
        info.bmWidth > 4096 || info.bmHeight > 4096 || (int64_t)info.bmWidth * info.bmHeight > 16777216) return -1;
    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    IWICImagingFactory *factory = nullptr; IWICBitmap *source = nullptr;
    IWICBitmapEncoder *encoder = nullptr; IWICBitmapFrameEncode *frame = nullptr;
    IStream *stream = nullptr; IPropertyBag2 *properties = nullptr;
    HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory));
    if (SUCCEEDED(hr)) hr = factory->CreateBitmapFromHBITMAP(bitmap, nullptr, WICBitmapIgnoreAlpha, &source);
    if (SUCCEEDED(hr)) hr = CreateStreamOnHGlobal(nullptr, TRUE, &stream);
    if (SUCCEEDED(hr)) hr = factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder);
    if (SUCCEEDED(hr)) hr = encoder->Initialize(stream, WICBitmapEncoderNoCache);
    if (SUCCEEDED(hr)) hr = encoder->CreateNewFrame(&frame, &properties);
    if (SUCCEEDED(hr)) hr = frame->Initialize(properties);
    if (SUCCEEDED(hr)) hr = frame->SetSize((UINT)info.bmWidth, (UINT)info.bmHeight);
    WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
    if (SUCCEEDED(hr)) hr = frame->SetPixelFormat(&format);
    if (SUCCEEDED(hr)) hr = frame->WriteSource(source, nullptr);
    if (SUCCEEDED(hr)) hr = frame->Commit();
    if (SUCCEEDED(hr)) hr = encoder->Commit();
    int result = -2;
    if (SUCCEEDED(hr)) {
        STATSTG stat = {}; hr = stream->Stat(&stat, STATFLAG_NONAME);
        if (SUCCEEDED(hr) && stat.cbSize.HighPart == 0 && stat.cbSize.LowPart > 0) {
            ULONG size = stat.cbSize.LowPart;
            if (size > (ULONG)capacity) result = -1;
            else { LARGE_INTEGER zero = {}; ULONG read = 0;
                if (SUCCEEDED(stream->Seek(zero, STREAM_SEEK_SET, nullptr)) && SUCCEEDED(stream->Read(output, size, &read)) && read == size) result = (int)size;
            }
        }
    }
    if (properties) properties->Release(); if (frame) frame->Release(); if (encoder) encoder->Release();
    if (stream) stream->Release(); if (source) source->Release(); if (factory) factory->Release();
    if (SUCCEEDED(init)) CoUninitialize(); return result;
}
#endif

// Returns zero when no image is present (including ordinary text), a positive
// PNG byte count, or a negative value for an image that could not be pasted.
EXPORT int exosuit_clipboard_image(uint8_t *output, int capacity) {
#ifdef _WIN32
    if (!output || capacity <= 0 || !OpenClipboard(nullptr)) return 0;
    if (IsClipboardFormatAvailable(CF_UNICODETEXT)) { CloseClipboard(); return 0; }
    UINT png = RegisterClipboardFormatW(L"PNG");
    if (png && IsClipboardFormatAvailable(png)) {
        HGLOBAL data = (HGLOBAL)GetClipboardData(png);
        SIZE_T size = data ? GlobalSize(data) : 0;
        if (!size || size > (SIZE_T)capacity) { CloseClipboard(); return -1; }
        void *p = GlobalLock(data);
        if (!p) { CloseClipboard(); return -2; }
        memcpy(output, p, size); GlobalUnlock(data); CloseClipboard(); return (int)size;
    }
    if (!IsClipboardFormatAvailable(CF_BITMAP)) { CloseClipboard(); return 0; }
    HBITMAP original = (HBITMAP)GetClipboardData(CF_BITMAP);
    BITMAP info = {};
    if (!original || !GetObject(original, sizeof(info), &info) || info.bmWidth <= 0 || info.bmHeight <= 0 ||
        info.bmWidth > 4096 || info.bmHeight > 4096 || (int64_t)info.bmWidth * info.bmHeight > 16777216) {
        CloseClipboard(); return -1;
    }
    HBITMAP bitmap = (HBITMAP)CopyImage(original, IMAGE_BITMAP, 0, 0, LR_CREATEDIBSECTION);
    CloseClipboard();
    if (!bitmap) return -2;
    int result = encode_bitmap(bitmap, output, capacity);
    DeleteObject(bitmap); return result;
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
    if (!output || capacity <= 0 || !OpenClipboard(nullptr)) return 0;
    if (IsClipboardFormatAvailable(CF_UNICODETEXT)) { CloseClipboard(); return 0; }
    UINT png = RegisterClipboardFormatW(L"PNG");
    if (png && IsClipboardFormatAvailable(png)) {
        HGLOBAL data = (HGLOBAL)GetClipboardData(png);
        SIZE_T size = data ? GlobalSize(data) : 0;
        if (!size || size > (SIZE_T)capacity) { CloseClipboard(); return -1; }
        void *p = GlobalLock(data);
        if (!p) { CloseClipboard(); return -2; }
        memcpy(output, p, size); GlobalUnlock(data); CloseClipboard(); return (int)size;
    }
    if (!IsClipboardFormatAvailable(CF_BITMAP)) { CloseClipboard(); return 0; }
    HBITMAP original = (HBITMAP)GetClipboardData(CF_BITMAP);
    BITMAP info = {};
    if (!original || !GetObject(original, sizeof(info), &info) || info.bmWidth <= 0 || info.bmHeight <= 0 ||
        info.bmWidth > 4096 || info.bmHeight > 4096 || (int64_t)info.bmWidth * info.bmHeight > 16777216) {
        CloseClipboard(); return -1;
    }
    HBITMAP bitmap = (HBITMAP)CopyImage(original, IMAGE_BITMAP, 0, 0, LR_CREATEDIBSECTION);
    CloseClipboard();
    if (!bitmap) return -2;
    auto job = std::make_shared<AsyncClipboardEncode>();
    {
        std::lock_guard<std::mutex> lock(g_clipboard_encode_mutex);
        g_clipboard_encode_job = job;
    }
    try {
        std::thread([job, bitmap, capacity]() {
            job->data.resize((size_t)capacity);
            int encoded = encode_bitmap(bitmap, job->data.data(), capacity);
            DeleteObject(bitmap);
            if (encoded > 0) job->data.resize((size_t)encoded);
            else job->data.clear();
            job->result = encoded;
            job->done.store(true, std::memory_order_release);
        }).detach();
    } catch (...) {
        DeleteObject(bitmap);
        std::lock_guard<std::mutex> lock(g_clipboard_encode_mutex);
        if (g_clipboard_encode_job == job) g_clipboard_encode_job.reset();
        return -2;
    }
    return CLIPBOARD_IMAGE_PENDING;
#else
    (void)output; (void)capacity; return 0;
#endif
}

// Polls the background bitmap PNG encode job. Returns -3 while still encoding, 0 if no job,
// > 0 when bytes were copied into output, or -1/-2 on failure.
EXPORT int exosuit_clipboard_image_poll(uint8_t *output, int capacity) {
#ifdef _WIN32
    std::shared_ptr<AsyncClipboardEncode> job;
    {
        std::lock_guard<std::mutex> lock(g_clipboard_encode_mutex);
        job = g_clipboard_encode_job;
        if (!job) return 0;
        if (!job->done.load(std::memory_order_acquire)) return CLIPBOARD_IMAGE_PENDING;
        g_clipboard_encode_job.reset();
    }
    int result = job->result;
    if (result > 0) {
        if (!output || result > capacity || (size_t)result > job->data.size()) return -1;
        memcpy(output, job->data.data(), (size_t)result);
    }
    return result;
#else
    (void)output; (void)capacity; return 0;
#endif
}

EXPORT void exosuit_clipboard_image_cancel() {
#ifdef _WIN32
    std::lock_guard<std::mutex> lock(g_clipboard_encode_mutex);
    g_clipboard_encode_job.reset();
#endif
}
