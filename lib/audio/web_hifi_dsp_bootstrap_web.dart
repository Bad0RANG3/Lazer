import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

const String _installedKey = '__lazerHifiElementCaptureInstalled';
const String _elementsKey = '__lazerHifiAudioElements';

/// Installs a tiny shim before just_audio creates its detached `<audio>`
/// element.
///
/// just_audio_web creates the element with `document.createElement('audio')`
/// but never appends it to the DOM. A normal `querySelector('audio')` cannot
/// see it, so record the element at the only point where it is visible.
void installWebHifiDspElementCapture() {
  final JSAny? installed = globalContext.getProperty<JSAny?>(
    _installedKey.toJS,
  );
  if (installed != null) return;
  globalContext.setProperty(_installedKey.toJS, true.toJS);

  final web.HTMLScriptElement script =
      web.document.createElement('script') as web.HTMLScriptElement;
  script.text = r'''
(() => {
  const elements = [];
  globalThis.__lazerHifiAudioElements = elements;
  const original = Document.prototype.createElement;
  Document.prototype.createElement = function (name, options) {
    const element = original.apply(this, arguments);
    try {
      const tag = String(name).toLowerCase();
      if (tag === 'audio' || tag === 'video') elements.push(element);
    } catch (_) {}
    return element;
  };
})();
''';
  web.document.head?.appendChild(script);
  script.remove();
}

/// Returns media elements created by just_audio_web after capture was
/// installed, plus any ordinary audio/video nodes already in the document.
List<web.HTMLMediaElement> webHifiCapturedAudioElements() {
  final List<web.HTMLMediaElement> result = <web.HTMLMediaElement>[];
  void add(JSAny? value) {
    if (value == null) return;
    final web.HTMLMediaElement element = value as web.HTMLMediaElement;
    if (!result.contains(element)) result.add(element);
  }

  final JSArray<JSAny?>? captured = globalContext.getProperty<JSArray<JSAny?>?>(
    _elementsKey.toJS,
  );
  if (captured != null) {
    for (final JSAny? value in captured.toDart) {
      add(value);
    }
  }
  final web.NodeList nodes = web.document.querySelectorAll('audio, video');
  for (int i = 0; i < nodes.length; i++) {
    add(nodes.item(i));
  }
  return result;
}
