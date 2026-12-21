import fs from 'node:fs';
import path from 'node:path';

const root = process.cwd();
const rntpJava = path.join(
  root,
  'node_modules',
  'react-native-track-player',
  'android',
  'src',
  'main',
  'java',
  'com',
  'guichaguri',
  'trackplayer'
);

if (!fs.existsSync(rntpJava)) {
  console.log('[patch-android-audio-fx] react-native-track-player android dir not found, skipping.');
  process.exit(0);
}

function mustReplace(src, target, replacement, label) {
  if (!src.includes(target)) {
    throw new Error(`[patch-android-audio-fx] Target not found for: ${label}`);
  }
  return src.replace(target, replacement);
}

// 1. Write MoeKoeAudioProcessor.java
const audioDir = path.join(rntpJava, 'audio');
fs.mkdirSync(audioDir, { recursive: true });
const processorPath = path.join(audioDir, 'MoeKoeAudioProcessor.java');

const processorJava = `package com.guichaguri.trackplayer.audio;

import androidx.annotation.NonNull;
import androidx.media3.common.C;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.common.audio.BaseAudioProcessor;
import androidx.media3.common.util.UnstableApi;

import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.concurrent.atomic.AtomicInteger;

@UnstableApi
public class MoeKoeAudioProcessor extends BaseAudioProcessor {
  public static final int FX_OFF = 0;
  public static final int FX_8D = 1;
  public static final int FX_3D = 2;
  public static final int FX_STEREO = 3;
  public static final int FX_BASS = 4;
  public static final int FX_VOCAL = 5;
  public static final int FX_LIVE = 6;

  private static final AtomicInteger currentMode = new AtomicInteger(FX_OFF);

  public static void setEffectMode(String mode) {
    int next = FX_OFF;
    if ("8d".equals(mode)) next = FX_8D;
    else if ("3d".equals(mode)) next = FX_3D;
    else if ("stereo".equals(mode)) next = FX_STEREO;
    else if ("bass".equals(mode)) next = FX_BASS;
    else if ("vocal".equals(mode)) next = FX_VOCAL;
    else if ("live".equals(mode)) next = FX_LIVE;
    currentMode.set(next);
  }

  public static int getEffectMode() {
    return currentMode.get();
  }

  private static final int REVERB_BUF_SIZE = 16384;
  private static final int REVERB_BUF_MASK = REVERB_BUF_SIZE - 1;
  private static final int ITD_BUF_SIZE = 128;
  private static final int ITD_BUF_MASK = ITD_BUF_SIZE - 1;
  private static final int FDN_BUF_SIZE = 8192;
  private static final int AP_BUF_SIZE = 1024;
  private static final int LA_SIZE = 128;
  private static final int LA_MASK = LA_SIZE - 1;

  private static final class Biquad {
    float b0 = 1f, b1 = 0f, b2 = 0f, a1 = 0f, a2 = 0f;
    float x1L = 0f, x2L = 0f, y1L = 0f, y2L = 0f;
    float x1R = 0f, x2R = 0f, y1R = 0f, y2R = 0f;
    float procL = 0f, procR = 0f;

    void resetState() {
      x1L = 0f; x2L = 0f; y1L = 0f; y2L = 0f;
      x1R = 0f; x2R = 0f; y1R = 0f; y2R = 0f;
    }

    void setupLowShelf(double sampleRate, double freq, double gainDb) {
      double a = Math.pow(10.0, gainDb / 40.0);
      double w0 = 2.0 * Math.PI * freq / sampleRate;
      double cosw0 = Math.cos(w0);
      double sinw0 = Math.sin(w0);
      double alpha = sinw0 / 2.0 * Math.sqrt(2.0);
      double sqrtA2Alpha = 2.0 * Math.sqrt(a) * alpha;
      double a0 = (a + 1.0) + (a - 1.0) * cosw0 + sqrtA2Alpha;
      b0 = (float) ((a * ((a + 1.0) - (a - 1.0) * cosw0 + sqrtA2Alpha)) / a0);
      b1 = (float) ((2.0 * a * ((a - 1.0) - (a + 1.0) * cosw0)) / a0);
      b2 = (float) ((a * ((a + 1.0) - (a - 1.0) * cosw0 - sqrtA2Alpha)) / a0);
      a1 = (float) ((-2.0 * ((a - 1.0) + (a + 1.0) * cosw0)) / a0);
      a2 = (float) (((a + 1.0) + (a - 1.0) * cosw0 - sqrtA2Alpha) / a0);
    }

    void setupHighShelf(double sampleRate, double freq, double gainDb) {
      double a = Math.pow(10.0, gainDb / 40.0);
      double w0 = 2.0 * Math.PI * freq / sampleRate;
      double cosw0 = Math.cos(w0);
      double sinw0 = Math.sin(w0);
      double alpha = sinw0 / 2.0 * Math.sqrt(2.0);
      double sqrtA2Alpha = 2.0 * Math.sqrt(a) * alpha;
      double a0 = (a + 1.0) - (a - 1.0) * cosw0 + sqrtA2Alpha;
      b0 = (float) ((a * ((a + 1.0) + (a - 1.0) * cosw0 + sqrtA2Alpha)) / a0);
      b1 = (float) ((-2.0 * a * ((a - 1.0) + (a + 1.0) * cosw0)) / a0);
      b2 = (float) ((a * ((a + 1.0) + (a - 1.0) * cosw0 - sqrtA2Alpha)) / a0);
      a1 = (float) ((2.0 * ((a - 1.0) - (a + 1.0) * cosw0)) / a0);
      a2 = (float) (((a + 1.0) - (a - 1.0) * cosw0 - sqrtA2Alpha) / a0);
    }

    void setupPeaking(double sampleRate, double freq, double q, double gainDb) {
      double a = Math.pow(10.0, gainDb / 40.0);
      double w0 = 2.0 * Math.PI * freq / sampleRate;
      double cosw0 = Math.cos(w0);
      double sinw0 = Math.sin(w0);
      double alpha = sinw0 / (2.0 * q);
      double a0 = 1.0 + alpha / a;
      b0 = (float) ((1.0 + alpha * a) / a0);
      b1 = (float) ((-2.0 * cosw0) / a0);
      b2 = (float) ((1.0 - alpha * a) / a0);
      a1 = (float) ((-2.0 * cosw0) / a0);
      a2 = (float) ((1.0 - alpha / a) / a0);
    }

    void processSample(float rawL, float rawR) {
      float inL = Float.isFinite(rawL) ? rawL : 0f;
      float outL = b0 * inL + b1 * x1L + b2 * x2L - a1 * y1L - a2 * y2L;
      if (!Float.isFinite(outL)) {
        resetState();
        outL = inL;
      } else {
        x2L = x1L; x1L = inL;
        y2L = y1L; y1L = outL;
      }
      procL = outL;

      float inR = Float.isFinite(rawR) ? rawR : 0f;
      float outR = b0 * inR + b1 * x1R + b2 * x2R - a1 * y1R - a2 * y2R;
      if (!Float.isFinite(outR)) {
        resetState();
        outR = inR;
      } else {
        x2R = x1R; x1R = inR;
        y2R = y1R; y1R = outR;
      }
      procR = outR;
    }
  }

  private final float[] delayL = new float[REVERB_BUF_SIZE];
  private final float[] delayR = new float[REVERB_BUF_SIZE];
  private int delayWriteIdx = 0;

  private final float[] itdBufL = new float[ITD_BUF_SIZE];
  private final float[] itdBufR = new float[ITD_BUF_SIZE];
  private int itdWriteIdx = 0;

  private final float[][] fdnBuf = new float[4][FDN_BUF_SIZE];
  private final int[] fdnIdx = new int[4];
  private final float[] fdnLp = new float[4];

  private final float[][] apBufL = new float[2][AP_BUF_SIZE];
  private final float[][] apBufR = new float[2][AP_BUF_SIZE];
  private final int[] apIdxL = new int[2];
  private final int[] apIdxR = new int[2];

  private final int[] fdnLen = new int[4];
  private final int[] apLenL = new int[2];
  private final int[] apLenR = new int[2];

  private final float[] laBufL = new float[LA_SIZE];
  private final float[] laBufR = new float[LA_SIZE];
  private int laIdx = 0;
  private float laGain = 1.0f;

  private double panPhase = 0.0;
  private float headShadowL = 0f;
  private float headShadowR = 0f;
  private float revHpPrevL = 0f;
  private float revHpPrevR = 0f;
  private double sampleRate = 44100.0;
  private int inputChannelCount = 2;
  private int configuredEncoding = C.ENCODING_PCM_16BIT;
  private int lastFxMode = FX_OFF;

  private final Biquad bassShelf = new Biquad();
  private final Biquad vocalPeak = new Biquad();
  private final Biquad crispAir = new Biquad();

  private static float mkClamp(float v) {
    if (!Float.isFinite(v)) return 0f;
    if (v > 0.99f) return 0.99f;
    if (v < -0.99f) return -0.99f;
    return v;
  }

  private static float mkSoftLimit(float v) {
    if (!Float.isFinite(v)) return 0f;
    return (float) Math.tanh(v * 0.90);
  }

  private static float mkUnityLimit(float v) {
    if (!Float.isFinite(v)) return 0f;
    float a = Math.abs(v);
    if (a <= 0.78f) return v;
    double excess = a - 0.78;
    float limited = (float) (0.78 + 0.20 * Math.tanh(excess / 0.20));
    return v < 0f ? -limited : limited;
  }

  private static float mkReadFracDelay(float[] buf, int writeIdx, float delaySamples) {
    if (delaySamples < 0f) delaySamples = 0f;
    float maxDelay = (float) (ITD_BUF_SIZE - 2);
    if (delaySamples > maxDelay) delaySamples = maxDelay;
    int d0 = (int) delaySamples;
    float frac = delaySamples - d0;
    int idx0 = (writeIdx - d0 + ITD_BUF_SIZE) & ITD_BUF_MASK;
    int idx1 = (writeIdx - d0 - 1 + ITD_BUF_SIZE) & ITD_BUF_MASK;
    return buf[idx0] * (1f - frac) + buf[idx1] * frac;
  }

  private void resetDspState() {
    Arrays.fill(delayL, 0f);
    Arrays.fill(delayR, 0f);
    delayWriteIdx = 0;
    Arrays.fill(itdBufL, 0f);
    Arrays.fill(itdBufR, 0f);
    itdWriteIdx = 0;
    for (int k = 0; k < 4; k++) {
      Arrays.fill(fdnBuf[k], 0f);
      fdnIdx[k] = 0;
      fdnLp[k] = 0f;
    }
    for (int s = 0; s < 2; s++) {
      Arrays.fill(apBufL[s], 0f);
      Arrays.fill(apBufR[s], 0f);
      apIdxL[s] = 0;
      apIdxR[s] = 0;
    }
    Arrays.fill(laBufL, 0f);
    Arrays.fill(laBufR, 0f);
    laIdx = 0;
    laGain = 1.0f;
    panPhase = 0.0;
    headShadowL = 0f;
    headShadowR = 0f;
    revHpPrevL = 0f;
    revHpPrevR = 0f;
    bassShelf.resetState();
    vocalPeak.resetState();
    crispAir.resetState();
  }

  @NonNull
  @Override
  protected AudioProcessor.AudioFormat onConfigure(@NonNull AudioProcessor.AudioFormat inputAudioFormat) {
    if ((inputAudioFormat.channelCount != 1 && inputAudioFormat.channelCount != 2)
        || (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT
            && inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT)) {
      return AudioProcessor.AudioFormat.NOT_SET;
    }
    sampleRate = inputAudioFormat.sampleRate > 0 ? inputAudioFormat.sampleRate : 44100.0;
    inputChannelCount = inputAudioFormat.channelCount;
    configuredEncoding = inputAudioFormat.encoding;
    bassShelf.setupLowShelf(sampleRate, 135.0, 7.0);
    vocalPeak.setupPeaking(sampleRate, 2400.0, 0.9, 5.5);
    crispAir.setupHighShelf(sampleRate, 6000.0, 3.0);
    resetDspState();
    if (inputChannelCount == 1) {
      return new AudioProcessor.AudioFormat(inputAudioFormat.sampleRate, 2, inputAudioFormat.encoding);
    }
    return inputAudioFormat;
  }

  @Override
  protected void onFlush() {
    resetDspState();
  }

  @Override
  protected void onReset() {
    resetDspState();
  }

  @Override
  public void queueInput(@NonNull ByteBuffer inputBuffer) {
    int remaining = inputBuffer.remaining();
    if (remaining <= 0) return;

    int fxMode = getEffectMode();
    if (fxMode != lastFxMode) {
      resetDspState();
      lastFxMode = fxMode;
    }

    boolean isFloat = configuredEncoding == C.ENCODING_PCM_FLOAT;
    int bytesPerSample = isFloat ? 4 : 2;
    int bytesPerInFrame = bytesPerSample * inputChannelCount;
    int bytesPerOutFrame = bytesPerSample * 2;
    int frames = remaining / bytesPerInFrame;
    if (frames <= 0) return;

    if (fxMode == FX_OFF) {
      if (inputChannelCount == 2) {
        int bytesToCopy = frames * bytesPerInFrame;
        ByteBuffer out = replaceOutputBuffer(bytesToCopy);
        if (bytesToCopy == remaining) {
          out.put(inputBuffer);
        } else {
          ByteBuffer slice = inputBuffer.slice();
          slice.limit(bytesToCopy);
          out.put(slice);
          inputBuffer.position(inputBuffer.position() + bytesToCopy);
        }
        out.flip();
      } else {
        ByteBuffer out = replaceOutputBuffer(frames * bytesPerOutFrame);
        for (int i = 0; i < frames; i++) {
          if (isFloat) {
            float s = inputBuffer.getFloat();
            out.putFloat(s);
            out.putFloat(s);
          } else {
            short s = inputBuffer.getShort();
            out.putShort(s);
            out.putShort(s);
          }
        }
        out.flip();
      }
      return;
    }

    ByteBuffer out = replaceOutputBuffer(frames * bytesPerOutFrame);
    double sr = sampleRate > 0.0 ? sampleRate : 44100.0;
    double phaseInc = (2.0 * Math.PI / 9.0) / sr;
    int d1 = Math.min((int) (sr * 0.023), REVERB_BUF_SIZE - 1);
    int d2 = Math.min((int) (sr * 0.053), REVERB_BUF_SIZE - 1);
    int d3 = Math.min((int) (sr * 0.097), REVERB_BUF_SIZE - 1);

    int er1L = Math.min((int) (sr * 0.0268), REVERB_BUF_SIZE - 1);
    int er1R = Math.min((int) (sr * 0.0281), REVERB_BUF_SIZE - 1);
    int er2L = Math.min((int) (sr * 0.0399), REVERB_BUF_SIZE - 1);
    int er2R = Math.min((int) (sr * 0.0417), REVERB_BUF_SIZE - 1);
    int er3L = Math.min((int) (sr * 0.0563), REVERB_BUF_SIZE - 1);
    int er3R = Math.min((int) (sr * 0.0591), REVERB_BUF_SIZE - 1);

    fdnLen[0] = Math.max(64, Math.min(FDN_BUF_SIZE - 1, (int) (sr * 0.0313)));
    fdnLen[1] = Math.max(64, Math.min(FDN_BUF_SIZE - 1, (int) (sr * 0.0379)));
    fdnLen[2] = Math.max(64, Math.min(FDN_BUF_SIZE - 1, (int) (sr * 0.0467)));
    fdnLen[3] = Math.max(64, Math.min(FDN_BUF_SIZE - 1, (int) (sr * 0.0571)));
    for (int k = 0; k < 4; k++) {
      if (fdnIdx[k] < 0 || fdnIdx[k] >= fdnLen[k]) fdnIdx[k] = 0;
    }

    apLenL[0] = Math.max(16, Math.min(AP_BUF_SIZE - 1, (int) (sr * 0.0047)));
    apLenL[1] = Math.max(16, Math.min(AP_BUF_SIZE - 1, (int) (sr * 0.0083)));
    apLenR[0] = Math.max(16, Math.min(AP_BUF_SIZE - 1, (int) (sr * 0.0053)));
    apLenR[1] = Math.max(16, Math.min(AP_BUF_SIZE - 1, (int) (sr * 0.0091)));
    for (int s = 0; s < 2; s++) {
      if (apIdxL[s] < 0 || apIdxL[s] >= apLenL[s]) apIdxL[s] = 0;
      if (apIdxR[s] < 0 || apIdxR[s] >= apLenR[s]) apIdxR[s] = 0;
    }

    for (int i = 0; i < frames; i++) {
      float l, r;
      if (inputChannelCount == 1) {
        float s = isFloat ? inputBuffer.getFloat() : inputBuffer.getShort() / 32768.0f;
        l = s;
        r = s;
      } else {
        l = isFloat ? inputBuffer.getFloat() : inputBuffer.getShort() / 32768.0f;
        r = isFloat ? inputBuffer.getFloat() : inputBuffer.getShort() / 32768.0f;
      }
      if (!Float.isFinite(l)) l = 0f;
      if (!Float.isFinite(r)) r = 0f;

      float hpL = l - revHpPrevL;
      revHpPrevL += 0.06f * hpL;
      float hpR = r - revHpPrevR;
      revHpPrevR += 0.06f * hpR;

      int wIdx = delayWriteIdx;
      delayL[wIdx] = hpL;
      delayR[wIdx] = hpR;

      if (fxMode == FX_8D) {
        float theta = (float) panPhase;
        panPhase += phaseInc;
        if (panPhase >= 2.0 * Math.PI) panPhase -= 2.0 * Math.PI;

        float azSin = (float) Math.sin(theta);
        float azCos = (float) Math.cos(theta);

        float mid = (l + r) * 0.5f;
        float side = (l - r) * 0.5f;
        float wideL = mid + side * 1.40f;
        float wideR = mid - side * 1.40f;

        int iw = itdWriteIdx;
        itdBufL[iw] = wideL;
        itdBufR[iw] = wideR;

        float itdMax = (float) (sr * 0.00045);
        float itdL = azSin > 0f ? azSin * itdMax : 0f;
        float itdR = azSin < 0f ? (-azSin) * itdMax : 0f;
        float earL = mkReadFracDelay(itdBufL, iw, itdL);
        float earR = mkReadFracDelay(itdBufR, iw, itdR);
        itdWriteIdx = (iw + 1) & ITD_BUF_MASK;

        double angle = (azSin + 1.0) * (Math.PI * 0.25);
        float gL = 0.42f + 0.64f * (float) Math.cos(angle);
        float gR = 0.42f + 0.64f * (float) Math.sin(angle);

        float alphaL = 0.97f - 0.29f * Math.max(0f, azSin);
        float alphaR = 0.97f - 0.29f * Math.max(0f, -azSin);
        headShadowL += alphaL * (earL - headShadowL);
        headShadowR += alphaR * (earR - headShadowR);

        float dryL = headShadowL * gL * 0.92f;
        float dryR = headShadowR * gR * 0.92f;

        int e1L = (wIdx - er1L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e1R = (wIdx - er1R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e2L = (wIdx - er2L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e2R = (wIdx - er2R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e3L = (wIdx - er3L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e3R = (wIdx - er3R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;

        float dL = delayL[e1L];
        for (int s = 0; s < 2; s++) {
          int ai = apIdxL[s];
          float bufOut = apBufL[s][ai];
          float apIn = dL + 0.52f * bufOut;
          apBufL[s][ai] = mkClamp(apIn);
          dL = bufOut - 0.52f * apIn;
          int nextAi = ai + 1;
          apIdxL[s] = nextAi >= apLenL[s] ? 0 : nextAi;
        }
        float dR = delayR[e1R];
        for (int s = 0; s < 2; s++) {
          int ai = apIdxR[s];
          float bufOut = apBufR[s][ai];
          float apIn = dR + 0.52f * bufOut;
          apBufR[s][ai] = mkClamp(apIn);
          dR = bufOut - 0.52f * apIn;
          int nextAi = ai + 1;
          apIdxR[s] = nextAi >= apLenR[s] ? 0 : nextAi;
        }

        float erL = 0.50f * dL - 0.36f * delayR[e2L] + 0.24f * delayL[e3L];
        float erR = 0.50f * dR + 0.36f * delayL[e2R] - 0.24f * delayR[e3R];

        float f0 = fdnBuf[0][fdnIdx[0]];
        float f1 = fdnBuf[1][fdnIdx[1]];
        float f2 = fdnBuf[2][fdnIdx[2]];
        float f3 = fdnBuf[3][fdnIdx[3]];
        fdnLp[0] += 0.74f * (f0 - fdnLp[0]); f0 = fdnLp[0];
        fdnLp[1] += 0.74f * (f1 - fdnLp[1]); f1 = fdnLp[1];
        fdnLp[2] += 0.74f * (f2 - fdnLp[2]); f2 = fdnLp[2];
        fdnLp[3] += 0.74f * (f3 - fdnLp[3]); f3 = fdnLp[3];

        float hGain = 0.425f;
        fdnBuf[0][fdnIdx[0]] = mkClamp((f0 + f1 + f2 + f3) * hGain + dL * 0.58f);
        fdnBuf[1][fdnIdx[1]] = mkClamp((f0 - f1 + f2 - f3) * hGain + dR * 0.58f);
        fdnBuf[2][fdnIdx[2]] = mkClamp((f0 + f1 - f2 - f3) * hGain - dL * 0.58f);
        fdnBuf[3][fdnIdx[3]] = mkClamp((f0 - f1 - f2 + f3) * hGain + dR * 0.58f);
        for (int k = 0; k < 4; k++) {
          int nextIdx = fdnIdx[k] + 1;
          fdnIdx[k] = nextIdx >= fdnLen[k] ? 0 : nextIdx;
        }

        float tailL = 0.45f * (f0 - f2) + 0.26f * (f1 + f3);
        float tailR = 0.45f * (f1 + f3) - 0.26f * (f0 - f2);
        float backAmt = Math.max(0f, -azCos);
        float wetScale = 0.55f + 0.45f * backAmt;
        float wetL = (erL * 0.28f + tailL * 0.52f) * wetScale;
        float wetR = (erR * 0.28f + tailR * 0.52f) * wetScale;

        crispAir.processSample(dryL + wetL, dryR + wetR);
        float inLimL = crispAir.procL * 0.95f;
        float inLimR = crispAir.procR * 0.95f;
        float peak = Math.max(Math.abs(inLimL), Math.abs(inLimR));
        float targetGain = peak > 0.90f ? 0.90f / peak : 1.0f;
        laGain += (targetGain < laGain ? 0.18f : 0.0025f) * (targetGain - laGain);
        float dl = laBufL[laIdx];
        float dr = laBufR[laIdx];
        laBufL[laIdx] = inLimL;
        laBufR[laIdx] = inLimR;
        laIdx = (laIdx + 1) & LA_MASK;
        l = mkClamp(dl * laGain);
        r = mkClamp(dr * laGain);
      } else if (fxMode == FX_3D) {
        float mid = (l + r) * 0.5f;
        float side = (l - r) * 0.5f;
        int rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        float airL = 0.10f * delayR[rIdx1] + 0.06f * delayL[rIdx2];
        float airR = 0.10f * delayL[rIdx1] + 0.06f * delayR[rIdx2];
        l = mid * 0.96f + side * 1.75f + airL;
        r = mid * 0.96f - side * 1.75f + airR;
        crispAir.processSample(l, r);
        l = mkSoftLimit(crispAir.procL * 0.88f);
        r = mkSoftLimit(crispAir.procR * 0.88f);
      } else if (fxMode == FX_STEREO) {
        int e1L = (wIdx - er1L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e1R = (wIdx - er1R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e2L = (wIdx - er2L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e2R = (wIdx - er2R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e3L = (wIdx - er3L + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int e3R = (wIdx - er3R + REVERB_BUF_SIZE) & REVERB_BUF_MASK;

        float dL = delayL[e1L];
        for (int s = 0; s < 2; s++) {
          int ai = apIdxL[s];
          float bufOut = apBufL[s][ai];
          float apIn = dL + 0.52f * bufOut;
          apBufL[s][ai] = mkClamp(apIn);
          dL = bufOut - 0.52f * apIn;
          int nextAi = ai + 1;
          apIdxL[s] = nextAi >= apLenL[s] ? 0 : nextAi;
        }
        float dR = delayR[e1R];
        for (int s = 0; s < 2; s++) {
          int ai = apIdxR[s];
          float bufOut = apBufR[s][ai];
          float apIn = dR + 0.52f * bufOut;
          apBufR[s][ai] = mkClamp(apIn);
          dR = bufOut - 0.52f * apIn;
          int nextAi = ai + 1;
          apIdxR[s] = nextAi >= apLenR[s] ? 0 : nextAi;
        }

        float erL = 0.50f * dL - 0.36f * delayR[e2L] + 0.24f * delayL[e3L];
        float erR = 0.50f * dR + 0.36f * delayL[e2R] - 0.24f * delayR[e3R];

        float f0 = fdnBuf[0][fdnIdx[0]];
        float f1 = fdnBuf[1][fdnIdx[1]];
        float f2 = fdnBuf[2][fdnIdx[2]];
        float f3 = fdnBuf[3][fdnIdx[3]];
        fdnLp[0] += 0.74f * (f0 - fdnLp[0]); f0 = fdnLp[0];
        fdnLp[1] += 0.74f * (f1 - fdnLp[1]); f1 = fdnLp[1];
        fdnLp[2] += 0.74f * (f2 - fdnLp[2]); f2 = fdnLp[2];
        fdnLp[3] += 0.74f * (f3 - fdnLp[3]); f3 = fdnLp[3];

        float hGain = 0.425f;
        fdnBuf[0][fdnIdx[0]] = mkClamp((f0 + f1 + f2 + f3) * hGain + dL * 0.58f);
        fdnBuf[1][fdnIdx[1]] = mkClamp((f0 - f1 + f2 - f3) * hGain + dR * 0.58f);
        fdnBuf[2][fdnIdx[2]] = mkClamp((f0 + f1 - f2 - f3) * hGain - dL * 0.58f);
        fdnBuf[3][fdnIdx[3]] = mkClamp((f0 - f1 - f2 + f3) * hGain + dR * 0.58f);
        for (int k = 0; k < 4; k++) {
          int nextIdx = fdnIdx[k] + 1;
          fdnIdx[k] = nextIdx >= fdnLen[k] ? 0 : nextIdx;
        }

        float tailL = 0.45f * (f0 - f2) + 0.26f * (f1 + f3);
        float tailR = 0.45f * (f1 + f3) - 0.26f * (f0 - f2);

        float mid = (l + r) * 0.5f;
        float side = (l - r) * 0.5f;
        float dryL = mid + side * 1.50f;
        float dryR = mid - side * 1.50f;

        float wetL = erL * 0.42f + tailL * 0.80f;
        float wetR = erR * 0.42f + tailR * 0.80f;

        crispAir.processSample(dryL + wetL, dryR + wetR);
        l = mkUnityLimit(crispAir.procL * 0.96f);
        r = mkUnityLimit(crispAir.procR * 0.96f);
      } else if (fxMode == FX_BASS) {
        bassShelf.processSample(l * 0.76f, r * 0.76f);
        l = mkClamp(bassShelf.procL);
        r = mkClamp(bassShelf.procR);
      } else if (fxMode == FX_VOCAL) {
        vocalPeak.processSample(l * 0.85f, r * 0.85f);
        l = mkClamp(vocalPeak.procL);
        r = mkClamp(vocalPeak.procR);
      } else if (fxMode == FX_LIVE) {
        int rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        int rIdx3 = (wIdx - d3 + REVERB_BUF_SIZE) & REVERB_BUF_MASK;
        float wetL = 0.22f * delayL[rIdx1] + 0.16f * delayR[rIdx2] + 0.11f * delayL[rIdx3];
        float wetR = 0.22f * delayR[rIdx1] + 0.16f * delayL[rIdx2] + 0.11f * delayR[rIdx3];
        float mid = (l + r) * 0.5f;
        float side = (l - r) * 0.5f;
        l = mkSoftLimit((mid * 0.88f + side * 1.35f) + wetL);
        r = mkSoftLimit((mid * 0.88f - side * 1.35f) + wetR);
      }

      delayWriteIdx = (wIdx + 1) & REVERB_BUF_MASK;
      if (isFloat) {
        out.putFloat(l);
        out.putFloat(r);
      } else {
        int sL = Math.max(-32768, Math.min(32767, (int) (l * 32767.0f)));
        int sR = Math.max(-32768, Math.min(32767, (int) (r * 32767.0f)));
        out.putShort((short) sL);
        out.putShort((short) sR);
      }
    }

    out.flip();
  }
}
`;

fs.writeFileSync(processorPath, processorJava, 'utf8');
console.log('[patch-android-audio-fx] Wrote MoeKoeAudioProcessor.java');

// 2. Patch MusicManager.java
const managerPath = path.join(rntpJava, 'service', 'MusicManager.java');
let managerJava = fs.readFileSync(managerPath, 'utf8');
if (!managerJava.includes('MoeKoeAudioProcessor')) {
  managerJava = mustReplace(
    managerJava,
    'DefaultRenderersFactory renderersFactory = new DefaultRenderersFactory(service);',
    `DefaultRenderersFactory renderersFactory = new DefaultRenderersFactory(service) {
            @Override
            protected androidx.media3.exoplayer.audio.AudioSink buildAudioSink(
                    android.content.Context context,
                    boolean enableFloatOutput,
                    boolean enableAudioTrackPlaybackParams) {
                return new androidx.media3.exoplayer.audio.DefaultAudioSink.Builder(context)
                        .setEnableFloatOutput(enableFloatOutput)
                        .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams)
                        .setAudioProcessors(new androidx.media3.common.audio.AudioProcessor[]{
                                new com.guichaguri.trackplayer.audio.MoeKoeAudioProcessor()
                        })
                        .build();
            }
        };`,
    'MusicManager.java DefaultRenderersFactory'
  );
  fs.writeFileSync(managerPath, managerJava, 'utf8');
  console.log('[patch-android-audio-fx] Patched MusicManager.java');
}

// 3. Patch MusicModule.java to expose setAudioEffectMode
const modulePath = path.join(rntpJava, 'module', 'MusicModule.java');
let moduleJava = fs.readFileSync(modulePath, 'utf8');
if (!moduleJava.includes('setAudioEffectMode')) {
  moduleJava = mustReplace(
    moduleJava,
    '@ReactMethod\n    public void setupPlayer(',
    `@ReactMethod
    public void setAudioEffectMode(String mode, final Promise callback) {
        com.guichaguri.trackplayer.audio.MoeKoeAudioProcessor.setEffectMode(mode);
        if (callback != null) callback.resolve(null);
    }

    @ReactMethod
    public void setupPlayer(`,
    'MusicModule.java setAudioEffectMode'
  );
  fs.writeFileSync(modulePath, moduleJava, 'utf8');
  console.log('[patch-android-audio-fx] Patched MusicModule.java');
}
