# Web HiFi DSP build

`lazer_hifi_dsp.ts` is the WebAssembly source for the browser HiFi chain. It is
a float32 port of the native `DspChain` stages (biquad EQ, preamp, crossfeed,
peak limiter).

```sh
npm --prefix tool/web_hifi install
npm --prefix tool/web_hifi run build
```

The build writes `web/lazer_hifi_dsp.wasm` and its text-format companion
`web/lazer_hifi_dsp.wat`. Both are checked in so a plain Flutter web build needs
no Node toolchain.
