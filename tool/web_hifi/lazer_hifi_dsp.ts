// Web HiFi DSP core for Lazer.
//
// This is a faithful float32 port of the stages in
// native/lazer-audio/src/dsp_chain.cpp: biquad EQ sections, preamp, stereo
// crossfeed, and the look-ahead-free peak limiter. It is compiled to
// web/lazer_hifi_dsp.wasm by build.mjs and loaded by the AudioWorklet.
//
// The exported surface is deliberately small: one stereo interleaved work
// buffer, configuration setters, and dspProcess(frames).

const MAX_BANDS: i32 = 32;
const MAX_STAGES: i32 = 8;
const MAX_DELAY: i32 = 8192;
const WORK_FRAMES: i32 = 4096;

const PI: f64 = 3.14159265358979323846;

let sampleRate: f64 = 48000.0;

// ---- EQ sections ----------------------------------------------------------
let bandCount: i32 = 0;
const bandActive = new Int32Array(MAX_BANDS);
const bandB0 = new Float64Array(MAX_BANDS);
const bandB1 = new Float64Array(MAX_BANDS);
const bandB2 = new Float64Array(MAX_BANDS);
const bandA1 = new Float64Array(MAX_BANDS);
const bandA2 = new Float64Array(MAX_BANDS);
// Two transposed direct-form II states (z1, z2) per channel (L/R).
const bandZ1L = new Float64Array(MAX_BANDS);
const bandZ2L = new Float64Array(MAX_BANDS);
const bandZ1R = new Float64Array(MAX_BANDS);
const bandZ2R = new Float64Array(MAX_BANDS);

let preampLinear: f64 = 1.0;

// ---- Limiter --------------------------------------------------------------
let limiterEnabled: bool = false;
let limiterThresholdLinear: f64 = 1.0;
let limiterReleaseCoefficient: f64 = 0.0;
let limiterEnvelope: f64 = 1.0;

// ---- Crossfeed ------------------------------------------------------------
let crossfeedActive: bool = false;
let crossfeedDelayLeft = new Float32Array(MAX_DELAY);
let crossfeedDelayRight = new Float32Array(MAX_DELAY);
let crossfeedDelaySize: i32 = 0;
let crossfeedIndex: i32 = 0;
let crossfeedDirectGain: f64 = 1.0;
let crossfeedCrossGain: f64 = 0.0;
let crossfeedAlpha: f64 = 0.0;
let crossfeedLowLeft: f64 = 0.0;
let crossfeedLowRight: f64 = 0.0;

// ---- Stage order ----------------------------------------------------------
const stageOrder = new Int32Array(MAX_STAGES);
const stageInput = new Int32Array(MAX_STAGES);
let stageCount: i32 = 5;

// ---- Work buffer ----------------------------------------------------------
const workBuffer = new Float32Array(WORK_FRAMES * 2);
let lastReductionDb: f64 = 0.0;

function clampF(value: f64, low: f64, high: f64): f64 {
  if (value < low) return low;
  if (value > high) return high;
  return value;
}

function clampFrequency(frequency: f64): f64 {
  const nyquist = sampleRate * 0.5;
  return clampF(frequency, 10.0, nyquist - 10.0);
}

export function dspVersion(): i32 {
  return 1;
}

export function dspCapacity(): i32 {
  return WORK_FRAMES * 2;
}

export function dspBufferAddress(): i32 {
  return changetype<i32>(workBuffer.dataStart);
}

export function dspInit(sampleRateHz: f64): void {
  sampleRate = sampleRateHz > 0.0 ? sampleRateHz : 48000.0;
  dspClearBands();
  dspSetPreamp(0.0);
  dspSetLimiter(0, -1.0);
  dspSetCrossfeed(0, 0.0, 0, 0.22, 700.0);
  dspSetStages(5, 0, 1, 2, 3, 4, 0, 0, 0);
  lastReductionDb = 0.0;
}

export function dspClearBands(): void {
  bandCount = 0;
  for (let i = 0; i < MAX_BANDS; i++) {
    bandActive[i] = 0;
    bandB0[i] = 0.0;
    bandB1[i] = 0.0;
    bandB2[i] = 0.0;
    bandA1[i] = 0.0;
    bandA2[i] = 0.0;
    bandZ1L[i] = 0.0;
    bandZ2L[i] = 0.0;
    bandZ1R[i] = 0.0;
    bandZ2R[i] = 0.0;
  }
}

// Adds an EQ section. kind uses LazerAudioEqBandKind: 0 peak, 1 low shelf,
// 2 high shelf, 3 low pass, 4 high pass, 5 notch, 6 all pass.
export function dspSetBand(
  kind: i32, frequencyHz: f64, gainDb: f64, q: f64, enabled: i32,
): i32 {
  if (bandCount >= MAX_BANDS) return -1;
  const index = bandCount;
  bandCount += 1;
  bandActive[index] = enabled != 0 && sampleRate > 0.0 ? 1 : 0;
  bandZ1L[index] = 0.0;
  bandZ2L[index] = 0.0;
  bandZ1R[index] = 0.0;
  bandZ2R[index] = 0.0;
  if (bandActive[index] == 0) return index;

  const frequency = clampFrequency(frequencyHz);
  let qq = q;
  if (qq < 0.1 || qq != qq) qq = 0.1;
  const w0 = 2.0 * PI * frequency / sampleRate;
  const cosine = Math.cos(w0);
  const sine = Math.sin(w0);
  const alpha = sine / (2.0 * qq);
  const gainLinear = Math.pow(10.0, gainDb / 40.0);

  let b0 = 1.0;
  let b1 = 0.0;
  let b2 = 0.0;
  let a0 = 1.0;
  let a1 = 0.0;
  let a2 = 0.0;

  if (kind == 1) {
    // Low shelf (cookbook midpoint slope).
    const shape = 2.0 * Math.sqrt(gainLinear) * alpha;
    b0 = gainLinear * ((gainLinear + 1.0) - (gainLinear - 1.0) * cosine + shape);
    b1 = 2.0 * gainLinear * ((gainLinear - 1.0) - (gainLinear + 1.0) * cosine);
    b2 = gainLinear * ((gainLinear + 1.0) - (gainLinear - 1.0) * cosine - shape);
    a0 = (gainLinear + 1.0) + (gainLinear - 1.0) * cosine + shape;
    a1 = -2.0 * ((gainLinear - 1.0) + (gainLinear + 1.0) * cosine);
    a2 = (gainLinear + 1.0) + (gainLinear - 1.0) * cosine - shape;
  } else if (kind == 2) {
    // High shelf.
    const shape = 2.0 * Math.sqrt(gainLinear) * alpha;
    b0 = gainLinear * ((gainLinear + 1.0) + (gainLinear - 1.0) * cosine + shape);
    b1 = -2.0 * gainLinear * ((gainLinear - 1.0) + (gainLinear + 1.0) * cosine);
    b2 = gainLinear * ((gainLinear + 1.0) + (gainLinear - 1.0) * cosine - shape);
    a0 = (gainLinear + 1.0) - (gainLinear - 1.0) * cosine + shape;
    a1 = 2.0 * ((gainLinear - 1.0) - (gainLinear + 1.0) * cosine);
    a2 = (gainLinear + 1.0) - (gainLinear - 1.0) * cosine - shape;
  } else if (kind == 3) {
    // Low pass.
    b0 = (1.0 - cosine) / 2.0;
    b1 = 1.0 - cosine;
    b2 = (1.0 - cosine) / 2.0;
    a0 = 1.0 + alpha;
    a1 = -2.0 * cosine;
    a2 = 1.0 - alpha;
  } else if (kind == 4) {
    // High pass.
    b0 = (1.0 + cosine) / 2.0;
    b1 = -(1.0 + cosine);
    b2 = (1.0 + cosine) / 2.0;
    a0 = 1.0 + alpha;
    a1 = -2.0 * cosine;
    a2 = 1.0 - alpha;
  } else if (kind == 5) {
    // Notch.
    b0 = 1.0;
    b1 = -2.0 * cosine;
    b2 = 1.0;
    a0 = 1.0 + alpha;
    a1 = -2.0 * cosine;
    a2 = 1.0 - alpha;
  } else if (kind == 6) {
    // All pass.
    b0 = 1.0 - alpha;
    b1 = -2.0 * cosine;
    b2 = 1.0 + alpha;
    a0 = 1.0 + alpha;
    a1 = -2.0 * cosine;
    a2 = 1.0 - alpha;
  } else {
    // Peak (also the default for an unknown kind, matching the native chain).
    const amplitude = Math.pow(10.0, gainDb / 20.0);
    const peakAlpha = sine / 2.0 * Math.sqrt(
      (amplitude + 1.0 / amplitude) * (1.0 / qq - 1.0) + 2.0
    );
    b0 = 1.0 + peakAlpha * amplitude;
    b1 = -2.0 * cosine;
    b2 = 1.0 - peakAlpha * amplitude;
    a0 = 1.0 + peakAlpha / amplitude;
    a1 = -2.0 * cosine;
    a2 = 1.0 - peakAlpha / amplitude;
  }

  bandB0[index] = b0 / a0;
  bandB1[index] = b1 / a0;
  bandB2[index] = b2 / a0;
  bandA1[index] = a1 / a0;
  bandA2[index] = a2 / a0;
  return index;
}

function bandProcess(index: i32, value: f64, right: bool): f64 {
  let z1 = right ? bandZ1R[index] : bandZ1L[index];
  let z2 = right ? bandZ2R[index] : bandZ2L[index];
  const out = bandB0[index] * value + z1;
  z1 = bandB1[index] * value - bandA1[index] * out + z2;
  z2 = bandB2[index] * value - bandA2[index] * out;
  if (right) {
    bandZ1R[index] = z1;
    bandZ2R[index] = z2;
  } else {
    bandZ1L[index] = z1;
    bandZ2L[index] = z2;
  }
  return out;
}

export function dspSetPreamp(preampDb: f64): void {
  preampLinear = Math.pow(10.0, preampDb / 20.0);
}

export function dspSetLimiter(enabled: i32, thresholdDb: f64): void {
  limiterEnabled = enabled != 0 && thresholdDb > -90.0;
  limiterThresholdLinear = Math.pow(10.0, thresholdDb / 20.0);
  const releaseSeconds = 0.12;
  limiterReleaseCoefficient = Math.exp(-1.0 / (releaseSeconds * sampleRate));
  limiterEnvelope = 1.0;
}

export function dspSetCrossfeed(
  enabled: i32, strength: f64, algorithm: i32, delayMs: f64, cutoffHz: f64,
): void {
  crossfeedActive = enabled != 0 && strength > 0.0001 && sampleRate > 0.0;
  if (!crossfeedActive) {
    for (let i = 0; i < MAX_DELAY; i++) {
      crossfeedDelayLeft[i] = 0.0;
      crossfeedDelayRight[i] = 0.0;
    }
    crossfeedDelaySize = 0;
    crossfeedIndex = 0;
    crossfeedLowLeft = 0.0;
    crossfeedLowRight = 0.0;
    return;
  }
  const s = clampF(strength, 0.0, 1.0);
  let dm = delayMs;
  let cutoff = cutoffHz;
  if (algorithm == 1 || algorithm == 2) {
    // Bauer and Bs2b share the midpoint recipe.
    crossfeedDirectGain = 1.0 - 0.12 * s;
    crossfeedCrossGain = 0.24 * s;
    dm = 0.22;
    cutoff = 700.0;
  } else if (algorithm == 3) {
    // Meier.
    crossfeedDirectGain = 1.0 - 0.05 * s;
    crossfeedCrossGain = 0.18 * s;
    dm = 0.35;
    cutoff = 650.0;
  } else {
    // Custom.
    crossfeedDirectGain = 1.0 - 0.08 * s;
    crossfeedCrossGain = 0.38 * s;
  }
  dm = clampF(dm, 0.05, 2.0);
  cutoff = clampF(cutoff, 80.0, 4000.0);
  let ds = i32(Math.round(sampleRate * dm / 1000.0));
  if (ds < 1) ds = 1;
  if (ds > MAX_DELAY) ds = MAX_DELAY;
  crossfeedDelaySize = ds;
  for (let i = 0; i < MAX_DELAY; i++) {
    crossfeedDelayLeft[i] = 0.0;
    crossfeedDelayRight[i] = 0.0;
  }
  crossfeedIndex = 0;
  const dt = 1.0 / sampleRate;
  const rc = 1.0 / (2.0 * PI * cutoff);
  crossfeedAlpha = dt / (rc + dt);
  crossfeedLowLeft = 0.0;
  crossfeedLowRight = 0.0;
}

// Stage ids match LazerAudioDspStage*: 0 preamp, 1 eq, 2 crossfeed, 3 limiter,
// 4 volume (a no-op here because the media element owns its volume).
export function dspSetStages(
  count: i32, s0: i32, s1: i32, s2: i32, s3: i32, s4: i32, s5: i32, s6: i32, s7: i32,
): void {
  if (count <= 0) {
    stageCount = 5;
    stageOrder[0] = 0;
    stageOrder[1] = 1;
    stageOrder[2] = 2;
    stageOrder[3] = 3;
    stageOrder[4] = 4;
    return;
  }
  let n = count;
  if (n > MAX_STAGES) n = MAX_STAGES;
  const raw = stageInput;
  raw[0] = s0;
  raw[1] = s1;
  raw[2] = s2;
  raw[3] = s3;
  raw[4] = s4;
  raw[5] = s5;
  raw[6] = s6;
  raw[7] = s7;
  let out = 0;
  for (let i = 0; i < n; i++) {
    const v = raw[i];
    if (v < 0 || v > 4) continue;
    stageOrder[out] = v;
    out += 1;
  }
  stageCount = out;
}

function limiterProcess(frames: i32): f64 {
  if (!limiterEnabled) return 0.0;
  const floorThreshold = Math.max(limiterThresholdLinear, 1e-6);
  let blockReduction = 1.0;
  for (let f = 0; f < frames; f++) {
    const offset = f * 2;
    let peak = Math.abs(<f64>workBuffer[offset]);
    const rightPeak = Math.abs(<f64>workBuffer[offset + 1]);
    if (rightPeak > peak) peak = rightPeak;
    const desired = peak > floorThreshold ? floorThreshold / peak : 1.0;
    if (desired < limiterEnvelope) {
      limiterEnvelope = desired;
    } else {
      limiterEnvelope = limiterReleaseCoefficient * limiterEnvelope +
        (1.0 - limiterReleaseCoefficient) * desired;
    }
    let applied = limiterEnvelope;
    if (desired < applied) applied = desired;
    if (1.0 < applied) applied = 1.0;
    if (applied < blockReduction) blockReduction = applied;
    workBuffer[offset] = <f32>(<f64>workBuffer[offset] * applied);
    workBuffer[offset + 1] = <f32>(<f64>workBuffer[offset + 1] * applied);
  }
  return 20.0 * Math.log(Math.max(blockReduction, 1e-9)) / Math.LN10;
}

function crossfeedProcess(frames: i32): void {
  if (!crossfeedActive || crossfeedDelaySize <= 0) return;
  for (let f = 0; f < frames; f++) {
    const offset = f * 2;
    const left = <f64>workBuffer[offset];
    const right = <f64>workBuffer[offset + 1];
    const delayedLeft = <f64>crossfeedDelayLeft[crossfeedIndex];
    const delayedRight = <f64>crossfeedDelayRight[crossfeedIndex];
    crossfeedDelayLeft[crossfeedIndex] = <f32>left;
    crossfeedDelayRight[crossfeedIndex] = <f32>right;
    crossfeedIndex += 1;
    if (crossfeedIndex >= crossfeedDelaySize) crossfeedIndex = 0;
    crossfeedLowLeft += crossfeedAlpha * (delayedLeft - crossfeedLowLeft);
    crossfeedLowRight += crossfeedAlpha * (delayedRight - crossfeedLowRight);
    workBuffer[offset] = <f32>clampF(
      left * crossfeedDirectGain + crossfeedLowRight * crossfeedCrossGain,
      -4.0, 4.0,
    );
    workBuffer[offset + 1] = <f32>clampF(
      right * crossfeedDirectGain + crossfeedLowLeft * crossfeedCrossGain,
      -4.0, 4.0,
    );
  }
}

export function dspProcess(frames: i32): f64 {
  if (frames <= 0) {
    lastReductionDb = 0.0;
    return 0.0;
  }
  let count = frames;
  if (count > WORK_FRAMES) count = WORK_FRAMES;
  let reduction = 0.0;

  for (let s = 0; s < stageCount; s++) {
    const stage = stageOrder[s];
    if (stage == 0) {
      if (preampLinear != 1.0) {
        const total = count * 2;
        for (let i = 0; i < total; i++) {
          workBuffer[i] = <f32>(<f64>workBuffer[i] * preampLinear);
        }
      }
    } else if (stage == 1) {
      if (bandCount > 0) {
        for (let f = 0; f < count; f++) {
          const offset = f * 2;
          let l = <f64>workBuffer[offset];
          let r = <f64>workBuffer[offset + 1];
          for (let b = 0; b < bandCount; b++) {
            if (bandActive[b] != 0) {
              l = bandProcess(b, l, false);
              r = bandProcess(b, r, true);
            }
          }
          workBuffer[offset] = <f32>l;
          workBuffer[offset + 1] = <f32>r;
        }
      }
    } else if (stage == 2) {
      crossfeedProcess(count);
    } else if (stage == 3) {
      if (limiterEnabled) reduction = limiterProcess(count);
    }
    // stage 4 is the volume ramp; the media element performs volume on the
    // browser side, so this stage is an intentional no-op in the Web chain.
  }
  lastReductionDb = reduction;
  return reduction;
}
