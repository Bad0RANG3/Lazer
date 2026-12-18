/// No-op on platforms without the browser DOM.
void installWebHifiDspElementCapture() {}

/// No captured media elements outside a browser.
List<Never> webHifiCapturedAudioElements() => const <Never>[];
