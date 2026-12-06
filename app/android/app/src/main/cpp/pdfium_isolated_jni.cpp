#include <algorithm>
#include <cstdint>
#include <cstring>
#include <jni.h>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>

#include "fpdfview.h"

namespace {

std::once_flag g_pdfium_init_once;
std::mutex g_pdfium_mutex;

constexpr int kMaxEdgePx = 8192;
constexpr int64_t kMaxTotalPixels = 50000000;

void EnsurePdfiumInitialized() {
    std::call_once(g_pdfium_init_once, []() {
        FPDF_LIBRARY_CONFIG config{};
        config.version = 2;
        config.m_pUserFontPaths = nullptr;
        config.m_pIsolate = nullptr;
        config.m_v8EmbedderSlot = 0;
        FPDF_InitLibraryWithConfig(&config);
    });
}

struct FdAccessContext {
    int fd;
    unsigned long file_len;
};

int FdGetBlock(void* param, unsigned long position, unsigned char* buf, unsigned long size) {
    auto* ctx = static_cast<FdAccessContext*>(param);
    if (ctx == nullptr || ctx->fd < 0 || buf == nullptr || size == 0) {
        return 0;
    }
    if (position > ctx->file_len || size > ctx->file_len - position) {
        return 0;
    }
    unsigned long total = 0;
    while (total < size) {
        ssize_t n = pread(
            ctx->fd,
            buf + total,
            static_cast<size_t>(size - total),
            static_cast<off_t>(position + total)
        );
        if (n <= 0) {
            return 0;
        }
        total += static_cast<unsigned long>(n);
    }
    return 1;
}

FPDF_DOCUMENT LoadFromFd(int fd, FdAccessContext* ctx) {
    struct stat st{};
    if (fd < 0 || fstat(fd, &st) != 0 || st.st_size <= 0) {
        return nullptr;
    }
    ctx->fd = fd;
    ctx->file_len = static_cast<unsigned long>(st.st_size);

    FPDF_FILEACCESS access{};
    access.m_FileLen = ctx->file_len;
    access.m_GetBlock = &FdGetBlock;
    access.m_Param = ctx;
    return FPDF_LoadCustomDocument(&access, nullptr);
}

}  // namespace

extern "C" JNIEXPORT jint JNICALL
Java_com_offlinepdftoolbox_isolated_PdfiumIsolatedRenderService_nativeGetPageCount(
    JNIEnv* /*env*/,
    jobject /*thiz*/,
    jint in_fd
) {
    EnsurePdfiumInitialized();
    std::lock_guard<std::mutex> lock(g_pdfium_mutex);

    FdAccessContext ctx{};
    FPDF_DOCUMENT doc = LoadFromFd(in_fd, &ctx);
    if (doc == nullptr) {
        return -1;
    }
    int count = FPDF_GetPageCount(doc);
    FPDF_CloseDocument(doc);
    return count;
}

/**
 * Renders [page_index] from [in_fd] into an IntArray `[width, height, argbPixels...]`.
 * Returns nullptr on invalid input, bounds violation, or parse failure.
 */
extern "C" JNIEXPORT jintArray JNICALL
Java_com_offlinepdftoolbox_isolated_PdfiumIsolatedRenderService_nativeRenderPageArgb(
    JNIEnv* env,
    jobject /*thiz*/,
    jint in_fd,
    jint page_index,
    jint max_edge_px
) {
    if (page_index < 0 || max_edge_px <= 0 || max_edge_px > kMaxEdgePx) {
        return nullptr;
    }
    EnsurePdfiumInitialized();
    std::lock_guard<std::mutex> lock(g_pdfium_mutex);

    FdAccessContext ctx{};
    FPDF_DOCUMENT doc = LoadFromFd(in_fd, &ctx);
    if (doc == nullptr) {
        return nullptr;
    }

    const int page_count = FPDF_GetPageCount(doc);
    if (page_index >= page_count) {
        FPDF_CloseDocument(doc);
        return nullptr;
    }

    FPDF_PAGE page = FPDF_LoadPage(doc, page_index);
    if (page == nullptr) {
        FPDF_CloseDocument(doc);
        return nullptr;
    }

    const double pt_w = FPDF_GetPageWidth(page);
    const double pt_h = FPDF_GetPageHeight(page);
    if (pt_w <= 0.0 || pt_h <= 0.0) {
        FPDF_ClosePage(page);
        FPDF_CloseDocument(doc);
        return nullptr;
    }

    const double scale = static_cast<double>(max_edge_px) / std::max(pt_w, pt_h);
    const int width = std::max(1, static_cast<int>(pt_w * scale + 0.5));
    const int height = std::max(1, static_cast<int>(pt_h * scale + 0.5));
    if (width > kMaxEdgePx || height > kMaxEdgePx ||
        static_cast<int64_t>(width) * static_cast<int64_t>(height) > kMaxTotalPixels) {
        FPDF_ClosePage(page);
        FPDF_CloseDocument(doc);
        return nullptr;
    }

    FPDF_BITMAP bitmap = FPDFBitmap_Create(width, height, 0);
    if (bitmap == nullptr) {
        FPDF_ClosePage(page);
        FPDF_CloseDocument(doc);
        return nullptr;
    }

    FPDFBitmap_FillRect(bitmap, 0, 0, width, height, 0xFFFFFFFF);
    FPDF_RenderPageBitmap(bitmap, page, 0, 0, width, height, 0, FPDF_ANNOT);

    const auto* src = static_cast<const uint8_t*>(FPDFBitmap_GetBuffer(bitmap));
    const int stride = FPDFBitmap_GetStride(bitmap);
    const jsize pixel_count = static_cast<jsize>(width * height);
    jintArray out = env->NewIntArray(2 + pixel_count);
    if (out != nullptr && src != nullptr) {
        jint header[2] = {width, height};
        env->SetIntArrayRegion(out, 0, 2, header);
        for (int y = 0; y < height; ++y) {
            const auto* row = reinterpret_cast<const jint*>(src + y * stride);
            env->SetIntArrayRegion(out, 2 + y * width, width, row);
        }
    }

    FPDFBitmap_Destroy(bitmap);
    FPDF_ClosePage(page);
    FPDF_CloseDocument(doc);
    return out;
}
