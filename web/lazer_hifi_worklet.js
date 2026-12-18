// Lazer Web HiFi AudioWorklet.
//
// Loaded with audioWorklet.addModule('lazer_hifi_worklet.js'). The processor
// gets an "init" message with the bytes of lazer_hifi_dsp.wasm (AudioWorklet
// has no fetch()), instantiates it, and applies the same stage order / EQ /
// crossfeed / limiter settings as the native DspChain. Until the wasm is
// ready the node passes its input through.

const LAZER_HIFI_PROCESSOR = 'lazer-hifi-processor-v1';
const DEFAULT_STAGE_ORDER = [0, 1, 2, 3, 4];

class LazerHiFiProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.exports = null;
    this.memory = null;
    this.view = null;
    this.capacity = 0;
    this.ready = false;
    this.loading = false;
    this.failed = false;
    this.blocks = 0;
    this.pendingConfig = null;
    this.port.onmessage = (event) => {
      try {
        const message = typeof event.data === 'string' ? JSON.parse(event.data) : event.data;
        if (message && message.type === 'init') {
          this._init(message);
        } else if (message && message.type === 'config') {
          this.pendingConfig = message.config;
          if (this.ready) this._applyConfig(message.config);
        }
      } catch (error) {
        this._fail(error);
      }
    };
    this.port.postMessage({ type: 'created', sampleRate });
  }

  _fail(error) {
    this.failed = true;
    const text = String(error && error.message ? error.message : error);
    this.port.postMessage({ type: 'error', message: text });
  }

  async _init(message) {
    if (this.loading || this.ready) return;
    this.loading = true;
    try {
      const bytes = message.wasmBytes;
      if (!(bytes instanceof ArrayBuffer)) {
        throw new Error('Missing lazer_hifi_dsp.wasm bytes');
      }
      const importObject = {
        env: {
          abort() {
            throw new Error('lazer_hifi_dsp.wasm aborted');
          },
        },
      };
      const instantiated = await WebAssembly.instantiate(bytes, importObject);
      const exports = instantiated.instance.exports;
      if (typeof exports.dspVersion !== 'function' ||
          typeof exports.dspProcess !== 'function' ||
          typeof exports.dspBufferAddress !== 'function') {
        throw new Error('lazer_hifi_dsp.wasm has an unexpected export surface');
      }
      exports.dspInit(sampleRate);
      this.exports = exports;
      this.memory = exports.memory;
      this.capacity = exports.dspCapacity();
      this._refreshView();
      if (message.config) this._applyConfig(message.config);
      this.ready = true;
      if (this.pendingConfig) this._applyConfig(this.pendingConfig);
      this.port.postMessage({
        type: 'ready',
        version: exports.dspVersion(),
        sampleRate,
        capacity: this.capacity,
      });
    } catch (error) {
      this._fail(error);
    } finally {
      this.loading = false;
    }
  }

  _refreshView() {
    if (this.view === null || this.view.buffer !== this.memory.buffer) {
      this.view = new Float32Array(
        this.memory.buffer,
        this.exports.dspBufferAddress(),
        this.capacity,
      );
    }
  }

  _applyConfig(config) {
    if (!this.ready && !this.exports) return;
    const e = this.exports;
    e.dspClearBands();
    for (const band of config.bands || []) {
      e.dspSetBand(
        band.kind | 0,
        Number(band.frequencyHz),
        Number(band.gainDb),
        Number(band.q),
        band.enabled ? 1 : 0,
      );
    }
    e.dspSetPreamp(Number(config.preampDb) || 0);
    e.dspSetLimiter(config.limiterEnabled ? 1 : 0, Number(config.limiterThresholdDb));
    const crossfeed = config.crossfeed || {};
    e.dspSetCrossfeed(
      crossfeed.enabled ? 1 : 0,
      Number(crossfeed.strength) || 0,
      crossfeed.algorithm | 0,
      Number(crossfeed.delayMs),
      Number(crossfeed.cutoffHz),
    );
    const order = Array.isArray(config.stageOrder) && config.stageOrder.length > 0
      ? config.stageOrder
      : DEFAULT_STAGE_ORDER;
    e.dspSetStages(
      order.length,
      order[0] | 0,
      (order[1] | 0) || 0,
      (order[2] | 0) || 0,
      (order[3] | 0) || 0,
      (order[4] | 0) || 0,
      (order[5] | 0) || 0,
      (order[6] | 0) || 0,
      (order[7] | 0) || 0,
    );
    this._refreshView();
  }

  process(inputs, outputs) {
    const input = inputs[0];
    const output = outputs[0];
    if (!output || output.length === 0) return true;
    const frames = Math.min(output[0].length, 128);
    if (!this.ready || !this.exports || this.failed) {
      for (let channel = 0; channel < output.length; channel++) {
        const src = input && input.length > 0 ? input[Math.min(channel, input.length - 1)] : null;
        if (src) output[channel].set(src.subarray(0, frames));
        else output[channel].fill(0);
      }
      return true;
    }

    this._refreshView();
    const view = this.view;
    const limit = Math.min(frames, this.capacity >> 1);
    for (let frame = 0; frame < limit; frame++) {
      const left = input && input.length > 0 ? input[0][frame] : 0;
      const right = input && input.length > 1 ? input[1][frame] : left;
      view[frame * 2] = left;
      view[frame * 2 + 1] = right;
    }
    const reduction = this.exports.dspProcess(limit);
    const outLeft = output[0];
    const outRight = output.length > 1 ? output[1] : null;
    for (let frame = 0; frame < limit; frame++) {
      outLeft[frame] = view[frame * 2];
      if (outRight) outRight[frame] = view[frame * 2 + 1];
    }
    this.blocks++;
    if ((this.blocks & 31) === 0) {
      this.port.postMessage({ type: 'metrics', reductionDb: reduction });
    }
    return true;
  }
}

registerProcessor(LAZER_HIFI_PROCESSOR, LazerHiFiProcessor);
