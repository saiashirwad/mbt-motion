// Frame capture for the main-thread stall benchmark (macos/bench).
//
// Everything here runs on its own threads and never calls into MoonBit:
// the MoonBit runtime (and objc2's global lock) stays on the main thread,
// which the benchmark blocks on purpose. MoonBit only calls these functions
// from the main thread before and after the stall.
//
// Two sources of frames:
// - renderer (headless): a CARenderer renders the committed layer tree into
//   a Metal texture at a fixed rate from a background thread, at the
//   current media time. This is Core Animation's own renderer evaluating
//   what the app has committed; nothing is put on screen.
// - screen (visible, opt-in): ScreenCaptureKit streams the on-screen window
//   as the WindowServer composited it; each frame carries the display time.
//   Needs Screen Recording permission.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define THUMB_W 176

typedef struct {
  double t;          // host seconds (CACurrentMediaTime clock)
  uint64_t hash;     // FNV-1a of the full frame
  uint8_t *thumb;    // RGBA thumbnail, THUMB_W wide
  int tw, th;
} Frame;

static Frame *frames = NULL;
static int frame_count = 0, frame_cap = 0;
static NSLock *frames_lock = nil;
static volatile int32_t state = 0;  // 0 starting, 1 running, -1 failed, 2 stopped
static char failure[512] = "";
static volatile int running = 0;

// Renderer source.
static CARenderer *renderer = nil;
static id<MTLDevice> device = nil;
static id<MTLCommandQueue> queue = nil;
static id<MTLTexture> texture = nil;
static CALayer *root = nil;
static double renderer_fps = 60.0;
static dispatch_semaphore_t renderer_done = NULL;

// Screen source.
static SCStream *stream = nil;
static id stream_output = nil;

static double host_seconds(uint64_t mach) {
  static mach_timebase_info_data_t tb;
  if (tb.denom == 0) mach_timebase_info(&tb);
  return (double)mach * tb.numer / tb.denom / 1e9;
}

static uint64_t fnv(const uint8_t *p, size_t w, size_t h, size_t row) {
  uint64_t x = 1469598103934665603ULL;
  for (size_t y = 0; y < h; y++) {
    const uint64_t *q = (const uint64_t *)(p + y * row);
    for (size_t i = 0; i < w * 4 / 8; i++) {
      x = (x ^ q[i]) * 1099511628211ULL;
    }
  }
  return x;
}

// BGRA rows to an RGBA thumbnail.
// CARenderer's texture is bottom-up ("flip"); screen frames are top-down.
static void add_frame(double t, const uint8_t *bgra, int w, int h, size_t row, int flip) {
  uint64_t hash = fnv(bgra, w, h, row);
  int tw = THUMB_W;
  int th = (int)((double)h * tw / w + 0.5);
  if (th < 1) th = 1;
  uint8_t *thumb = malloc((size_t)tw * th * 4);
  for (int y = 0; y < th; y++) {
    int sy = (int)((y + 0.5) * h / th);
    if (flip) sy = h - 1 - sy;
    for (int x = 0; x < tw; x++) {
      int sx = (int)((x + 0.5) * w / tw);
      const uint8_t *s = bgra + sy * row + sx * 4;
      uint8_t *d = thumb + ((size_t)y * tw + x) * 4;
      d[0] = s[2]; d[1] = s[1]; d[2] = s[0]; d[3] = 255;
    }
  }
  [frames_lock lock];
  if (frame_count == frame_cap) {
    frame_cap = frame_cap ? frame_cap * 2 : 512;
    frames = realloc(frames, sizeof(Frame) * frame_cap);
  }
  frames[frame_count++] = (Frame){t, hash, thumb, tw, th};
  [frames_lock unlock];
}

static void fail_with(NSString *why) {
  snprintf(failure, sizeof failure, "%s", why.UTF8String ?: "unknown");
  state = -1;
}

// ---------------------------------------------------------------- renderer

int32_t mbtm_bench_renderer_start(void *layer_raw, int32_t w, int32_t h, double fps) {
  frames_lock = [NSLock new];
  root = (__bridge CALayer *)layer_raw;
  device = MTLCreateSystemDefaultDevice();
  if (!device || !root) { fail_with(@"no Metal device or layer"); return -1; }
  queue = [device newCommandQueue];
  MTLTextureDescriptor *d = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
  d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  d.storageMode = MTLStorageModeShared;
  texture = [device newTextureWithDescriptor:d];
  renderer = [CARenderer rendererWithMTLTexture:texture
                                        options:@{kCARendererMetalCommandQueue : queue}];
  // The renderer must own the layer before the tree is committed.
  renderer.layer = root;
  renderer.bounds = CGRectMake(0, 0, w, h);
  renderer_fps = fps > 0 ? fps : 60.0;
  running = 1;
  state = 1;
  renderer_done = dispatch_semaphore_create(0);
  dispatch_queue_t q = dispatch_queue_create("mbt-motion.bench.renderer",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
  dispatch_async(q, ^{
    size_t row = (size_t)w * 4;
    uint8_t *buf = malloc(row * h);
    double period = 1.0 / renderer_fps;
    double next = CACurrentMediaTime();
    while (running) {
      @autoreleasepool {
        double now = CACurrentMediaTime();
        if (now < next) {
          usleep((useconds_t)((next - now) * 1e6));
          continue;
        }
        next += period;
        if (next < now) next = now + period;
        double at = CACurrentMediaTime();
        [renderer beginFrameAtTime:at timeStamp:NULL];
        [renderer addUpdateRect:renderer.bounds];
        [renderer render];
        [renderer endFrame];
        id<MTLCommandBuffer> fence = [queue commandBuffer];
        [fence commit];
        [fence waitUntilCompleted];
        [texture getBytes:buf bytesPerRow:row fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        add_frame(at, buf, w, h, row, 1);
      }
    }
    free(buf);
    dispatch_semaphore_signal(renderer_done);
  });
  return 0;
}

// ---------------------------------------------------------------- screen

@interface MbtmBenchOutput : NSObject <SCStreamOutput, SCStreamDelegate>
@end

@implementation MbtmBenchOutput
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)buffer ofType:(SCStreamOutputType)type {
  if (type != SCStreamOutputTypeScreen || !running) return;
  CFArrayRef list = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
  if (!list || CFArrayGetCount(list) == 0) return;
  NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
  NSNumber *status = info[SCStreamFrameInfoStatus];
  if (!status || status.integerValue != SCFrameStatusComplete) return;  // idle: nothing new
  NSNumber *display = info[SCStreamFrameInfoDisplayTime];
  double t = display ? host_seconds(display.unsignedLongLongValue)
                     : CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer));
  CVPixelBufferRef px = CMSampleBufferGetImageBuffer(buffer);
  if (!px) return;
  CVPixelBufferLockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
  add_frame(t, CVPixelBufferGetBaseAddress(px), (int)CVPixelBufferGetWidth(px),
            (int)CVPixelBufferGetHeight(px), CVPixelBufferGetBytesPerRow(px), 0);
  CVPixelBufferUnlockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)error {
  if (running) fail_with([NSString stringWithFormat:@"capture stopped: %@", error.localizedDescription]);
}
@end

// The window server lists a newly ordered-front window only after it has
// actually reached the screen, which can take a few run-loop turns. So the
// lookup retries every 100 ms for up to 3 s before giving up.
static void start_window_capture(int64_t window_number, double fps, double scale, int attempt) {
  [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                             onScreenWindowsOnly:YES
                                               completionHandler:^(SCShareableContent *content, NSError *error) {
    if (error || !content) {
      fail_with([NSString stringWithFormat:@"no shareable content (Screen Recording permission?): %@",
                 error.localizedDescription]);
      return;
    }
    SCWindow *found = nil;
    for (SCWindow *w in content.windows) {
      if ((int64_t)w.windowID == window_number) found = w;
    }
    if (!found) {
      if (attempt < 30 && running) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
          start_window_capture(window_number, fps, scale, attempt + 1);
        });
      } else {
        fail_with(@"window not found among on-screen windows after 3 s");
      }
      return;
    }
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:found];
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = (size_t)(found.frame.size.width * scale);
    config.height = (size_t)(found.frame.size.height * scale);
    config.minimumFrameInterval = CMTimeMake(1, (int32_t)(fps > 0 ? fps : 120));
    config.pixelFormat = kCVPixelFormatType_32BGRA;
    config.showsCursor = NO;
    config.queueDepth = 8;
    MbtmBenchOutput *out = [MbtmBenchOutput new];
    stream_output = out;
    stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:out];
    NSError *add = nil;
    dispatch_queue_t q = dispatch_queue_create("mbt-motion.bench.screen",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    if (![stream addStreamOutput:out type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&add]) {
      fail_with([NSString stringWithFormat:@"addStreamOutput: %@", add.localizedDescription]);
      return;
    }
    [stream startCaptureWithCompletionHandler:^(NSError *e) {
      if (e) fail_with([NSString stringWithFormat:@"startCapture: %@", e.localizedDescription]);
      else state = 1;
    }];
  }];
}

int32_t mbtm_bench_window_start(int64_t window_number, double fps, double scale) {
  frames_lock = [NSLock new];
  running = 1;
  start_window_capture(window_number, fps, scale, 0);
  return 0;
}

int32_t mbtm_bench_state(void) { return state; }

void mbtm_bench_failure(uint8_t *out, int32_t len) {
  snprintf((char *)out, (size_t)len, "%s", failure);
}

void mbtm_bench_stop(void) {
  running = 0;
  if (renderer_done) {
    dispatch_semaphore_wait(renderer_done, DISPATCH_TIME_FOREVER);
    renderer_done = NULL;
  }
  if (stream) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    stream = nil;
  }
  state = 2;
}

// ---------------------------------------------------------------- report

static int by_time(const void *a, const void *b) {
  double x = ((const Frame *)a)->t, y = ((const Frame *)b)->t;
  return x < y ? -1 : x > y;
}

// Distinct frames (content changes) in [a, b] and the longest stretch of
// [a, b] with no change.
static void window_stats(double a, double b, int *distinct, double *frozen, int *captured) {
  int n = 0, c = 0;
  double last = a, worst = 0;
  for (int i = 0; i < frame_count; i++) {
    double t = frames[i].t;
    if (t < a || t > b) continue;
    c++;
    if (i > 0 && frames[i].hash != frames[i - 1].hash) {
      n++;
      if (t - last > worst) worst = t - last;
      last = t;
    }
  }
  if (b - last > worst) worst = b - last;
  *distinct = n;
  *frozen = worst;
  *captured = c;
}

static int write_strip(const char *path, double a, double b, int count) {
  if (frame_count == 0) return -1;
  int tw = frames[0].tw, th = frames[0].th, gap = 4;
  int W = count * tw + (count - 1) * gap, H = th;
  uint8_t *pix = calloc((size_t)W * H, 4);
  for (int k = 0; k < count; k++) {
    double at = a + (b - a) * k / (count - 1);
    int pick = 0;  // what was showing at "at": the last frame at or before it
    for (int i = 0; i < frame_count; i++) if (frames[i].t <= at) pick = i;
    Frame *f = &frames[pick];
    for (int y = 0; y < th && y < f->th; y++) {
      memcpy(pix + ((size_t)y * W + k * (tw + gap)) * 4, f->thumb + (size_t)y * f->tw * 4,
             (size_t)tw * 4);
    }
  }
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(pix, W, H, 8, (size_t)W * 4, cs,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGImageRef image = CGBitmapContextCreateImage(ctx);
  NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
  CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                                               CFSTR("public.png"), 1, NULL);
  int ok = -1;
  if (dest) {
    CGImageDestinationAddImage(dest, image, NULL);
    ok = CGImageDestinationFinalize(dest) ? 0 : -1;
    CFRelease(dest);
  }
  CGImageRelease(image);
  CGContextRelease(ctx);
  CGColorSpaceRelease(cs);
  free(pix);
  return ok;
}

// Prints one result line (key=value pairs) for the window [s0, s1] and
// writes the strip:
// "strip" frames evenly spaced over [s0 - 0.1, s1 + 0.1].
int32_t mbtm_bench_report(double s0, double s1, uint8_t *strip_path, int32_t strip) {
  [frames_lock lock];
  qsort(frames, frame_count, sizeof(Frame), by_time);
  int d, c;
  double fz;
  window_stats(s0, s1, &d, &fz, &c);
  double len = s1 - s0;
  int ok = write_strip((const char *)strip_path, s0 - 0.1, s1 + 0.1, strip > 1 ? strip : 2);
  printf("frames=%d window_ms=%.1f captured=%d distinct=%d frozen_ms=%.1f strip=%s\n",
         frame_count, len * 1000, c, d, fz * 1000, ok == 0 ? (const char *)strip_path : "-");
  fflush(stdout);
  [frames_lock unlock];
  return ok;
}
