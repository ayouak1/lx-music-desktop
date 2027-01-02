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
static atomic_bool g_mixWithOthers = false;
static atomic_int g_tapAttachedCount = 0;
static atomic_int g_tapPreparedCount = 0;
static atomic_long g_tapProcessCount = 0;
static atomic_int g_lastSampleRate = 0;
static atomic_int g_lastTapStatus = 0;
static const void *kLxTapAttachedKey = &kLxTapAttachedKey;

#define REVERB_BUF_SIZE 16384
#define REVERB_BUF_MASK (REVERB_BUF_SIZE - 1)
#define ITD_BUF_SIZE 128
#define ITD_BUF_MASK (ITD_BUF_SIZE - 1)
#define FDN_BUF_SIZE 8192
#define AP_BUF_SIZE 1024

typedef struct {
  float b0, b1, b2, a1, a2;
  float x1L, x2L, y1L, y2L;
  float x1R, x2R, y1R, y2R;
  float procL, procR;
} BiquadFilter;

typedef struct {
  double sampleRate;
  UInt32 channels;
  int lastFxMode;

  float delayL[REVERB_BUF_SIZE];
  float delayR[REVERB_BUF_SIZE];
  int delayWriteIdx;

  float itdBufL[ITD_BUF_SIZE];
  float itdBufR[ITD_BUF_SIZE];
  int itdWriteIdx;

  float fdnBuf[4][FDN_BUF_SIZE];
  int fdnIdx[4];
  float fdnLp[4];
  int fdnLen[4];

  float apBufL[2][AP_BUF_SIZE];
  float apBufR[2][AP_BUF_SIZE];
  int apIdxL[2];
  int apIdxR[2];
  int apLenL[2];
  int apLenR[2];

  double panPhase;
  float headShadowL;
  float headShadowR;
  float revHpPrevL;
  float revHpPrevR;

  BiquadFilter bassShelf;
  BiquadFilter vocalPeak;
  BiquadFilter crispAir;
  BiquadFilter stereoWarmth;
} LxDspContext;

static inline float mkClamp(float v) {
  if (!isfinite(v)) return 0.0f;
  if (v > 0.99f) return 0.99f;
  if (v < -0.99f) return -0.99f;
  return v;
}

static inline float mkSoftLimit(float v) {
  if (!isfinite(v)) return 0.0f;
  return tanhf(v * 0.9f);
}

static inline float mkUnityLimit(float v) {
  if (!isfinite(v)) return 0.0f;
  float a = fabsf(v);
  if (a <= 0.78f) return v;
  float excess = a - 0.78f;
  float limited = 0.78f + 0.2f * tanhf(excess / 0.2f);
  return v < 0.0f ? -limited : limited;
}

static inline float mkReadFracDelay(const float *buf, int writeIdx, float delaySamplesRaw) {
  float delaySamples = delaySamplesRaw;
  if (delaySamples < 0.0f) delaySamples = 0.0f;
  float maxDelay = (float)(ITD_BUF_SIZE - 2);
  if (delaySamples > maxDelay) delaySamples = maxDelay;
  int d0 = (int)delaySamples;
  float frac = delaySamples - (float)d0;
  int idx0 = (writeIdx - d0 + ITD_BUF_SIZE) & ITD_BUF_MASK;
  int idx1 = (writeIdx - d0 - 1 + ITD_BUF_SIZE) & ITD_BUF_MASK;
  return buf[idx0] * (1.0f - frac) + buf[idx1] * frac;
}

static void resetBiquadState(BiquadFilter *f) {
  f->x1L = f->x2L = f->y1L = f->y2L = 0.0f;
  f->x1R = f->x2R = f->y1R = f->y2R = 0.0f;
  f->procL = f->procR = 0.0f;
}

static void initLowShelf(BiquadFilter *f, double fs, double freq, double gainDb) {
  double A = pow(10.0, gainDb / 40.0);
  double w0 = 2.0 * M_PI * freq / fs;
  double cosw = cos(w0);
  double sinw = sin(w0);
  double alpha = sinw / 2.0 * M_SQRT2;
  double sqA = 2.0 * sqrt(A) * alpha;
  double a0 = (A + 1.0) + (A - 1.0) * cosw + sqA;
  f->b0 = (float)((A * ((A + 1.0) - (A - 1.0) * cosw + sqA)) / a0);
  f->b1 = (float)((2.0 * A * ((A - 1.0) - (A + 1.0) * cosw)) / a0);
  f->b2 = (float)((A * ((A + 1.0) - (A - 1.0) * cosw - sqA)) / a0);
  f->a1 = (float)((-2.0 * ((A - 1.0) + (A + 1.0) * cosw)) / a0);
  f->a2 = (float)(((A + 1.0) + (A - 1.0) * cosw - sqA) / a0);
  resetBiquadState(f);
}

static void initHighShelf(BiquadFilter *f, double fs, double freq, double gainDb) {
  double A = pow(10.0, gainDb / 40.0);
  double w0 = 2.0 * M_PI * freq / fs;
  double cosw = cos(w0);
  double sinw = sin(w0);
  double alpha = sinw / 2.0 * M_SQRT2;
  double sqA = 2.0 * sqrt(A) * alpha;
  double a0 = (A + 1.0) - (A - 1.0) * cosw + sqA;
  f->b0 = (float)((A * ((A + 1.0) + (A - 1.0) * cosw + sqA)) / a0);
  f->b1 = (float)((-2.0 * A * ((A - 1.0) + (A + 1.0) * cosw)) / a0);
  f->b2 = (float)((A * ((A + 1.0) + (A - 1.0) * cosw - sqA)) / a0);
  f->a1 = (float)((2.0 * ((A - 1.0) - (A + 1.0) * cosw)) / a0);
  f->a2 = (float)(((A + 1.0) - (A - 1.0) * cosw - sqA) / a0);
  resetBiquadState(f);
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
  resetBiquadState(f);
}

static inline void applyBiquad(BiquadFilter *f, float rawL, float rawR) {
  float inL = isfinite(rawL) ? rawL : 0.0f;
  float outL = f->b0 * inL + f->b1 * f->x1L + f->b2 * f->x2L - f->a1 * f->y1L - f->a2 * f->y2L;
  if (!isfinite(outL)) {
    resetBiquadState(f);
    outL = inL;
  } else {
    f->x2L = f->x1L; f->x1L = inL; f->y2L = f->y1L; f->y1L = outL;
  }
  f->procL = outL;

  float inR = isfinite(rawR) ? rawR : 0.0f;
  float outR = f->b0 * inR + f->b1 * f->x1R + f->b2 * f->x2R - f->a1 * f->y1R - f->a2 * f->y2R;
  if (!isfinite(outR)) {
    resetBiquadState(f);
    outR = inR;
  } else {
    f->x2R = f->x1R; f->x1R = inR; f->y2R = f->y1R; f->y1R = outR;
  }
  f->procR = outR;
}

static void resetDspState(LxDspContext *ctx) {
  memset(ctx->delayL, 0, sizeof(ctx->delayL));
  memset(ctx->delayR, 0, sizeof(ctx->delayR));
  ctx->delayWriteIdx = 0;
  memset(ctx->itdBufL, 0, sizeof(ctx->itdBufL));
  memset(ctx->itdBufR, 0, sizeof(ctx->itdBufR));
  ctx->itdWriteIdx = 0;
  memset(ctx->fdnBuf, 0, sizeof(ctx->fdnBuf));
  memset(ctx->fdnIdx, 0, sizeof(ctx->fdnIdx));
  memset(ctx->fdnLp, 0, sizeof(ctx->fdnLp));
  memset(ctx->apBufL, 0, sizeof(ctx->apBufL));
  memset(ctx->apBufR, 0, sizeof(ctx->apBufR));
  memset(ctx->apIdxL, 0, sizeof(ctx->apIdxL));
  memset(ctx->apIdxR, 0, sizeof(ctx->apIdxR));
  ctx->panPhase = 0.0;
  ctx->headShadowL = 0.0f;
  ctx->headShadowR = 0.0f;
  ctx->revHpPrevL = 0.0f;
  ctx->revHpPrevR = 0.0f;
  resetBiquadState(&ctx->bassShelf);
  resetBiquadState(&ctx->vocalPeak);
  resetBiquadState(&ctx->crispAir);
  resetBiquadState(&ctx->stereoWarmth);
}

static void setupLengths(LxDspContext *ctx) {
  double sr = ctx->sampleRate > 0 ? ctx->sampleRate : 44100.0;
  int f0 = (int)(sr * 0.0313);
  int f1 = (int)(sr * 0.0379);
  int f2 = (int)(sr * 0.0467);
  int f3 = (int)(sr * 0.0571);
  ctx->fdnLen[0] = f0 < 64 ? 64 : (f0 >= FDN_BUF_SIZE ? FDN_BUF_SIZE - 1 : f0);
  ctx->fdnLen[1] = f1 < 64 ? 64 : (f1 >= FDN_BUF_SIZE ? FDN_BUF_SIZE - 1 : f1);
  ctx->fdnLen[2] = f2 < 64 ? 64 : (f2 >= FDN_BUF_SIZE ? FDN_BUF_SIZE - 1 : f2);
  ctx->fdnLen[3] = f3 < 64 ? 64 : (f3 >= FDN_BUF_SIZE ? FDN_BUF_SIZE - 1 : f3);

  int al0 = (int)(sr * 0.0047);
  int al1 = (int)(sr * 0.0083);
  int ar0 = (int)(sr * 0.0053);
  int ar1 = (int)(sr * 0.0091);
  ctx->apLenL[0] = al0 < 16 ? 16 : (al0 >= AP_BUF_SIZE ? AP_BUF_SIZE - 1 : al0);
  ctx->apLenL[1] = al1 < 16 ? 16 : (al1 >= AP_BUF_SIZE ? AP_BUF_SIZE - 1 : al1);
  ctx->apLenR[0] = ar0 < 16 ? 16 : (ar0 >= AP_BUF_SIZE ? AP_BUF_SIZE - 1 : ar0);
  ctx->apLenR[1] = ar1 < 16 ? 16 : (ar1 >= AP_BUF_SIZE ? AP_BUF_SIZE - 1 : ar1);
}

static inline void processStereoSample(LxDspContext *ctx, int mode, float *ioL, float *ioR) {
  double sr = ctx->sampleRate > 0 ? ctx->sampleRate : 44100.0;
  double phaseInc = (2.0 * M_PI) / 9.0 / sr;
  float maxItdSamples = (float)(sr * 0.0006);

  int d1 = (int)(sr * 0.023); if (d1 >= REVERB_BUF_SIZE) d1 = REVERB_BUF_SIZE - 1;
  int d2 = (int)(sr * 0.053); if (d2 >= REVERB_BUF_SIZE) d2 = REVERB_BUF_SIZE - 1;
  int d3 = (int)(sr * 0.097); if (d3 >= REVERB_BUF_SIZE) d3 = REVERB_BUF_SIZE - 1;

  int er1L = (int)(sr * 0.0268); if (er1L >= REVERB_BUF_SIZE) er1L = REVERB_BUF_SIZE - 1;
  int er1R = (int)(sr * 0.0281); if (er1R >= REVERB_BUF_SIZE) er1R = REVERB_BUF_SIZE - 1;
  int er2L = (int)(sr * 0.0399); if (er2L >= REVERB_BUF_SIZE) er2L = REVERB_BUF_SIZE - 1;
  int er2R = (int)(sr * 0.0417); if (er2R >= REVERB_BUF_SIZE) er2R = REVERB_BUF_SIZE - 1;
  int er3L = (int)(sr * 0.0563); if (er3L >= REVERB_BUF_SIZE) er3L = REVERB_BUF_SIZE - 1;
  int er3R = (int)(sr * 0.0591); if (er3R >= REVERB_BUF_SIZE) er3R = REVERB_BUF_SIZE - 1;

  float l = isfinite(*ioL) ? *ioL : 0.0f;
  float r = isfinite(*ioR) ? *ioR : 0.0f;

  // 1-pole high-pass (~450Hz) for airy spatial reflections
  float hpL = l - ctx->revHpPrevL;
  ctx->revHpPrevL += 0.06f * hpL;
  float hpR = r - ctx->revHpPrevR;
  ctx->revHpPrevR += 0.06f * hpR;

  int wIdx = ctx->delayWriteIdx;
  ctx->delayL[wIdx] = hpL;
  ctx->delayR[wIdx] = hpR;

  if (mode == LxEffect8D) {
    // 同步 MoeKoeMusic-Mobile 升级版：8D 空间旋转 + 立体声 FDN 融合
    double theta = ctx->panPhase;
    ctx->panPhase += phaseInc;
    if (ctx->panPhase >= 2.0 * M_PI) ctx->panPhase -= 2.0 * M_PI;

    float azSin = (float)sin(theta);

    float mid = (l + r) * 0.5f;
    float side = (l - r) * 0.5f;
    float wideL = mid + side * 1.40f;
    float wideR = mid - side * 1.40f;

    int iw = ctx->itdWriteIdx;
    ctx->itdBufL[iw] = wideL;
    ctx->itdBufR[iw] = wideR;

    float itdMax = (float)(sr * 0.00045);
    float itdL = azSin > 0.0f ? azSin * itdMax : 0.0f;
    float itdR = azSin < 0.0f ? -azSin * itdMax : 0.0f;
    float earL = mkReadFracDelay(ctx->itdBufL, iw, itdL);
    float earR = mkReadFracDelay(ctx->itdBufR, iw, itdR);
    ctx->itdWriteIdx = (iw + 1) & ITD_BUF_MASK;

    float angle = (azSin + 1.0f) * (float)(M_PI * 0.25);
    float gL = 0.42f + 0.64f * cosf(angle);
    float gR = 0.42f + 0.64f * sinf(angle);

    float alphaL = 0.97f - 0.29f * (azSin > 0.0f ? azSin : 0.0f);
    float alphaR = 0.97f - 0.29f * (-azSin > 0.0f ? -azSin : 0.0f);
    ctx->headShadowL += alphaL * (earL - ctx->headShadowL);
    ctx->headShadowR += alphaR * (earR - ctx->headShadowR);

    float dryL = ctx->headShadowL * gL * 0.92f;
    float dryR = ctx->headShadowR * gR * 0.92f;

    int e1L = (wIdx - er1L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e1R = (wIdx - er1R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e2L = (wIdx - er2L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e2R = (wIdx - er2R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e3L = (wIdx - er3L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e3R = (wIdx - er3R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;

    float dl = ctx->delayL[e1L];
    for (int s = 0; s < 2; s++) {
      int ai = ctx->apIdxL[s];
      float bufOut = ctx->apBufL[s][ai];
      float apIn = dl + 0.52f * bufOut;
      ctx->apBufL[s][ai] = mkClamp(apIn);
      dl = bufOut - 0.52f * apIn;
      int nextAi = ai + 1;
      ctx->apIdxL[s] = nextAi >= ctx->apLenL[s] ? 0 : nextAi;
    }
    float dr = ctx->delayR[e1R];
    for (int s = 0; s < 2; s++) {
      int ai = ctx->apIdxR[s];
      float bufOut = ctx->apBufR[s][ai];
      float apIn = dr + 0.52f * bufOut;
      ctx->apBufR[s][ai] = mkClamp(apIn);
      dr = bufOut - 0.52f * apIn;
      int nextAi = ai + 1;
      ctx->apIdxR[s] = nextAi >= ctx->apLenR[s] ? 0 : nextAi;
    }

    float erL = 0.50f * dl - 0.36f * ctx->delayR[e2L] + 0.24f * ctx->delayL[e3L];
    float erR = 0.50f * dr + 0.36f * ctx->delayL[e2R] - 0.24f * ctx->delayR[e3R];

    float f0 = ctx->fdnBuf[0][ctx->fdnIdx[0]];
    float f1 = ctx->fdnBuf[1][ctx->fdnIdx[1]];
    float f2 = ctx->fdnBuf[2][ctx->fdnIdx[2]];
    float f3 = ctx->fdnBuf[3][ctx->fdnIdx[3]];
    ctx->fdnLp[0] += 0.74f * (f0 - ctx->fdnLp[0]); f0 = ctx->fdnLp[0];
    ctx->fdnLp[1] += 0.74f * (f1 - ctx->fdnLp[1]); f1 = ctx->fdnLp[1];
    ctx->fdnLp[2] += 0.74f * (f2 - ctx->fdnLp[2]); f2 = ctx->fdnLp[2];
    ctx->fdnLp[3] += 0.74f * (f3 - ctx->fdnLp[3]); f3 = ctx->fdnLp[3];

    float hGain = 0.425f;
    float t0 = (f0 + f1 + f2 + f3) * hGain;
    float t1 = (f0 - f1 + f2 - f3) * hGain;
    float t2 = (f0 + f1 - f2 - f3) * hGain;
    float t3 = (f0 - f1 - f2 + f3) * hGain;

    ctx->fdnBuf[0][ctx->fdnIdx[0]] = mkClamp(t0 + dl * 0.58f);
    ctx->fdnBuf[1][ctx->fdnIdx[1]] = mkClamp(t1 + dr * 0.58f);
    ctx->fdnBuf[2][ctx->fdnIdx[2]] = mkClamp(t2 - dl * 0.58f);
    ctx->fdnBuf[3][ctx->fdnIdx[3]] = mkClamp(t3 + dr * 0.58f);
    for (int k = 0; k < 4; k++) {
      int nextIdx = ctx->fdnIdx[k] + 1;
      ctx->fdnIdx[k] = nextIdx >= ctx->fdnLen[k] ? 0 : nextIdx;
    }

    float tailL = 0.45f * (f0 - f2) + 0.26f * (f1 + f3);
    float tailR = 0.45f * (f1 + f3) - 0.26f * (f0 - f2);
    float wetL = erL * 0.34f + tailL * 0.62f;
    float wetR = erR * 0.34f + tailR * 0.62f;

    applyBiquad(&ctx->stereoWarmth, dryL + wetL, dryR + wetR);
    applyBiquad(&ctx->crispAir, ctx->stereoWarmth.procL, ctx->stereoWarmth.procR);
    l = mkUnityLimit(ctx->crispAir.procL * 1.02f);
    r = mkUnityLimit(ctx->crispAir.procR * 1.02f);
  } else if (mode == LxEffect3D) {
    float mid = (l + r) * 0.5f;
    float side = (l - r) * 0.5f;
    int rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    float airL = 0.1f * ctx->delayR[rIdx1] + 0.06f * ctx->delayL[rIdx2];
    float airR = 0.1f * ctx->delayL[rIdx1] + 0.06f * ctx->delayR[rIdx2];
    l = mid * 0.96f + side * 1.75f + airL;
    r = mid * 0.96f - side * 1.75f + airR;
    applyBiquad(&ctx->crispAir, l, r);
    l = mkSoftLimit(ctx->crispAir.procL * 0.88f);
    r = mkSoftLimit(ctx->crispAir.procR * 0.88f);
  } else if (mode == LxEffectStereo) {
    // 1:1 MoeKoe Stereo Enhancement: All-Pass + Early Reflections + 4ch Hadamard FDN + 1.5x M/S + CrispAir
    int e1L = (wIdx - er1L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e1R = (wIdx - er1R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e2L = (wIdx - er2L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e2R = (wIdx - er2R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e3L = (wIdx - er3L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int e3R = (wIdx - er3R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;

    float dl = ctx->delayL[e1L];
    for (int s = 0; s < 2; s++) {
      int ai = ctx->apIdxL[s];
      float bufOut = ctx->apBufL[s][ai];
      float apIn = dl + 0.52f * bufOut;
      ctx->apBufL[s][ai] = mkClamp(apIn);
      dl = bufOut - 0.52f * apIn;
      int nextAi = ai + 1;
      ctx->apIdxL[s] = nextAi >= ctx->apLenL[s] ? 0 : nextAi;
    }

    float dr = ctx->delayR[e1R];
    for (int s = 0; s < 2; s++) {
      int ai = ctx->apIdxR[s];
      float bufOut = ctx->apBufR[s][ai];
      float apIn = dr + 0.52f * bufOut;
      ctx->apBufR[s][ai] = mkClamp(apIn);
      dr = bufOut - 0.52f * apIn;
      int nextAi = ai + 1;
      ctx->apIdxR[s] = nextAi >= ctx->apLenR[s] ? 0 : nextAi;
    }

    float erL = 0.5f * dl - 0.36f * ctx->delayR[e2L] + 0.24f * ctx->delayL[e3L];
    float erR = 0.5f * dr + 0.36f * ctx->delayL[e2R] - 0.24f * ctx->delayR[e3R];

    float f0 = ctx->fdnBuf[0][ctx->fdnIdx[0]];
    float f1 = ctx->fdnBuf[1][ctx->fdnIdx[1]];
    float f2 = ctx->fdnBuf[2][ctx->fdnIdx[2]];
    float f3 = ctx->fdnBuf[3][ctx->fdnIdx[3]];
    ctx->fdnLp[0] += 0.74f * (f0 - ctx->fdnLp[0]); f0 = ctx->fdnLp[0];
    ctx->fdnLp[1] += 0.74f * (f1 - ctx->fdnLp[1]); f1 = ctx->fdnLp[1];
    ctx->fdnLp[2] += 0.74f * (f2 - ctx->fdnLp[2]); f2 = ctx->fdnLp[2];
    ctx->fdnLp[3] += 0.74f * (f3 - ctx->fdnLp[3]); f3 = ctx->fdnLp[3];

    float hGain = 0.425f;
    float t0 = (f0 + f1 + f2 + f3) * hGain;
    float t1 = (f0 - f1 + f2 - f3) * hGain;
    float t2 = (f0 + f1 - f2 - f3) * hGain;
    float t3 = (f0 - f1 - f2 + f3) * hGain;

    ctx->fdnBuf[0][ctx->fdnIdx[0]] = mkClamp(t0 + dl * 0.58f);
    ctx->fdnBuf[1][ctx->fdnIdx[1]] = mkClamp(t1 + dr * 0.58f);
    ctx->fdnBuf[2][ctx->fdnIdx[2]] = mkClamp(t2 - dl * 0.58f);
    ctx->fdnBuf[3][ctx->fdnIdx[3]] = mkClamp(t3 + dr * 0.58f);
    for (int k = 0; k < 4; k++) {
      int nextIdx = ctx->fdnIdx[k] + 1;
      ctx->fdnIdx[k] = nextIdx >= ctx->fdnLen[k] ? 0 : nextIdx;
    }

    float tailL = 0.45f * (f0 - f2) + 0.26f * (f1 + f3);
    float tailR = 0.45f * (f1 + f3) - 0.26f * (f0 - f2);

    float mid = (l + r) * 0.5f;
    float side = (l - r) * 0.5f;
    float dryL = mid + side * 1.62f;
    float dryR = mid - side * 1.62f;

    float wetL = erL * 0.46f + tailL * 0.85f;
    float wetR = erR * 0.46f + tailR * 0.85f;

    applyBiquad(&ctx->stereoWarmth, dryL + wetL, dryR + wetR);
    applyBiquad(&ctx->crispAir, ctx->stereoWarmth.procL, ctx->stereoWarmth.procR);
    l = mkUnityLimit(ctx->crispAir.procL * 1.04f);
    r = mkUnityLimit(ctx->crispAir.procR * 1.04f);
  } else if (mode == LxEffectBass) {
    applyBiquad(&ctx->bassShelf, l * 0.76f, r * 0.76f);
    l = mkClamp(ctx->bassShelf.procL);
    r = mkClamp(ctx->bassShelf.procR);
  } else if (mode == LxEffectVocal) {
    applyBiquad(&ctx->vocalPeak, l * 0.85f, r * 0.85f);
    l = mkClamp(ctx->vocalPeak.procL);
    r = mkClamp(ctx->vocalPeak.procR);
  } else if (mode == LxEffectLive) {
    int rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    int rIdx3 = (wIdx - d3 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
    float wetL = 0.22f * ctx->delayL[rIdx1] + 0.16f * ctx->delayR[rIdx2] + 0.11f * ctx->delayL[rIdx3];
    float wetR = 0.22f * ctx->delayR[rIdx1] + 0.16f * ctx->delayL[rIdx2] + 0.11f * ctx->delayR[rIdx3];
    float mid = (l + r) * 0.5f;
    float side = (l - r) * 0.5f;
    l = mkSoftLimit(mid * 0.88f + side * 1.35f + wetL);
    r = mkSoftLimit(mid * 0.88f - side * 1.35f + wetR);
  }

  ctx->delayWriteIdx = (wIdx + 1) & REVERB_BUF_MASK;
  *ioL = l;
  *ioR = r;
}

static void tapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
  LxDspContext *ctx = (LxDspContext *)calloc(1, sizeof(LxDspContext));
  ctx->sampleRate = 44100.0;
  ctx->channels = 2;
  ctx->lastFxMode = LxEffectOff;
  setupLengths(ctx);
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
  setupLengths(ctx);
  initLowShelf(&ctx->bassShelf, ctx->sampleRate, 135.0, 7.0);
  initPeaking(&ctx->vocalPeak, ctx->sampleRate, 2400.0, 0.9, 5.5);
  initHighShelf(&ctx->crispAir, ctx->sampleRate, 6000.0, 3.5);
  initLowShelf(&ctx->stereoWarmth, ctx->sampleRate, 115.0, 2.6);
  resetDspState(ctx);
}

static void tapUnprepare(MTAudioProcessingTapRef tap) {
  LxDspContext *ctx = (LxDspContext *)MTAudioProcessingTapGetStorage(tap);
  if (!ctx) return;
  resetDspState(ctx);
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

  LxDspContext *ctx = (LxDspContext *)MTAudioProcessingTapGetStorage(tap);
  if (!ctx) return;

  int mode = atomic_load(&g_effectMode);
  if (mode != ctx->lastFxMode) {
    resetDspState(ctx);
    ctx->lastFxMode = mode;
  }
  if (mode == LxEffectOff) return;

  atomic_fetch_add(&g_tapProcessCount, 1);

  CMItemCount frames = numberFramesOut && *numberFramesOut > 0 ? *numberFramesOut : numberFrames;
  if (bufferListInOut->mNumberBuffers >= 2) {
    float *L = (float *)bufferListInOut->mBuffers[0].mData;
    float *R = (float *)bufferListInOut->mBuffers[1].mData;
    if (!L || !R) return;
    for (CMItemCount i = 0; i < frames; i++) {
      processStereoSample(ctx, mode, &L[i], &R[i]);
    }
  } else if (bufferListInOut->mNumberBuffers == 1 && bufferListInOut->mBuffers[0].mNumberChannels >= 2) {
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

    Class sCls = [AVAudioSession class];
    Method s1 = class_getInstanceMethod(sCls, @selector(setCategory:withOptions:error:));
    Method s2 = class_getInstanceMethod(sCls, @selector(lx_setCategory:withOptions:error:));
    if (s1 && s2) method_exchangeImplementations(s1, s2);

    Method sm1 = class_getInstanceMethod(sCls, @selector(setCategory:mode:options:error:));
    Method sm2 = class_getInstanceMethod(sCls, @selector(lx_setCategory:mode:options:error:));
    if (sm1 && sm2) method_exchangeImplementations(sm1, sm2);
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

@implementation AVAudioSession (LxMixWithOthers)

- (BOOL)lx_setCategory:(AVAudioSessionCategory)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
  if (atomic_load(&g_mixWithOthers) && [category isEqualToString:AVAudioSessionCategoryPlayback]) {
    options |= AVAudioSessionCategoryOptionMixWithOthers;
  }
  return [self lx_setCategory:category withOptions:options error:outError];
}

- (BOOL)lx_setCategory:(AVAudioSessionCategory)category mode:(AVAudioSessionMode)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
  if (atomic_load(&g_mixWithOthers) && [category isEqualToString:AVAudioSessionCategoryPlayback]) {
    options |= AVAudioSessionCategoryOptionMixWithOthers;
  }
  return [self lx_setCategory:category mode:mode options:options error:outError];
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

RCT_EXPORT_METHOD(setMixWithOthers:(BOOL)mix
                  resolver:(RCTPromiseResolveBlock)resolve
                  rejecter:(RCTPromiseRejectBlock)reject) {
  atomic_store(&g_mixWithOthers, mix);
  AVAudioSession *session = [AVAudioSession sharedInstance];
  AVAudioSessionCategoryOptions opts = mix ? AVAudioSessionCategoryOptionMixWithOthers : 0;
  NSError *err = nil;
  [session setCategory:AVAudioSessionCategoryPlayback withOptions:opts error:&err];
  [session setActive:YES error:nil];
  if (resolve) resolve(@(err == nil));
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
