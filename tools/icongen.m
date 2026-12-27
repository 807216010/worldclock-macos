// icongen.m — vector-only WorldClock app icon renderer (CoreGraphics).
//
// Draws the icon purely from code (no bitmap assets): a macOS-style squircle
// plate in deep midnight indigo, muted antique-gold globe/meridian arcs and
// dial ticks, silver-white hour/minute hands at 10:10, and an amber second
// hand.  Renders RGBA PNGs at the requested pixel sizes (one vector render
// per size so small sizes stay crisp and get simplified details).
//
// Usage: icongen <outdir> [size ...]      (default sizes: 16 32 64 128 256 512)

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <CoreServices/CoreServices.h>
#import <math.h>

static const CGFloat kCanvas = 1024.0;

static CGColorSpaceRef SRGBSpace(void) {
    static CGColorSpaceRef cs = NULL;
    if (!cs) cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return cs;
}

static void FillLinear(CGContextRef ctx, CGPoint p0, CGPoint p1,
                       const CGFloat *comps, const CGFloat *locs, size_t count) {
    CGGradientRef g = CGGradientCreateWithColorComponents(SRGBSpace(), comps, locs, count);
    CGContextDrawLinearGradient(ctx, g, p0, p1,
        kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

static void FillRadial(CGContextRef ctx, CGPoint c, CGFloat r0, CGFloat r1,
                       const CGFloat *comps, const CGFloat *locs, size_t count) {
    CGGradientRef g = CGGradientCreateWithColorComponents(SRGBSpace(), comps, locs, count);
    CGContextDrawRadialGradient(ctx, g, c, r0, c, r1, 0);
    CGGradientRelease(g);
}

// Superellipse ("squircle") path, n≈5 approximates the macOS continuous
// rounded-rectangle icon silhouette.  Dense polyline => smooth at all sizes.
static CGPathRef CreateSquircle(CGFloat cx, CGFloat cy, CGFloat a, CGFloat b, CGFloat n) {
    const int segs = 1440;
    CGMutablePathRef p = CGPathCreateMutable();
    for (int i = 0; i <= segs; i++) {
        CGFloat t = 2.0 * M_PI * (CGFloat)i / (CGFloat)segs;
        CGFloat c = cos(t), s = sin(t);
        CGFloat x = cx + a * copysign(pow(fabs(c), 2.0 / n), c);
        CGFloat y = cy + b * copysign(pow(fabs(s), 2.0 / n), s);
        if (i == 0) CGPathMoveToPoint(p, NULL, x, y);
        else CGPathAddLineToPoint(p, NULL, x, y);
    }
    CGPathCloseSubpath(p);
    return p;
}

static void StrokeGradient(CGContextRef ctx, CGPathRef path, CGFloat width,
                           CGLineCap cap, CGPoint g0, CGPoint g1,
                           const CGFloat *comps, const CGFloat *locs, size_t count) {
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextSetLineWidth(ctx, width);
    CGContextSetLineCap(ctx, cap);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);
    FillLinear(ctx, g0, g1, comps, locs, count);
    CGContextRestoreGState(ctx);
}

static void FillCircleSolid(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r,
                            CGFloat rr, CGFloat gg, CGFloat bb, CGFloat aa) {
    CGContextSetRGBFillColor(ctx, rr, gg, bb, aa);
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, 2 * r, 2 * r));
}

static CGPoint DirForClockAngle(CGFloat degrees) {
    // y axis points down; 0° is 12 o'clock, clockwise positive.
    CGFloat rad = degrees * M_PI / 180.0;
    return (CGPoint){ sin(rad), -cos(rad) };
}

static void DrawHandWithShadow(CGContextRef ctx, CGFloat angleDeg, CGFloat length, CGFloat tail,
                               CGFloat width, BOOL shadow,
                               const CGFloat *acrossComps, const CGFloat *acrossLocs, size_t acrossCount) {
    CGPoint d = DirForClockAngle(angleDeg);
    CGPoint p = CGPointMake(-d.y, d.x);
    CGPoint c = CGPointMake(512.0, 512.0);
    CGPoint a = CGPointMake(c.x - d.x * tail, c.y - d.y * tail);
    CGPoint b = CGPointMake(c.x + d.x * length, c.y + d.y * length);

    if (shadow) {
        CGContextSaveGState(ctx);
        CGFloat sc[4] = { 0.0, 0.01, 0.05, 0.42 };
        CGColorRef col = CGColorCreate(SRGBSpace(), sc);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 9), 16, col);
        CGContextSetRGBStrokeColor(ctx, 0.03, 0.05, 0.12, 1.0);
        CGContextSetLineWidth(ctx, width);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextMoveToPoint(ctx, a.x, a.y);
        CGContextAddLineToPoint(ctx, b.x, b.y);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    }

    CGFloat hw = width * 0.5;
    CGPoint gp0 = CGPointMake(c.x + p.x * hw, c.y + p.y * hw);
    CGPoint gp1 = CGPointMake(c.x - p.x * hw, c.y - p.y * hw);

    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, a.x, a.y);
    CGPathAddLineToPoint(path, NULL, b.x, b.y);
    StrokeGradient(ctx, path, width, kCGLineCapRound, gp0, gp1, acrossComps, acrossLocs, acrossCount);
    CFRelease(path);
}

static void DrawIcon(CGContextRef ctx, CGFloat px) {
    // Map 1024x1024 design space to the target pixel size, y-down.
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, px);
    CGContextScaleCTM(ctx, px / kCanvas, -px / kCanvas);

    const CGFloat cx = 512.0, cy = 512.0;
    const BOOL tiny   = (px <= 20);   // 16
    const BOOL small  = (px <= 40);   // 32
    const BOOL medium = (px <= 80);   // 64
    const BOOL large  = (px >= 128);

    // Minimum visual stroke width helper (design units for a given pixel floor).
    #define W(design, minPx) fmax((design), (minPx) * kCanvas / (px))

    // --- 1. Squircle silhouette ---
    CGPathRef squircle = CreateSquircle(cx, cy, 412.0, 412.0, 5.0);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, squircle);
    CGContextClip(ctx);

    // Deep midnight blue / indigo base gradient.
    {
        const CGFloat locs[3] = { 0.0, 0.52, 1.0 };
        const CGFloat comps[12] = {
            0.108, 0.175, 0.390, 1.0,   // top-left deep indigo
            0.052, 0.096, 0.260, 1.0,   // middle
            0.021, 0.038, 0.115, 1.0    // bottom-right midnight navy
        };
        FillLinear(ctx, CGPointMake(250, 120), CGPointMake(790, 930), comps, locs, 3);
    }
    // Soft upper-left cool glow for depth.
    {
        const CGFloat locs[3] = { 0.0, 0.55, 1.0 };
        const CGFloat comps[12] = {
            0.36, 0.50, 0.92, 0.22,
            0.28, 0.40, 0.80, 0.06,
            0.20, 0.30, 0.70, 0.0
        };
        FillRadial(ctx, CGPointMake(360, 280), 20, 560, comps, locs, 3);
    }
    // Subtle bottom shading for a rounded feel.
    {
        const CGFloat locs[2] = { 0.0, 1.0 };
        const CGFloat comps[8] = {
            0.0, 0.0, 0.02, 0.0,
            0.0, 0.0, 0.02, 0.34
        };
        FillLinear(ctx, CGPointMake(512, 600), CGPointMake(512, 940), comps, locs, 2);
    }
    // Inner rim highlight (top bright, fading to bottom).
    {
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, squircle);
        CGContextClip(ctx);
        CGContextAddPath(ctx, squircle);
        CGContextSetLineWidth(ctx, 12.0);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextReplacePathWithStrokedPath(ctx);
        CGContextClip(ctx);
        const CGFloat locs[3] = { 0.0, 0.45, 1.0 };
        const CGFloat comps[12] = {
            1.0, 1.0, 1.0, 0.30,
            0.75, 0.85, 1.0, 0.06,
            1.0, 1.0, 1.0, 0.0
        };
        FillLinear(ctx, CGPointMake(512, 100), CGPointMake(512, 924), comps, locs, 3);
        CGContextRestoreGState(ctx);
    }
    // Hairline gold-ish inner border for a refined edge.
    {
        CGPathRef ringPath = CreateSquircle(cx, cy, 396.0, 396.0, 5.0);
        const CGFloat locs[3] = { 0.0, 0.5, 1.0 };
        const CGFloat comps[12] = {
            0.95, 0.86, 0.66, 0.26,
            0.80, 0.76, 0.66, 0.07,
            0.70, 0.72, 0.80, 0.10
        };
        StrokeGradient(ctx, ringPath, fmax(2.0, W(2.0, 0.25)), kCGLineCapRound,
                       CGPointMake(512, 110), CGPointMake(512, 914), comps, locs, 3);
        CFRelease(ringPath);
    }

    // --- 2. Globe grid (muted antique gold) ---
    const CGFloat R = 288.0;       // outer dial ring radius
    const CGFloat G = 232.0;       // globe grid radius
    if (!tiny) {
        CGContextSaveGState(ctx);
        CGContextAddEllipseInRect(ctx, CGRectMake(cx - G, cy - G, 2 * G, 2 * G));
        CGContextClip(ctx);

        CGFloat gridW = W(3.2, small ? 0.55 : (medium ? 0.6 : 0.75));
        CGFloat gridA = small ? 0.30 : 0.30;
        CGContextSetRGBStrokeColor(ctx, 0.86, 0.72, 0.45, gridA);
        CGContextSetLineWidth(ctx, gridW);
        CGContextSetLineCap(ctx, kCGLineCapRound);

        // Parallels (latitudes) — straight chords in orthographic view.
        if (small) {
            // simplified: equator only
            CGContextMoveToPoint(ctx, cx - G, cy);
            CGContextAddLineToPoint(ctx, cx + G, cy);
        } else {
            CGContextMoveToPoint(ctx, cx - G, cy);
            CGContextAddLineToPoint(ctx, cx + G, cy);
            const CGFloat lat30 = G * 0.5;
            const CGFloat latHalf = G * 0.8660254;
            CGContextMoveToPoint(ctx, cx - latHalf, cy - lat30);
            CGContextAddLineToPoint(ctx, cx + latHalf, cy - lat30);
            CGContextMoveToPoint(ctx, cx - latHalf, cy + lat30);
            CGContextAddLineToPoint(ctx, cx + latHalf, cy + lat30);
            if (large) {
                const CGFloat lat60 = G * 0.8660254;
                const CGFloat lat60Half = G * 0.5;
                CGContextMoveToPoint(ctx, cx - lat60Half, cy - lat60);
                CGContextAddLineToPoint(ctx, cx + lat60Half, cy - lat60);
                CGContextMoveToPoint(ctx, cx - lat60Half, cy + lat60);
                CGContextAddLineToPoint(ctx, cx + lat60Half, cy + lat60);
            }
        }
        CGContextStrokePath(ctx);

        // Meridians (longitudes) — ellipses in orthographic view.
        CGFloat merRx[2] = { G * 0.5, G * 0.8660254 };
        int merCount = large ? 2 : 1;
        if (small) merCount = 1;
        for (int i = 0; i < merCount; i++) {
            CGFloat rx = small ? G * 0.5 : merRx[i];
            CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - rx, cy - G, 2 * rx, 2 * G));
        }
        // Central meridian + subtle outer globe circle.
        if (!small) {
            CGContextMoveToPoint(ctx, cx, cy - G);
            CGContextAddLineToPoint(ctx, cx, cy + G);
            CGContextStrokePath(ctx);
        }
        CGContextRestoreGState(ctx);
    }

    // --- 3. Dial ring + ticks ---
    {
        CGMutablePathRef ring = CGPathCreateMutable();
        CGPathAddEllipseInRect(ring, NULL, CGRectMake(cx - R, cy - R, 2 * R, 2 * R));
        CGFloat rw = W(8.0, tiny ? 0.95 : (small ? 1.0 : 1.3));
        const CGFloat locs[3] = { 0.0, 0.45, 1.0 };
        const CGFloat comps[12] = {
            0.96, 0.86, 0.64, 1.0,   // light champagne gold (top)
            0.82, 0.67, 0.39, 1.0,   // antique gold
            0.58, 0.44, 0.22, 1.0    // dark bronze (bottom)
        };
        StrokeGradient(ctx, ring, rw, kCGLineCapRound,
                       CGPointMake(cx, cy - R), CGPointMake(cx, cy + R), comps, locs, 3);
        CFRelease(ring);
    }
    if (!tiny) {
        // 12 major hour ticks.
        for (int i = 0; i < 12; i++) {
            CGFloat ang = i * 30.0;
            CGPoint d = DirForClockAngle(ang);
            BOOL cardinal = (i % 3 == 0);
            CGFloat rOuter = 271.0;
            CGFloat rInner = cardinal ? 240.0 : 248.0;
            CGPoint a = CGPointMake(cx + d.x * rInner, cy + d.y * rInner);
            CGPoint b = CGPointMake(cx + d.x * rOuter, cy + d.y * rOuter);
            CGFloat tw = W(cardinal ? 10.0 : 7.5, small ? 0.7 : 0.85);
            CGContextSetRGBStrokeColor(ctx, 0.93, 0.82, 0.62, cardinal ? 0.92 : 0.78);
            CGContextSetLineWidth(ctx, tw);
            CGContextSetLineCap(ctx, kCGLineCapRound);
            CGContextMoveToPoint(ctx, a.x, a.y);
            CGContextAddLineToPoint(ctx, b.x, b.y);
            CGContextStrokePath(ctx);
        }
    }
    if (large) {
        // 60 minute ticks (subtle) for larger renders.
        for (int i = 0; i < 60; i++) {
            if (i % 5 == 0) continue;
            CGFloat ang = i * 6.0;
            CGPoint d = DirForClockAngle(ang);
            CGPoint a = CGPointMake(cx + d.x * 259.0, cy + d.y * 259.0);
            CGPoint b = CGPointMake(cx + d.x * 270.0, cy + d.y * 270.0);
            CGContextSetRGBStrokeColor(ctx, 0.90, 0.79, 0.58, 0.38);
            CGContextSetLineWidth(ctx, W(2.8, 0.6));
            CGContextSetLineCap(ctx, kCGLineCapRound);
            CGContextMoveToPoint(ctx, a.x, a.y);
            CGContextAddLineToPoint(ctx, b.x, b.y);
            CGContextStrokePath(ctx);
        }
    }

    // --- 4. Hands at 10:10 (silver-white) + amber second hand ---
    // 10:10:38 -> hour 305°, minute 60°, second 228°
    const CGFloat hourAngle = 305.0;
    const CGFloat minuteAngle = 60.0;
    const CGFloat secondAngle = 228.0;

    // Hand lengths/widths (with small-size bolding so 16/32px stay legible).
    CGFloat hourLen   = tiny ? 156.0 : 148.0;
    CGFloat hourTail  = tiny ? 18.0 : 24.0;
    CGFloat hourW     = W(tiny ? 30.0 : (small ? 27.0 : 20.0), tiny ? 1.95 : (small ? 1.9 : 1.25));

    CGFloat minLen    = tiny ? 214.0 : 206.0;
    CGFloat minTail   = tiny ? 12.0 : 28.0;
    CGFloat minW      = W(tiny ? 23.0 : (small ? 20.0 : 14.0), tiny ? 1.55 : (small ? 1.5 : 1.0));

    CGFloat secLen    = 226.0;
    CGFloat secTail   = 56.0;
    CGFloat secW      = W(tiny ? 14.0 : (small ? 9.0 : 5.5), tiny ? 1.05 : (small ? 0.85 : 0.55));

    const CGFloat silverLocs[4] = { 0.0, 0.42, 0.62, 1.0 };
    const CGFloat silverComps[16] = {
        0.72, 0.78, 0.89, 1.0,   // edge
        0.98, 0.99, 1.00, 1.0,   // highlight
        1.00, 1.00, 1.00, 1.0,   // bright core
        0.66, 0.72, 0.84, 1.0    // opposite edge
    };
    const CGFloat amberLocs[3] = { 0.0, 0.45, 1.0 };
    const CGFloat amberComps[12] = {
        0.86, 0.36, 0.16, 1.0,
        0.99, 0.66, 0.30, 1.0,
        0.78, 0.30, 0.13, 1.0
    };

    BOOL shadows = !tiny;
    DrawHandWithShadow(ctx, hourAngle, hourLen, hourTail, hourW, shadows,
                       silverComps, silverLocs, 4);
    DrawHandWithShadow(ctx, minuteAngle, minLen, minTail, minW, shadows,
                       silverComps, silverLocs, 4);
    // Second hand (amber/vermilion) with counterweight.
    DrawHandWithShadow(ctx, secondAngle, secLen, secTail, secW, shadows,
                       amberComps, amberLocs, 3);
    {
        CGPoint d = DirForClockAngle(secondAngle);
        CGFloat tailR = tiny ? 24.0 : (small ? 20.0 : 12.0);
        CGFloat tx = cx - d.x * secTail, ty = cy - d.y * secTail;
        FillCircleSolid(ctx, tx, ty, tailR, 0.94, 0.56, 0.24, 1.0);
    }

    // --- 5. Center hub ---
    {
        CGFloat hubR = tiny ? 55.0 : (small ? 42.0 : 24.0);
        // silver outer hub
        CGMutablePathRef hub = CGPathCreateMutable();
        CGPathAddEllipseInRect(hub, NULL, CGRectMake(cx - hubR, cy - hubR, 2 * hubR, 2 * hubR));
        const CGFloat hlocs[3] = { 0.0, 0.5, 1.0 };
        const CGFloat hcomps[12] = {
            1.0, 1.0, 1.0, 1.0,
            0.82, 0.87, 0.94, 1.0,
            0.55, 0.63, 0.77, 1.0
        };
        // fill circle with gradient
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, hub);
        CGContextClip(ctx);
        FillLinear(ctx, CGPointMake(cx - hubR, cy - hubR), CGPointMake(cx + hubR, cy + hubR),
                   hcomps, hlocs, 3);
        CGContextRestoreGState(ctx);
        CFRelease(hub);
        // amber center pin
        CGFloat pinR = tiny ? 34.0 : (small ? 26.0 : 10.5);
        CGMutablePathRef pin = CGPathCreateMutable();
        CGPathAddEllipseInRect(pin, NULL, CGRectMake(cx - pinR, cy - pinR, 2 * pinR, 2 * pinR));
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, pin);
        CGContextClip(ctx);
        FillLinear(ctx, CGPointMake(cx - pinR, cy - pinR), CGPointMake(cx + pinR, cy + pinR),
                   amberComps, amberLocs, 3);
        CGContextRestoreGState(ctx);
        CFRelease(pin);
    }

    #undef W

    CGContextRestoreGState(ctx); // clip to squircle
    CGContextRestoreGState(ctx); // transform
    CFRelease(squircle);
}

static BOOL RenderToPNG(NSString *path, int px) {
    size_t w = (size_t)px, h = (size_t)px;
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, SRGBSpace(),
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!ctx) return NO;
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
    DrawIcon(ctx, (CGFloat)px);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!img) return NO;

    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:path];
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    if (!dest) { CGImageRelease(img); return NO; }
    CGImageDestinationAddImage(dest, img, NULL);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(img);
    return ok;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: %s <outdir> [sizes...]\n", argv[0]);
            return 2;
        }
        NSString *outdir = [NSString stringWithUTF8String:argv[1]];
        [[NSFileManager defaultManager] createDirectoryAtPath:outdir withIntermediateDirectories:YES attributes:nil error:NULL];
        NSArray<NSNumber *> *sizes;
        if (argc > 2) {
            NSMutableArray *m = [NSMutableArray array];
            for (int i = 2; i < argc; i++) [m addObject:@(atoi(argv[i]))];
            sizes = m;
        } else {
            sizes = @[ @16, @32, @64, @128, @256, @512 ];
        }
        for (NSNumber *n in sizes) {
            int px = n.intValue;
            if (px < 8 || px > 2048) continue;
            NSString *p = [outdir stringByAppendingPathComponent:[NSString stringWithFormat:@"render_%d.png", px]];
            if (!RenderToPNG(p, px)) {
                fprintf(stderr, "failed to render %d px\n", px);
                return 1;
            }
        }
        return 0;
    }
}
