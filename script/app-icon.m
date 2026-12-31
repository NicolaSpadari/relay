/* The icon of the app: the mark of Teenyicons, light gray on the dark tile of Bolt and Terminal. Makes the pictures
 * `iconutil` wants. Usage: app-icon OUT.iconset */
#import <AppKit/AppKit.h>

static NSColor *color(int rgb) { return [NSColor colorWithSRGBRed:(rgb >> 16) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1]; }

static NSString *const MARK =
  @"<svg xmlns='http://www.w3.org/2000/svg' width='460' height='460' viewBox='0 0 15 15'><path fill='#acb2be' d='"
  @"M10.385 6.923H8.077v-5.77a1.154 1.154 0 0 1 2.308 0zm2.307 0H11.54V5.77a1.154 1.154 0 1 1 1.153 1.154m1.153 1.153h-5.77"
  @"v2.308h5.77a1.154 1.154 0 0 0 0-2.308m-5.769 4.615V11.54H9.23a1.154 1.154 0 1 1-1.154 1.153M1.154 4.615h5.77v2.308h-5.77"
  @"a1.154 1.154 0 0 1 0-2.308m5.769-2.307v1.154H5.77a1.154 1.154 0 1 1 1.154-1.154M1.154 9.23c0-.636.516-1.153 1.154-1.153"
  @"h1.154V9.23a1.154 1.154 0 0 1-2.308 0m3.461 4.616v-5.77h2.308v5.77a1.154 1.154 0 0 1-2.308 0'/></svg>";

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 2) return 1;
    NSString *out = @(argv[1]);
    [NSFileManager.defaultManager createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
    NSImage *mark = [[NSImage alloc] initWithData:[MARK dataUsingEncoding:NSUTF8StringEncoding]];
    if (!mark) return 1;
    for (int size = 16; size <= 512; size *= 2) for (int scale = 1; scale <= 2; scale++) {
      int px = size * scale;
      NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
      rep = [rep bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
      NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
      CGContextRef c = NSGraphicsContext.currentContext.CGContext;
      /* Apple's grid: a tile of 824 in the middle of 1024. */
      CGContextScaleCTM(c, px / 1024.0, px / 1024.0);
      NSBezierPath *tile = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824) xRadius:185 yRadius:185];
      [[[NSGradient alloc] initWithStartingColor:color(0x353b45) endingColor:color(0x0f1115)] drawInBezierPath:tile angle:-90];
      CGContextSaveGState(c);
      [tile addClip];
      [[[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:1 alpha:0.1] endingColor:[NSColor colorWithWhite:1 alpha:0]] drawInRect:NSMakeRect(100, 512, 824, 412) angle:-90];
      CGContextRestoreGState(c);
      [mark drawInRect:NSMakeRect(282, 282, 460, 460)];
      NSString *name = [NSString stringWithFormat:@"icon_%dx%d%@.png", size, size, scale == 2 ? @"@2x" : @""];
      [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[out stringByAppendingPathComponent:name] atomically:YES];
    }
  }
  return 0;
}
