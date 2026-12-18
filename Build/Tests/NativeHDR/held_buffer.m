/* A paused redraw hands the output the buffer the display layer received
 * last, which the layer may still hold while its own thread reads and adds
 * attachments. The production tagging must never change such a buffer: it
 * hands it over as it is when it already carries every tag, and tags a copy
 * when it needs one now. */
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

// Count the writes to the buffer the layer holds, the production helpers'
// included: an IOSurface buffer returns a new object for its known keys on
// every read, so a write can't be told from the values.
static CVBufferRef watched;
static int writes;
static void counted_set(CVBufferRef buffer, CFStringRef key, CFTypeRef value, CVAttachmentMode mode) {
    writes += buffer == watched;
    (CVBufferSetAttachment)(buffer, key, value, mode);
}
static void counted_remove(CVBufferRef buffer, CFStringRef key) {
    writes += buffer == watched;
    (CVBufferRemoveAttachment)(buffer, key);
}
static void counted_set_all(CVBufferRef buffer, CFDictionaryRef attachments, CVAttachmentMode mode) {
    writes += buffer == watched;
    (CVBufferSetAttachments)(buffer, attachments, mode);
}
static void counted_remove_all(CVBufferRef buffer) {
    writes += buffer == watched;
    (CVBufferRemoveAllAttachments)(buffer);
}
#define CVBufferSetAttachment counted_set
#define CVBufferRemoveAttachment counted_remove
#define CVBufferSetAttachments counted_set_all
#define CVBufferRemoveAllAttachments counted_remove_all
#include "avfoundation_color.h"

#define MPMIN(a, b) ((a) > (b) ? (b) : (a))
struct mp_image_params {
    int w, h, p_w, p_h;
    struct pl_color_repr repr;
    struct pl_color_space color;
};
struct vo {
    struct mp_image_params *params;
};
#include "held_buffer_functions.h"

static CVPixelBufferRef make_buffer(void) {
    CVPixelBufferRef buffer = NULL;
    NSDictionary *attributes = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    assert(CVPixelBufferCreate(NULL, 64, 32, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                               (__bridge CFDictionaryRef)attributes, &buffer) == kCVReturnSuccess);
    assert(CVPixelBufferLockBaseAddress(buffer, 0) == kCVReturnSuccess);
    for (size_t plane = 0; plane < 2; plane++) {
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
        size_t bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane);
        for (size_t i = 0; i < bytes; i++)
            base[i] = (uint8_t)(i * 7 + plane);
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020,
                          kCVAttachmentMode_ShouldPropagate);
    return buffer;
}

static bool same_pixels(CVPixelBufferRef a, CVPixelBufferRef b) {
    assert(CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    assert(CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    bool same = true;
    for (size_t plane = 0; plane < 2; plane++) {
        size_t rows = CVPixelBufferGetHeightOfPlane(a, plane);
        size_t width = CVPixelBufferGetWidthOfPlane(a, plane) * 2 * (plane ? 2 : 1);
        for (size_t y = 0; y < rows; y++) {
            const uint8_t *ra = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(a, plane) +
                                y * CVPixelBufferGetBytesPerRowOfPlane(a, plane);
            const uint8_t *rb = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, plane) +
                                y * CVPixelBufferGetBytesPerRowOfPlane(b, plane);
            same = same && !memcmp(ra, rb, width);
        }
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return same;
}

int main(void) {
    @autoreleasepool {
        struct mp_image_params params = {
            .w = 64, .h = 32, .p_w = 32, .p_h = 27,
            .repr = {.sys = PL_COLOR_SYSTEM_DOLBYVISION},
            .color = {.transfer = PL_COLOR_TRC_PQ},
        };
        struct vo vo = {.params = &params};
        CVPixelBufferRef decoded = make_buffer();
        uint8_t rpu_bytes[] = {0x19, 0x08};
        CFDataRef rpu = CFDataCreate(NULL, rpu_bytes, sizeof(rpu_bytes));
        CVBufferSetAttachment(decoded, CFSTR("DolbyVisionRPUData"), rpu, kCVAttachmentMode_ShouldPropagate);
        CFRelease(rpu);

        // The first handoff tags the decoder's buffer itself.
        CVPixelBufferRef sent = tag_source_buffer(&vo, decoded, &params, true, false);
        assert(sent == decoded);
        CVPixelBufferRelease(sent);
        CFTypeRef par = CVBufferCopyAttachment(decoded, kCVImageBufferPixelAspectRatioKey, NULL);
        assert(par);
        CFRelease(par);
        CFTypeRef transfer = CVBufferCopyAttachment(decoded, kCVImageBufferTransferFunctionKey, NULL);
        assert(transfer && CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ));
        CFRelease(transfer);

        // Redraws of the held buffer write nothing to it, however many.
        watched = decoded;
        for (int redraw = 0; redraw < 3; redraw++) {
            sent = tag_source_buffer(&vo, decoded, &params, true, true);
            assert(sent == decoded);
            CVPixelBufferRelease(sent);
        }
        assert(writes == 0);

        // A tag the held buffer needs now (the aspect changed while paused)
        // goes on a copy with the same pixels and the other attachments.
        params.p_w = params.p_h = 1;
        sent = tag_source_buffer(&vo, decoded, &params, true, true);
        assert(sent && sent != decoded && writes == 0);
        assert(same_pixels(decoded, sent));
        assert(!CVBufferCopyAttachment(sent, kCVImageBufferPixelAspectRatioKey, NULL));
        CFTypeRef copied = CVBufferCopyAttachment(sent, CFSTR("DolbyVisionRPUData"), NULL);
        CFTypeRef original = CVBufferCopyAttachment(decoded, CFSTR("DolbyVisionRPUData"), NULL);
        assert(copied && original && CFEqual(copied, original));
        CFRelease(original);
        CFRelease(copied);
        CVPixelBufferRelease(sent);
        par = CVBufferCopyAttachment(decoded, kCVImageBufferPixelAspectRatioKey, NULL);
        assert(par);
        CFRelease(par);

        // A held buffer that lost its transfer gets it on a copy too.
        CVPixelBufferRef lost = make_buffer();
        CVBufferSetAttachment(lost, CFSTR("DolbyVisionRPUData"), CFSTR("rpu"), kCVAttachmentMode_ShouldPropagate);
        watched = lost;
        sent = tag_source_buffer(&vo, lost, &params, true, true);
        assert(sent && sent != lost && writes == 0);
        transfer = CVBufferCopyAttachment(sent, kCVImageBufferTransferFunctionKey, NULL);
        assert(transfer && CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ));
        CFRelease(transfer);
        CVPixelBufferRelease(sent);
        // Without passthrough the transfer stays as the source left it.
        sent = tag_source_buffer(&vo, lost, &params, false, true);
        assert(sent == lost && writes == 0);
        CVPixelBufferRelease(sent);
        assert(!CVBufferCopyAttachment(lost, kCVImageBufferTransferFunctionKey, NULL));

        CVPixelBufferRelease(lost);
        CVPixelBufferRelease(decoded);
        puts("Held buffer: redraws leave the layer's buffer unchanged, and tags it needs go on a copy passed");
    }
    return 0;
}
