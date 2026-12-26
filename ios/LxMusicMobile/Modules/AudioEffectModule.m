#import "AudioEffectModule.h"
@import AVFoundation;
@import MediaToolbox;
#import <objc/runtime.h>
#import <stdatomic.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

typedef NS_ENUM(int, LxEffectMode) {
  LxEffectOff = 0,
  LxEffectStereo = 1,
  LxEffect8D = 2,
  LxEffect3D = 3,
  LxEffectBass = 4,
  LxEffectVocal = 5,
  LxEffectLive = 6,
};

static atomic_int g_effectMode = LxEffectOff;
static atomic_int g_tapAttachedCount = 0;
static atomic_int g_tapPreparedCount = 0;
static atomic_long g_tapProcessCount = 0;
static atomic_int g_lastSampleRate = 0;
static atomic_int g_lastTapStatus = 0;
static const void *kLxTapAttachedKey = &kLxTapAttachedKey;

#define HAAS_BUF_SIZE 256
#define REVERB_BUF_SIZE 4096

typedef struct {
  float b0, b1, b2, a1, a2;
  float x1L, x2L, y1L, y2L;
  float x1R, x2R, y1R, y2R;
} BiquadFilter;

typedef struct {
  double sampleRate;
  UInt32 channels;
  float haasBuf[HAAS_BUF_SIZE];
  int haasIdx;
  float revL[REVERB_BUF_SIZE];
  float revR[REVERB_BUF_SIZE];
  int revIdx;
  double lfoPhase;
  BiquadFilter bassShelf;
  BiquadFilter vocalPeak;
  BiquadFilter highPass;
} LxDspContext;

static inline float softClip(float x) {
  if (x > 1.5f) return 0.99f;
  if (x < -1.5f) return -0.99f;
  return tanhf(x);
}

static void initLowShelf(BiquadFilter *f, double fs, double freq, double gainDb) {
  double A = pow(10.0, gainDb / 40.0);
  double w0 = 2.0 * M_PI * freq / fs;
  double cosw = cos(w0);
  double sinw = sin(w0);
  double alpha = sinw / 2.0 * sqrt(2.0);
  double sqA = 2.0 * sqrt(A) * alpha;
  double a0 = (A + 1.0) + (A - 1.0) * cosw + sqA;
  f->b0 = (float)((A * ((A + 1.0) - (A - 1.0) * cosw + sqA)) / a0);
  f->b1 = (float)((2.0 * A * ((A - 1.0) - (A + 1.0) * cosw)) / a0);
  f->b2 = (float)((A * ((A + 1.0) - (A - 1.0) * cosw - sqA)) / a0);
  f->a1 = (float)((-2.0 * ((A - 1.0) + (A + 1.0) * cosw)) / a0);
  f->a2 = (float)(((A + 1.0) + (A - 1.0) * cosw - sqA) / a0);
}

static void initPeaking(BiquadFilter *f, double fs, double freq, double q, double gainDb) {
  double A = pow(10.0, gainDb / 40.0);
  double w0 = 2.0 * M_PI * freq / fs;
  double cosw = cos(w0);
  double sinw = sin(w0);
  double alpha = sinw / (2.0 * q);
  double a0 = 1.0 + alpha / A;
  f->b0 = (float)((1.0 + alpha * A) / a0);
  f->b1 = (float)((-2.0 * cosw) / a0);
  f->b2 = (float)((1.0 - alpha * A) / a0);
  f->a1 = (float)((-2.0 * cosw) / a0);
  f->a2 = (float)((1.0 - alpha / A) / a0);
}

static void initHighPass(BiquadFilter *f, double fs, double freq, double q) {
  double w0 = 2.0 * M_PI * freq / fs;
  double cosw = cos(w0);
  double alpha = sin(w0) / (2.0 * q);
  double a0 = 1.0 + alpha;
  f->b0 = (float)(((1.0 + cosw) / 2.0) / a0);
  f->b1 = (float)((-(1.0 + cosw)) / a0);
  f->b2 = (float)(((1.0 + cosw) / 2.0) / a0);
  f->a1 = (float)((-2.0 * cosw) / a0);
  f->a2 = (float)((1.0 - alpha) / a0);
}

static inline void applyBiquad(BiquadFilter *f, float *L, float *R) {
  float xL = *L;
  float yL = f->b0 * xL + f->b1 * f->x1L + f->b2 * f->x2L - f->a1 * f->y1L - f->a2 * f->y2L;
  f->x2L = f->x1L; f->x1L = xL; f->y2L = f->y1L; f->y1L = yL;
  *L = yL;

  float xR = *R;
  float yR = f->b0 * xR + f->b1 * f->x1R + f->b2 * f->x2R - f->a1 * f->y1R - f->a2 * f->y2R;
  f->x2R = f->x1R; f->x1R = xR; f->y2R = f->y1R; f->y1R = yR;
  *R = yR;
}

static inline void processStereoSample(LxDspContext *ctx, int mode, float *ioL, float *ioR) {
  float L = *ioL;
  float R = *ioR;
  double fs = ctx->sampleRate > 0 ? ctx->sampleRate : 44100.0;

  if (mode == LxEffectStereo) {
    // MoeKoe 立体声增强：Mid-Side 展宽 + Haas 右声道微延迟 + 软限幅
    float mid = 0.5f * (L + R);
    float side = 0.5f * (L - R) * 1.65f;
    float outL = mid + side;
    float outR = mid - side;
    int delaySamples = (int)(fs * 0.00035);
    if (delaySamples < 1) delaySamples = 1;
    if (delaySamples >= HAAS_BUF_SIZE) delaySamples = HAAS_BUF_SIZE - 1;
    ctx->haasBuf[ctx->haasIdx] = outR;
    int readIdx = (ctx->haasIdx - delaySamples + HAAS_BUF_SIZE) % HAAS_BUF_SIZE;
    outR = 0.82f * outR + 0.18f * ctx->haasBuf[readIdx];
    ctx->haasIdx = (ctx->haasIdx + 1) % HAAS_BUF_SIZE;
    *ioL = softClip(outL);
    *ioR = softClip(outR);
  } else if (mode == LxEffect8D) {
    // 8D 环绕 + 立体声增强融合
    float mid = 0.5f * (L + R);
    float side = 0.5f * (L - R) * 1.50f;
    float wL = mid + side;
    float wR = mid - side;

    ctx->lfoPhase += (2.0 * M_PI * 0.14) / fs;
    if (ctx->lfoPhase > 2.0 * M_PI) ctx->lfoPhase -= 2.0 * M_PI;
    float pan = 0.5f + 0.42f * (float)sin(ctx->lfoPhase); // 0.08 ~ 0.92
    float gainL = cosf(pan * (float)(M_PI * 0.5));
    float gainR = sinf(pan * (float)(M_PI * 0.5));

    int revDelay = (int)(fs * 0.032);
    if (revDelay >= REVERB_BUF_SIZE) revDelay = REVERB_BUF_SIZE - 1;
    int rIdx = (ctx->revIdx - revDelay + REVERB_BUF_SIZE) % REVERB_BUF_SIZE;
    float tailL = ctx->revL[rIdx];
    float tailR = ctx->revR[rIdx];
    float pL = wL * gainL * 1.15f + tailR * 0.16f;
    float pR = wR * gainR * 1.15f + tailL * 0.16f;
    ctx->revL[ctx->revIdx] = wL + tailL * 0.25f;
    ctx->revR[ctx->revIdx] = wR + tailR * 0.25f;
    ctx->revIdx = (ctx->revIdx + 1) % REVERB_BUF_SIZE;
    *ioL = softClip(pL);
    *ioR = softClip(pR);
  } else if (mode == LxEffect3D) {
    float mid = 0.5f * (L + R);
    float side = 0.5f * (L - R) * 1.55f;
    float wL = mid + side;
    float wR = mid - side;
    int delaySamples = (int)(fs * 0.0012);
    if (delaySamples >= HAAS_BUF_SIZE) delaySamples = HAAS_BUF_SIZE - 1;
    int rIdx = (ctx->haasIdx - delaySamples + HAAS_BUF_SIZE) % HAAS_BUF_SIZE;
    float dR = ctx->haasBuf[rIdx];
    ctx->haasBuf[ctx->haasIdx] = wR;
    ctx->haasIdx = (ctx->haasIdx + 1) % HAAS_BUF_SIZE;
    *ioL = softClip(wL * 0.94f + dR * 0.14f);
    *ioR = softClip(wR * 0.94f + wL * 0.08f);
  } else if (mode == LxEffectBass) {
    applyBiquad(&ctx->bassShelf, &L, &R);
    *ioL = softClip(L * 0.92f);
    *ioR = softClip(R * 0.92f);
  } else if (mode == LxEffectVocal) {
    applyBiquad(&ctx->highPass, &L, &R);
    applyBiquad(&ctx->vocalPeak, &L, &R);
    *ioL = softClip(L);
    *ioR = softClip(R);
  } else if (mode == LxEffectLive) {
    float mid = 0.5f * (L + R);
    float side = 0.5f * (L - R) * 1.35f;
    float wL = mid + side;
    float wR = mid - side;
    int revDelay = (int)(fs * 0.045);
    if (revDelay >= REVERB_BUF_SIZE) revDelay = REVERB_BUF_SIZE - 1;
    int rIdx = (ctx->revIdx - revDelay + REVERB_BUF_SIZE) % REVERB_BUF_SIZE;
    float tL = ctx->revL[rIdx];
    float tR = ctx->revR[rIdx];
    ctx->revL[ctx->revIdx] = wL + tL * 0.28f;
    ctx->revR[ctx->revIdx] = wR + tR * 0.28f;
    ctx->revIdx = (ctx->revIdx + 1) % REVERB_BUF_SIZE;
    *ioL = softClip(wL * 0.92f + tR * 0.18f);
    *ioR = softClip(wR * 0.92f + tL * 0.18f);
  }
}

static void tapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
  LxDspContext *ctx = (LxDspContext *)calloc(1, sizeof(LxDspContext));
  ctx->sampleRate = 44100.0;
  ctx->channels = 2;
  *tapStorageOut = ctx;
}

static void tapFinalize(MTAudioProcessingTapRef tap) {
  LxDspContext *ctx = (LxDspContext *)MTAudioProcessingTapGetStorage(tap);
  if (ctx) free(ctx);
}

static void tapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *processingFormat) {
  LxDspContext *ctx = (LxDspContext *)MTAudioProcessingTapGetStorage(tap);
  if (!ctx || !processingFormat) return;
  ctx->sampleRate = processingFormat->mSampleRate > 0 ? processingFormat->mSampleRate : 44100.0;
  ctx->channels = processingFormat->mChannelsPerFrame > 0 ? processingFormat->mChannelsPerFrame : 2;
  atomic_fetch_add(&g_tapPreparedCount, 1);
  atomic_store(&g_lastSampleRate, (int)ctx->sampleRate);
  initLowShelf(&ctx->bassShelf, ctx->sampleRate, 110.0, 6.5);
  initPeaking(&ctx->vocalPeak, ctx->sampleRate, 2200.0, 1.1, 4.5);
  initHighPass(&ctx->highPass, ctx->sampleRate, 115.0, 0.707);
}

static void tapUnprepare(MTAudioProcessingTapRef tap) {
  LxDspContext *ctx = (LxDspContext *)MTAudioProcessingTapGetStorage(tap);
  if (!ctx) return;
  memset(ctx->haasBuf, 0, sizeof(ctx->haasBuf));
  memset(ctx->revL, 0, sizeof(ctx->revL));
  memset(ctx->revR, 0, sizeof(ctx->revR));
}

static void tapProcess(
    MTAudioProcessingTapRef tap,
    CMItemCount numberFrames,
    MTAudioProcessingTapFlags flags,
    AudioBufferList *bufferListInOut,
    CMItemCount *numberFramesOut,
    MTAudioProcessingTapFlags *flagsOut) {
  OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, NULL, numberFramesOut);
  if (status != noErr || !bufferListInOut) return;

  int mode = atomic_load(&g_effectMode);
  if (mode == LxEffectOff) return;

  LxDspContext *ctx = (LxDspContext *)MTAudioProcessingTapGetStorage(tap);
  if (!ctx) return;

  atomic_fetch_add(&g_tapProcessCount, 1);

  CMItemCount frames = numberFramesOut && *numberFramesOut > 0 ? *numberFramesOut : numberFrames;
  if (bufferListInOut->mNumberBuffers >= 2) {
    // Non-interleaved stereo
    float *L = (float *)bufferListInOut->mBuffers[0].mData;
    float *R = (float *)bufferListInOut->mBuffers[1].mData;
    if (!L || !R) return;
    for (CMItemCount i = 0; i < frames; i++) {
      processStereoSample(ctx, mode, &L[i], &R[i]);
    }
  } else if (bufferListInOut->mNumberBuffers == 1 && bufferListInOut->mBuffers[0].mNumberChannels >= 2) {
    // Interleaved stereo
    float *data = (float *)bufferListInOut->mBuffers[0].mData;
    UInt32 ch = bufferListInOut->mBuffers[0].mNumberChannels;
    if (!data) return;
    for (CMItemCount i = 0; i < frames; i++) {
      processStereoSample(ctx, mode, &data[i * ch], &data[i * ch + 1]);
    }
  }
}

static void applyTapToPlayerItemWithTrack(AVPlayerItem *item, AVAssetTrack *track) {
  if (!item || !track) return;
  MTAudioProcessingTapCallbacks callbacks;
  callbacks.version = kMTAudioProcessingTapCallbacksVersion_0;
  callbacks.clientInfo = NULL;
  callbacks.init = tapInit;
  callbacks.finalize = tapFinalize;
  callbacks.prepare = tapPrepare;
  callbacks.unprepare = tapUnprepare;
  callbacks.process = tapProcess;

  MTAudioProcessingTapRef tap = NULL;
  OSStatus st = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap);
  atomic_store(&g_lastTapStatus, (int)st);
  if (st != noErr || !tap) return;

  AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
  params.audioTapProcessor = tap;
  CFRelease(tap);

  AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
  audioMix.inputParameters = @[params];

  if ([NSThread isMainThread]) {
    item.audioMix = audioMix;
  } else {
    __weak AVPlayerItem *weakItem = item;
    dispatch_async(dispatch_get_main_queue(), ^{
      AVPlayerItem *mainItem = weakItem;
      if (mainItem) mainItem.audioMix = audioMix;
    });
  }
  atomic_fetch_add(&g_tapAttachedCount, 1);
}

static AVAssetTrack *findAudioTrackForItem(AVPlayerItem *item) {
  if (!item) return nil;
  for (AVPlayerItemTrack *pt in item.tracks) {
    if ([pt.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) {
      return pt.assetTrack;
    }
  }
  if (item.asset) {
    return [item.asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
  }
  return nil;
}

static void attachAudioTapToItem(AVPlayerItem *item) {
  if (!item || objc_getAssociatedObject(item, kLxTapAttachedKey)) return;
  objc_setAssociatedObject(item, kLxTapAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

  AVAsset *asset = item.asset;
  if (!asset) return;

  if ([asset statusOfValueForKey:@"tracks" error:nil] == AVKeyValueStatusLoaded) {
    AVAssetTrack *track = findAudioTrackForItem(item);
    if (track) {
      applyTapToPlayerItemWithTrack(item, track);
      return;
    }
  }

  __weak AVPlayerItem *weakItem = item;
  [asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
    AVPlayerItem *strongItem = weakItem;
    if (!strongItem) return;
    NSError *err = nil;
    if ([asset statusOfValueForKey:@"tracks" error:&err] != AVKeyValueStatusLoaded) {
      atomic_store(&g_lastTapStatus, -9001);
      return;
    }
    AVAssetTrack *track = findAudioTrackForItem(strongItem);
    if (!track) {
      atomic_store(&g_lastTapStatus, -9002);
      return;
    }
    applyTapToPlayerItemWithTrack(strongItem, track);
  }];
}

@implementation AVPlayerItem (LxAudioEffectTapItem)

+ (void)load {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    Class itemCls = [AVPlayerItem class];
    Method im1 = class_getInstanceMethod(itemCls, @selector(initWithAsset:automaticallyLoadedAssetKeys:));
    Method im2 = class_getInstanceMethod(itemCls, @selector(lx_initWithAsset:automaticallyLoadedAssetKeys:));
    if (im1 && im2) method_exchangeImplementations(im1, im2);

    Class cls = [AVPlayer class];
    Method m1 = class_getInstanceMethod(cls, @selector(replaceCurrentItemWithPlayerItem:));
    Method m2 = class_getInstanceMethod(cls, @selector(lx_replaceCurrentItemWithPlayerItem:));
    if (m1 && m2) method_exchangeImplementations(m1, m2);

    Method i1 = class_getInstanceMethod(cls, @selector(initWithPlayerItem:));
    Method i2 = class_getInstanceMethod(cls, @selector(lx_initWithPlayerItem:));
    if (i1 && i2) method_exchangeImplementations(i1, i2);

    Class qCls = [AVQueuePlayer class];
    Method q1 = class_getInstanceMethod(qCls, @selector(insertItem:afterItem:));
    Method q2 = class_getInstanceMethod(qCls, @selector(lx_insertItem:afterItem:));
    if (q1 && q2) method_exchangeImplementations(q1, q2);
  });
}

- (instancetype)lx_initWithAsset:(AVAsset *)asset automaticallyLoadedAssetKeys:(NSArray<NSString *> *)keys {
  id instance = [self lx_initWithAsset:asset automaticallyLoadedAssetKeys:keys];
  if (instance) attachAudioTapToItem(instance);
  return instance;
}

@end

@implementation AVPlayer (LxAudioEffectTap)

- (instancetype)lx_initWithPlayerItem:(AVPlayerItem *)item {
  if (item) attachAudioTapToItem(item);
  return [self lx_initWithPlayerItem:item];
}

- (void)lx_replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
  if (item) attachAudioTapToItem(item);
  [self lx_replaceCurrentItemWithPlayerItem:item];
}

@end

@implementation AVQueuePlayer (LxAudioEffectTapQueue)

- (void)lx_insertItem:(AVPlayerItem *)item afterItem:(AVPlayerItem *)afterItem {
  if (item) attachAudioTapToItem(item);
  [self lx_insertItem:item afterItem:afterItem];
}

@end

@implementation AudioEffectModule

RCT_EXPORT_MODULE(AudioEffectModule);

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

RCT_EXPORT_METHOD(setAudioEffectMode:(NSString *)mode
                  resolver:(RCTPromiseResolveBlock)resolve
                  rejecter:(RCTPromiseRejectBlock)reject) {
  LxEffectMode m = LxEffectOff;
  if ([mode isEqualToString:@"stereo"]) m = LxEffectStereo;
  else if ([mode isEqualToString:@"8d"]) m = LxEffect8D;
  else if ([mode isEqualToString:@"3d"]) m = LxEffect3D;
  else if ([mode isEqualToString:@"bass"]) m = LxEffectBass;
  else if ([mode isEqualToString:@"vocal"]) m = LxEffectVocal;
  else if ([mode isEqualToString:@"live"]) m = LxEffectLive;
  atomic_store(&g_effectMode, (int)m);
  if (resolve) resolve(@(YES));
}

RCT_EXPORT_METHOD(getDiagnostics:(RCTPromiseResolveBlock)resolve
                  rejecter:(RCTPromiseRejectBlock)reject) {
  if (!resolve) return;
  resolve(@{
    @"mode": @(atomic_load(&g_effectMode)),
    @"tapAttached": @(atomic_load(&g_tapAttachedCount)),
    @"tapPrepared": @(atomic_load(&g_tapPreparedCount)),
    @"processCount": @(atomic_load(&g_tapProcessCount)),
    @"sampleRate": @(atomic_load(&g_lastSampleRate)),
    @"lastStatus": @(atomic_load(&g_lastTapStatus)),
  });
}

@end
