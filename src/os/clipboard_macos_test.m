#import "clipboard_macos.m"

static bool collect(void *context, const uint8_t *bytes, size_t count) {
    NSMutableData *result = (__bridge NSMutableData *)context;
    [result appendBytes:bytes length:count];
    return true;
}

static NSPasteboardItem *item(NSString *url, NSData *icon) {
    NSPasteboardItem *entry = [NSPasteboardItem new];
    if (url) assert([entry setString:url forType:NSPasteboardTypeFileURL]);
    if (icon) assert([entry setData:icon forType:NSPasteboardTypePNG]);
    return entry;
}

static bool reject(void *context, const uint8_t *bytes, size_t count) {
    collect(context, bytes, count);
    return false;
}

static NSData *paste(NSArray *items, size_t limit) {
    NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
    assert([board writeObjects:items]);
    NSMutableData *result = [NSMutableData data];
    if (!readPasteboard(board, limit, (__bridge void *)result, collect)) assert(!result.length);
    [board releaseGlobally];
    return result;
}

int main(void) {
    @autoreleasepool {
        NSURL *file = [NSURL fileURLWithPath:@"src/codecs/fixtures/image-input/pixel.png"];
        NSData *image = [NSData dataWithContentsOfURL:file];
        NSData *icon = [NSData dataWithContentsOfFile:@"src/codecs/fixtures/image-input/pixel-multi-window.png"];
        assert(image.length && icon.length && ![image isEqual:icon]);
        NSData *result = paste(@[item(file.absoluteString, icon)], icon.length);
        fprintf(stderr, "file=%lu icon=%lu received=%lu matches icon=%d\n", image.length, icon.length, result.length, [result isEqual:icon]);
        assert([result isEqual:image]);
        assert([paste(@[item(file.absoluteString, icon)], image.length) isEqual:image]);
        assert(!paste(@[item(file.absoluteString, icon)], image.length - 1).length);
        assert(!paste(@[item(file.absoluteString, icon), item(file.absoluteString, nil)], icon.length).length);
        assert(!paste(@[item(nil, icon), item(file.absoluteString, nil)], icon.length).length);
        for (NSString *bad in @[@"https://example.invalid/file.png", @"file://example.invalid/file.png",
                               @"file:relative.png", file.path, file.URLByDeletingLastPathComponent.absoluteString,
                               [file URLByAppendingPathExtension:@"missing"].absoluteString]) {
            assert(!paste(@[item(bad, icon)], icon.length).length);
        }
        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        assert([board writeObjects:@[item(file.absoluteString, icon)]]);
        NSMutableData *rejected = [NSMutableData data];
        assert(!readPasteboard(board, icon.length, (__bridge void *)rejected, reject));
        [board releaseGlobally];
        assert([rejected isEqual:image]);
        NSPasteboardItem *text = item(nil, nil);
        assert([text setString:file.path forType:NSPasteboardTypeString]);
        assert(!paste(@[text], icon.length).length);
        assert([paste(@[item(nil, icon)], icon.length) isEqual:icon]);
        NSData *jpeg = [NSData dataWithContentsOfFile:@"src/testing/fixtures/input-baseline.jpg"];
        NSPasteboardItem *pixels = item(nil, nil);
        assert(jpeg.length && [pixels setData:jpeg forType:@"public.jpeg"]);
        assert([paste(@[pixels], icon.length) isEqual:jpeg]);
    }
}
