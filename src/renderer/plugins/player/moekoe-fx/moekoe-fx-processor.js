const FX_OFF = 0
const FX_8D = 1
const FX_3D = 2
const FX_STEREO = 3
const FX_BASS = 4
const FX_VOCAL = 5
const FX_LIVE = 6

const REVERB_BUF_SIZE = 16384
const REVERB_BUF_MASK = REVERB_BUF_SIZE - 1
const ITD_BUF_SIZE = 128
const ITD_BUF_MASK = ITD_BUF_SIZE - 1
const FDN_BUF_SIZE = 8192
const AP_BUF_SIZE = 1024

class Biquad {
  constructor() {
    this.b0 = 1
    this.b1 = 0
    this.b2 = 0
    this.a1 = 0
    this.a2 = 0
    this.x1L = 0
    this.x2L = 0
    this.y1L = 0
    this.y2L = 0
    this.x1R = 0
    this.x2R = 0
    this.y1R = 0
    this.y2R = 0
    this.procL = 0
    this.procR = 0
  }

  resetState() {
    this.x1L = 0
    this.x2L = 0
    this.y1L = 0
    this.y2L = 0
    this.x1R = 0
    this.x2R = 0
    this.y1R = 0
    this.y2R = 0
  }

  setupLowShelf(sampleRate, freq, gainDb) {
    const a = Math.pow(10, gainDb / 40)
    const w0 = (2 * Math.PI * freq) / sampleRate
    const cosw0 = Math.cos(w0)
    const sinw0 = Math.sin(w0)
    const alpha = (sinw0 / 2) * Math.SQRT2
    const sqrtA2Alpha = 2 * Math.sqrt(a) * alpha
    const a0 = a + 1 + (a - 1) * cosw0 + sqrtA2Alpha
    this.b0 = (a * (a + 1 - (a - 1) * cosw0 + sqrtA2Alpha)) / a0
    this.b1 = (2 * a * (a - 1 - (a + 1) * cosw0)) / a0
    this.b2 = (a * (a + 1 - (a - 1) * cosw0 - sqrtA2Alpha)) / a0
    this.a1 = (-2 * (a - 1 + (a + 1) * cosw0)) / a0
    this.a2 = (a + 1 + (a - 1) * cosw0 - sqrtA2Alpha) / a0
  }

  setupHighShelf(sampleRate, freq, gainDb) {
    const a = Math.pow(10, gainDb / 40)
    const w0 = (2 * Math.PI * freq) / sampleRate
    const cosw0 = Math.cos(w0)
    const sinw0 = Math.sin(w0)
    const alpha = (sinw0 / 2) * Math.SQRT2
    const sqrtA2Alpha = 2 * Math.sqrt(a) * alpha
    const a0 = a + 1 - (a - 1) * cosw0 + sqrtA2Alpha
    this.b0 = (a * (a + 1 + (a - 1) * cosw0 + sqrtA2Alpha)) / a0
    this.b1 = (-2 * a * (a - 1 + (a + 1) * cosw0)) / a0
    this.b2 = (a * (a + 1 + (a - 1) * cosw0 - sqrtA2Alpha)) / a0
    this.a1 = (2 * (a - 1 - (a + 1) * cosw0)) / a0
    this.a2 = (a + 1 - (a - 1) * cosw0 - sqrtA2Alpha) / a0
  }

  setupPeaking(sampleRate, freq, q, gainDb) {
    const a = Math.pow(10, gainDb / 40)
    const w0 = (2 * Math.PI * freq) / sampleRate
    const cosw0 = Math.cos(w0)
    const sinw0 = Math.sin(w0)
    const alpha = sinw0 / (2 * q)
    const a0 = 1 + alpha / a
    this.b0 = (1 + alpha * a) / a0
    this.b1 = (-2 * cosw0) / a0
    this.b2 = (1 - alpha * a) / a0
    this.a1 = (-2 * cosw0) / a0
    this.a2 = (1 - alpha / a) / a0
  }

  processSample(rawL, rawR) {
    const inL = Number.isFinite(rawL) ? rawL : 0
    let outL = this.b0 * inL + this.b1 * this.x1L + this.b2 * this.x2L - this.a1 * this.y1L - this.a2 * this.y2L
    if (!Number.isFinite(outL)) {
      this.resetState()
      outL = inL
    } else {
      this.x2L = this.x1L
      this.x1L = inL
      this.y2L = this.y1L
      this.y1L = outL
    }
    this.procL = outL

    const inR = Number.isFinite(rawR) ? rawR : 0
    let outR = this.b0 * inR + this.b1 * this.x1R + this.b2 * this.x2R - this.a1 * this.y1R - this.a2 * this.y2R
    if (!Number.isFinite(outR)) {
      this.resetState()
      outR = inR
    } else {
      this.x2R = this.x1R
      this.x1R = inR
      this.y2R = this.y1R
      this.y1R = outR
    }
    this.procR = outR
  }
}

function mkClamp(v) {
  if (!Number.isFinite(v)) return 0
  if (v > 0.99) return 0.99
  if (v < -0.99) return -0.99
  return v
}

function mkSoftLimit(v) {
  if (!Number.isFinite(v)) return 0
  return Math.tanh(v * 0.9)
}

function mkUnityLimit(v) {
  if (!Number.isFinite(v)) return 0
  const a = Math.abs(v)
  if (a <= 0.78) return v
  const excess = a - 0.78
  const limited = 0.78 + 0.2 * Math.tanh(excess / 0.2)
  return v < 0 ? -limited : limited
}

function mkReadFracDelay(buf, writeIdx, delaySamplesRaw) {
  let delaySamples = delaySamplesRaw
  if (delaySamples < 0) delaySamples = 0
  const maxDelay = ITD_BUF_SIZE - 2
  if (delaySamples > maxDelay) delaySamples = maxDelay
  const d0 = delaySamples | 0
  const frac = delaySamples - d0
  const idx0 = (writeIdx - d0 + ITD_BUF_SIZE) & ITD_BUF_MASK
  const idx1 = (writeIdx - d0 - 1 + ITD_BUF_SIZE) & ITD_BUF_MASK
  return buf[idx0] * (1 - frac) + buf[idx1] * frac
}

class MoeKoeAudioFxProcessor extends globalThis.AudioWorkletProcessor {
  static get parameterDescriptors() {
    return [
      {
        name: 'fxMode',
        defaultValue: FX_OFF,
        minValue: FX_OFF,
        maxValue: FX_LIVE,
        automationRate: 'k-rate',
      },
    ]
  }

  constructor() {
    super()
    this.sr = globalThis.sampleRate > 0 ? globalThis.sampleRate : 44100

    this.delayL = new Float32Array(REVERB_BUF_SIZE)
    this.delayR = new Float32Array(REVERB_BUF_SIZE)
    this.delayWriteIdx = 0

    this.itdBufL = new Float32Array(ITD_BUF_SIZE)
    this.itdBufR = new Float32Array(ITD_BUF_SIZE)
    this.itdWriteIdx = 0

    this.fdnBuf = [
      new Float32Array(FDN_BUF_SIZE),
      new Float32Array(FDN_BUF_SIZE),
      new Float32Array(FDN_BUF_SIZE),
      new Float32Array(FDN_BUF_SIZE),
    ]
    this.fdnIdx = new Int32Array(4)
    this.fdnLp = new Float32Array(4)

    this.apBufL = [new Float32Array(AP_BUF_SIZE), new Float32Array(AP_BUF_SIZE)]
    this.apBufR = [new Float32Array(AP_BUF_SIZE), new Float32Array(AP_BUF_SIZE)]
    this.apIdxL = new Int32Array(2)
    this.apIdxR = new Int32Array(2)

    this.fdnLen = new Int32Array([
      Math.max(64, Math.min(FDN_BUF_SIZE - 1, (this.sr * 0.0313) | 0)),
      Math.max(64, Math.min(FDN_BUF_SIZE - 1, (this.sr * 0.0379) | 0)),
      Math.max(64, Math.min(FDN_BUF_SIZE - 1, (this.sr * 0.0467) | 0)),
      Math.max(64, Math.min(FDN_BUF_SIZE - 1, (this.sr * 0.0571) | 0)),
    ])
    this.apLenL = new Int32Array([
      Math.max(16, Math.min(AP_BUF_SIZE - 1, (this.sr * 0.0047) | 0)),
      Math.max(16, Math.min(AP_BUF_SIZE - 1, (this.sr * 0.0083) | 0)),
    ])
    this.apLenR = new Int32Array([
      Math.max(16, Math.min(AP_BUF_SIZE - 1, (this.sr * 0.0053) | 0)),
      Math.max(16, Math.min(AP_BUF_SIZE - 1, (this.sr * 0.0091) | 0)),
    ])

    this.panPhase = 0
    this.headShadowL = 0
    this.headShadowR = 0
    this.revHpPrevL = 0
    this.revHpPrevR = 0
    this.lastFxMode = FX_OFF

    this.bassShelf = new Biquad()
    this.vocalPeak = new Biquad()
    this.crispAir = new Biquad()
    this.bassShelf.setupLowShelf(this.sr, 135, 7.0)
    this.vocalPeak.setupPeaking(this.sr, 2400, 0.9, 5.5)
    this.crispAir.setupHighShelf(this.sr, 6000, 3.0)
  }

  resetDspState() {
    this.delayL.fill(0)
    this.delayR.fill(0)
    this.delayWriteIdx = 0
    this.itdBufL.fill(0)
    this.itdBufR.fill(0)
    this.itdWriteIdx = 0
    for (let k = 0; k < 4; k++) {
      this.fdnBuf[k].fill(0)
      this.fdnIdx[k] = 0
      this.fdnLp[k] = 0
    }
    for (let s = 0; s < 2; s++) {
      this.apBufL[s].fill(0)
      this.apBufR[s].fill(0)
      this.apIdxL[s] = 0
      this.apIdxR[s] = 0
    }
    this.panPhase = 0
    this.headShadowL = 0
    this.headShadowR = 0
    this.revHpPrevL = 0
    this.revHpPrevR = 0
    this.bassShelf.resetState()
    this.vocalPeak.resetState()
    this.crispAir.resetState()
  }

  process(inputs, outputs, parameters) {
    const input = inputs[0]
    const output = outputs[0]
    if (!output || output.length === 0) return true

    const outL = output[0]
    const outR = output[1] ?? output[0]
    const frames = outL.length

    if (!input || input.length === 0) {
      outL.fill(0)
      if (output[1]) output[1].fill(0)
      return true
    }

    const inL = input[0]
    const inR = input[1] ?? input[0]
    const fxMode = Math.round(parameters.fxMode[0] ?? FX_OFF)

    if (fxMode !== this.lastFxMode) {
      this.resetDspState()
      this.lastFxMode = fxMode
    }

    if (fxMode === FX_OFF) {
      outL.set(inL)
      if (output[1]) outR.set(inR)
      return true
    }

    const sr = this.sr
    const phaseInc = (2 * Math.PI) / 9 / sr
    const maxItdSamples = sr * 0.0006
    const d1 = Math.min((sr * 0.023) | 0, REVERB_BUF_SIZE - 1)
    const d2 = Math.min((sr * 0.053) | 0, REVERB_BUF_SIZE - 1)
    const d3 = Math.min((sr * 0.097) | 0, REVERB_BUF_SIZE - 1)

    const er1L = Math.min((sr * 0.0268) | 0, REVERB_BUF_SIZE - 1)
    const er1R = Math.min((sr * 0.0281) | 0, REVERB_BUF_SIZE - 1)
    const er2L = Math.min((sr * 0.0399) | 0, REVERB_BUF_SIZE - 1)
    const er2R = Math.min((sr * 0.0417) | 0, REVERB_BUF_SIZE - 1)
    const er3L = Math.min((sr * 0.0563) | 0, REVERB_BUF_SIZE - 1)
    const er3R = Math.min((sr * 0.0591) | 0, REVERB_BUF_SIZE - 1)

    for (let i = 0; i < frames; i++) {
      let l = Number.isFinite(inL[i]) ? inL[i] : 0
      let r = Number.isFinite(inR[i]) ? inR[i] : 0

      // 1-pole high-pass (~450Hz) for reverb buffer so spatial reflections stay airy, never muddy
      const hpL = l - this.revHpPrevL
      this.revHpPrevL += 0.06 * hpL
      const hpR = r - this.revHpPrevR
      this.revHpPrevR += 0.06 * hpR

      const wIdx = this.delayWriteIdx
      this.delayL[wIdx] = hpL
      this.delayR[wIdx] = hpR

      if (fxMode === FX_8D) {
        const theta = this.panPhase
        this.panPhase += phaseInc
        if (this.panPhase >= 2 * Math.PI) this.panPhase -= 2 * Math.PI

        const azSin = Math.sin(theta)
        const azCos = Math.cos(theta)

        const mid = (l + r) * 0.7071
        const side = (l - r) * 0.7071
        const srcL = mid + side * 0.55
        const srcR = mid - side * 0.55

        const iw = this.itdWriteIdx
        this.itdBufL[iw] = srcL
        this.itdBufR[iw] = srcR

        const itdL = azSin > 0 ? azSin * maxItdSamples : 0
        const itdR = azSin < 0 ? -azSin * maxItdSamples : 0
        const earL = mkReadFracDelay(this.itdBufL, iw, itdL)
        const earR = mkReadFracDelay(this.itdBufR, iw, itdR)
        this.itdWriteIdx = (iw + 1) & ITD_BUF_MASK

        const angle = (azSin + 1) * (Math.PI * 0.25)
        const gL = 0.26 + 0.86 * Math.cos(angle)
        const gR = 0.26 + 0.86 * Math.sin(angle)

        const alphaL = 0.96 - 0.46 * Math.max(0, azSin)
        const alphaR = 0.96 - 0.46 * Math.max(0, -azSin)
        this.headShadowL += alphaL * (earL - this.headShadowL)
        this.headShadowR += alphaR * (earR - this.headShadowR)

        const backAmt = Math.max(0, -azCos)
        const rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const revGain = 0.11 + 0.09 * backAmt
        const wetL = revGain * (0.6 * this.delayR[rIdx1] + 0.4 * this.delayL[rIdx2])
        const wetR = revGain * (0.6 * this.delayL[rIdx1] + 0.4 * this.delayR[rIdx2])

        l = this.headShadowL * gL * 0.9 + wetL
        r = this.headShadowR * gR * 0.9 + wetR
        this.crispAir.processSample(l, r)
        l = mkSoftLimit(this.crispAir.procL)
        r = mkSoftLimit(this.crispAir.procR)
      } else if (fxMode === FX_3D) {
        const mid = (l + r) * 0.5
        const side = (l - r) * 0.5
        const rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const airL = 0.1 * this.delayR[rIdx1] + 0.06 * this.delayL[rIdx2]
        const airR = 0.1 * this.delayL[rIdx1] + 0.06 * this.delayR[rIdx2]
        l = mid * 0.96 + side * 1.75 + airL
        r = mid * 0.96 - side * 1.75 + airR
        this.crispAir.processSample(l, r)
        l = mkSoftLimit(this.crispAir.procL * 0.88)
        r = mkSoftLimit(this.crispAir.procR * 0.88)
      } else if (fxMode === FX_STEREO) {
        const e1L = (wIdx - er1L + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const e1R = (wIdx - er1R + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const e2L = (wIdx - er2L + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const e2R = (wIdx - er2R + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const e3L = (wIdx - er3L + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const e3R = (wIdx - er3R + REVERB_BUF_SIZE) & REVERB_BUF_MASK

        let dL = this.delayL[e1L]
        for (let s = 0; s < 2; s++) {
          const ai = this.apIdxL[s]
          const bufOut = this.apBufL[s][ai]
          const apIn = dL + 0.52 * bufOut
          this.apBufL[s][ai] = mkClamp(apIn)
          dL = bufOut - 0.52 * apIn
          const nextAi = ai + 1
          this.apIdxL[s] = nextAi >= this.apLenL[s] ? 0 : nextAi
        }
        let dR = this.delayR[e1R]
        for (let s = 0; s < 2; s++) {
          const ai = this.apIdxR[s]
          const bufOut = this.apBufR[s][ai]
          const apIn = dR + 0.52 * bufOut
          this.apBufR[s][ai] = mkClamp(apIn)
          dR = bufOut - 0.52 * apIn
          const nextAi = ai + 1
          this.apIdxR[s] = nextAi >= this.apLenR[s] ? 0 : nextAi
        }

        const erL = 0.5 * dL - 0.36 * this.delayR[e2L] + 0.24 * this.delayL[e3L]
        const erR = 0.5 * dR + 0.36 * this.delayL[e2R] - 0.24 * this.delayR[e3R]

        let f0 = this.fdnBuf[0][this.fdnIdx[0]]
        let f1 = this.fdnBuf[1][this.fdnIdx[1]]
        let f2 = this.fdnBuf[2][this.fdnIdx[2]]
        let f3 = this.fdnBuf[3][this.fdnIdx[3]]
        this.fdnLp[0] += 0.74 * (f0 - this.fdnLp[0]); f0 = this.fdnLp[0]
        this.fdnLp[1] += 0.74 * (f1 - this.fdnLp[1]); f1 = this.fdnLp[1]
        this.fdnLp[2] += 0.74 * (f2 - this.fdnLp[2]); f2 = this.fdnLp[2]
        this.fdnLp[3] += 0.74 * (f3 - this.fdnLp[3]); f3 = this.fdnLp[3]

        const hGain = 0.425
        const t0 = (f0 + f1 + f2 + f3) * hGain
        const t1 = (f0 - f1 + f2 - f3) * hGain
        const t2 = (f0 + f1 - f2 - f3) * hGain
        const t3 = (f0 - f1 - f2 + f3) * hGain

        this.fdnBuf[0][this.fdnIdx[0]] = mkClamp(t0 + dL * 0.58)
        this.fdnBuf[1][this.fdnIdx[1]] = mkClamp(t1 + dR * 0.58)
        this.fdnBuf[2][this.fdnIdx[2]] = mkClamp(t2 - dL * 0.58)
        this.fdnBuf[3][this.fdnIdx[3]] = mkClamp(t3 + dR * 0.58)
        for (let k = 0; k < 4; k++) {
          const nextIdx = this.fdnIdx[k] + 1
          this.fdnIdx[k] = nextIdx >= this.fdnLen[k] ? 0 : nextIdx
        }

        const tailL = 0.45 * (f0 - f2) + 0.26 * (f1 + f3)
        const tailR = 0.45 * (f1 + f3) - 0.26 * (f0 - f2)

        const mid = (l + r) * 0.5
        const side = (l - r) * 0.5
        const dryL = mid + side * 1.5
        const dryR = mid - side * 1.5

        const wetL = erL * 0.42 + tailL * 0.8
        const wetR = erR * 0.42 + tailR * 0.8

        this.crispAir.processSample(dryL + wetL, dryR + wetR)
        l = mkUnityLimit(this.crispAir.procL * 0.96)
        r = mkUnityLimit(this.crispAir.procR * 0.96)
      } else if (fxMode === FX_BASS) {
        this.bassShelf.processSample(l * 0.76, r * 0.76)
        l = mkClamp(this.bassShelf.procL)
        r = mkClamp(this.bassShelf.procR)
      } else if (fxMode === FX_VOCAL) {
        this.vocalPeak.processSample(l * 0.85, r * 0.85)
        l = mkClamp(this.vocalPeak.procL)
        r = mkClamp(this.vocalPeak.procR)
      } else if (fxMode === FX_LIVE) {
        const rIdx1 = (wIdx - d1 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const rIdx2 = (wIdx - d2 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const rIdx3 = (wIdx - d3 + REVERB_BUF_SIZE) & REVERB_BUF_MASK
        const wetL = 0.22 * this.delayL[rIdx1] + 0.16 * this.delayR[rIdx2] + 0.11 * this.delayL[rIdx3]
        const wetR = 0.22 * this.delayR[rIdx1] + 0.16 * this.delayL[rIdx2] + 0.11 * this.delayR[rIdx3]
        const mid = (l + r) * 0.5
        const side = (l - r) * 0.5
        l = mkSoftLimit(mid * 0.88 + side * 1.35 + wetL)
        r = mkSoftLimit(mid * 0.88 - side * 1.35 + wetR)
      }

      this.delayWriteIdx = (wIdx + 1) & REVERB_BUF_MASK
      outL[i] = l
      if (output[1]) outR[i] = r
    }

    return true
  }
}

globalThis.registerProcessor('moekoe-fx-processor', MoeKoeAudioFxProcessor)
