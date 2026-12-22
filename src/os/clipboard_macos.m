#import <AppKit/NSPasteboard.h>
#import <AppKit/NSPasteboardItem.h>
#import <Foundation/NSData.h>
#import <Foundation/NSURL.h>
#import <ImageIO/ImageIO.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdbool.h>
#include <stdint.h>

typedef bool (*ImageReceiver)(void *, const uint8_t *, size_t);

typedef struct {
    CFMutableDataRef data;
    size_t limit;
    bool overflow;
} PngOutput;

static size_t appendPng(void *context, const void *bytes, size_t count) {
    PngOutput *output = context;
    if (output->overflow || count > output->limit - (size_t)CFDataGetLength(output->data)) {
        output->overflow = true;
        return 0;
    }
    CFDataAppendBytes(output->data, bytes, (CFIndex)count);
    return count;
}

static bool boundedDimensions(size_t width, size_t height) {
    const size_t max_axis = 8192;
    const size_t max_pixels = 32 * 1024 * 1024;
    return width > 0 && width <= max_axis && height > 0 && height <= max_axis &&
           width * height <= max_pixels;
}

static CGImageRef decodeTiff(NSData *tiff) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)tiff, NULL);
    if (!source) return NULL;

    CGImageRef image = NULL;
    CFStringRef type = CGImageSourceGetType(source);
    if (type && CFEqual(type, CFSTR("public.tiff")) && CGImageSourceGetCount(source) > 0) {
        NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        size_t width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedLongLongValue];
        size_t height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedLongLongValue];
        if (boundedDimensions(width, height)) {
            image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
            if (image && !boundedDimensions(CGImageGetWidth(image), CGImageGetHeight(image))) {
                CGImageRelease(image);
                image = NULL;
            }
        }
    }
    CFRelease(source);
    return image;
}

static void receiveTiff(NSData *tiff, size_t limit, void *context, ImageReceiver receive) {
    CGImageRef image = decodeTiff(tiff);
    if (!image) return;

    PngOutput output = { .data = CFDataCreateMutable(NULL, 0), .limit = limit };
    if (output.data) {
        const CGDataConsumerCallbacks callbacks = { .putBytes = appendPng };
        CGDataConsumerRef consumer = CGDataConsumerCreate(&output, &callbacks);
        if (consumer) {
            CGImageDestinationRef png = CGImageDestinationCreateWithDataConsumer(consumer, CFSTR("public.png"), 1, NULL);
            if (png) {
                CGImageDestinationAddImage(png, image, NULL);
                if (CGImageDestinationFinalize(png) && !output.overflow) {
                    receive(context, CFDataGetBytePtr(output.data), (size_t)CFDataGetLength(output.data));
                }
                CFRelease(png);
            }
            CGDataConsumerRelease(consumer);
        }
        CFRelease(output.data);
    }
    CGImageRelease(image);
}

static bool receiveFile(NSString *reference, size_t limit, void *context, ImageReceiver receive) {
    NSURL *url = reference ? [NSURL URLWithString:reference] : nil;
    if (!url.isFileURL || (url.host.length && [url.host caseInsensitiveCompare:@"localhost"] != NSOrderedSame) ||
        url.user || url.password || url.port || url.query || url.fragment || ![url.path hasPrefix:@"/"]) return false;

    const char *path = url.fileSystemRepresentation;
    if (!path) return false;
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    struct stat info;
    bool accepted = false;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0 && (uint64_t)info.st_size <= limit) {
        size_t size = (size_t)info.st_size;
        NSMutableData *data = [NSMutableData dataWithLength:size + 1];
        size_t count = 0;
        while (count <= size) {
            ssize_t n = read(fd, (uint8_t *)data.mutableBytes + count, size + 1 - count);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) {
                if (n == 0 && count == size) accepted = receive(context, data.bytes, count);
                break;
            }
            count += (size_t)n;
        }
    }
    close(fd);
    return accepted;
}

static bool readPasteboard(NSPasteboard *clipboard, size_t limit, void *context, ImageReceiver receive) {
    if ([clipboard.types containsObject:NSPasteboardTypeFileURL]) {
        NSArray<NSPasteboardItem *> *items = clipboard.pasteboardItems;
        if (items.count != 1) return false;
        return receiveFile([items.firstObject stringForType:NSPasteboardTypeFileURL], limit, context, receive);
    }

    NSArray<NSPasteboardType> *formats = @[ @"com.compuserve.gif", @"org.webmproject.webp", NSPasteboardTypePNG, @"public.jpeg" ];
    for (NSPasteboardType format in formats) {
        NSData *data = [clipboard dataForType:format];
        if (data.length > 0 && data.length <= limit && receive(context, data.bytes, data.length)) return true;
    }
    NSData *tiff = [clipboard dataForType:NSPasteboardTypeTIFF];
    if (tiff.length > 0 && tiff.length <= limit) receiveTiff(tiff, limit, context, receive);
    return true;
}

bool rui_clipboard_macos_read(size_t limit, void *context, ImageReceiver receive) {
    @autoreleasepool {
        return readPasteboard(NSPasteboard.generalPasteboard, limit, context, receive);
    }
}
