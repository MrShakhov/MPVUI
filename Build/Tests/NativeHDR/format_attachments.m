/* Exercise the production format-cache comparison while another thread
 * changes the buffer's attachments, as a paused redraw allows: the output
 * reads a buffer the display layer still holds. */
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>

#include "format_attachments_functions.h"

static CVPixelBufferRef buffer;
static atomic_bool stop;

static void *change_attachments(void *unused) {
    (void)unused;
    for (unsigned i = 0; !atomic_load(&stop); i++) {
        CVBufferSetAttachment(buffer, (i & 1) ? CFSTR("A") : CFSTR("B"), kCFBooleanTrue,
                              kCVAttachmentMode_ShouldPropagate);
        CVBufferRemoveAttachment(buffer, (i & 2) ? CFSTR("A") : CFSTR("B"));
    }
    return NULL;
}

int main(void) {
    assert(CVPixelBufferCreate(NULL, 16, 16, kCVPixelFormatType_32BGRA, NULL, &buffer) == kCVReturnSuccess);
    for (int i = 0; i < 8; i++) {
        CFStringRef key = CFStringCreateWithFormat(NULL, NULL, CFSTR("key-%d"), i);
        CVBufferSetAttachment(buffer, key, kCFBooleanTrue, kCVAttachmentMode_ShouldPropagate);
        CFRelease(key);
    }

    // The cached copy is the caller's own and compares equal until a change.
    bool equal = false;
    CFDictionaryRef cached = copy_format_attachments(buffer, NULL, &equal);
    assert(cached && !equal);
    CFDictionaryRef same = copy_format_attachments(buffer, cached, &equal);
    assert(same && same != cached && equal);
    CFRelease(same);
    CVBufferSetAttachment(buffer, CFSTR("changed"), kCFBooleanTrue, kCVAttachmentMode_ShouldPropagate);
    CFDictionaryRef changed = copy_format_attachments(buffer, cached, &equal);
    assert(!equal && CFDictionaryGetCount(cached) == 8);
    CFRelease(changed);
    CVBufferRemoveAttachment(buffer, CFSTR("changed"));

    // The writer keeps the count at 8 to 10 keys, so comparisons with the
    // cached 8 enumerate. Reading the buffer's own dictionary here aborts with
    // "was mutated while being enumerated".
    pthread_t writer;
    assert(pthread_create(&writer, NULL, change_attachments, NULL) == 0);
    for (int i = 0; i < 1000000; i++) {
        CFDictionaryRef attachments = copy_format_attachments(buffer, cached, &equal);
        if (attachments)
            CFRelease(attachments);
    }
    atomic_store(&stop, true);
    pthread_join(writer, NULL);
    CFRelease(cached);
    CVPixelBufferRelease(buffer);
    puts("Format attachments: an owned copy, compared while another thread changes them passed");
    return 0;
}
