#import <AppKit/AppKit.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) {
            fprintf(stderr, "usage: render-icon <output.png>\n");
            return 2;
        }

        const CGFloat size = 1024.0;
        NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
        [image lockFocus];
        [[NSColor clearColor] setFill];
        NSRectFill(NSMakeRect(0, 0, size, size));

        NSRect tileRect = NSMakeRect(72, 72, 880, 880);
        NSBezierPath *tile = [NSBezierPath bezierPathWithRoundedRect:tileRect xRadius:214 yRadius:214];
        NSGradient *gradient = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.078 green:0.431 blue:0.961 alpha:1]
            endingColor:[NSColor colorWithCalibratedRed:0.478 green:0.302 blue:1 alpha:1]];
        [gradient drawInBezierPath:tile angle:-45];

        [[NSColor whiteColor] setStroke];
        NSBezierPath *tray = [NSBezierPath bezierPath];
        tray.lineWidth = 70;
        tray.lineCapStyle = NSLineCapStyleRound;
        [tray moveToPoint:NSMakePoint(300, 414)];
        [tray lineToPoint:NSMakePoint(300, 318)];
        [tray curveToPoint:NSMakePoint(380, 238) controlPoint1:NSMakePoint(300, 274) controlPoint2:NSMakePoint(336, 238)];
        [tray lineToPoint:NSMakePoint(644, 238)];
        [tray curveToPoint:NSMakePoint(724, 318) controlPoint1:NSMakePoint(688, 238) controlPoint2:NSMakePoint(724, 274)];
        [tray lineToPoint:NSMakePoint(724, 414)];
        [tray stroke];

        NSBezierPath *arrow = [NSBezierPath bezierPath];
        arrow.lineWidth = 70;
        arrow.lineCapStyle = NSLineCapStyleRound;
        arrow.lineJoinStyle = NSLineJoinStyleRound;
        [arrow moveToPoint:NSMakePoint(512, 348)];
        [arrow lineToPoint:NSMakePoint(512, 774)];
        [arrow moveToPoint:NSMakePoint(362, 624)];
        [arrow lineToPoint:NSMakePoint(512, 774)];
        [arrow lineToPoint:NSMakePoint(662, 624)];
        [arrow stroke];

        [image unlockFocus];
        CGImageRef cgImage = [image CGImageForProposedRect:NULL context:nil hints:nil];
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cgImage];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        NSString *path = [NSString stringWithUTF8String:argv[1]];
        if (![png writeToFile:path atomically:YES]) {
            fprintf(stderr, "failed to write icon\n");
            return 1;
        }
    }
    return 0;
}
