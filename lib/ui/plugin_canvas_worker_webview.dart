import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:webview_core/webview_core.dart';

import '../plugins/wasm/wasm_module_policy.dart';
import '../plugins/wasm_plugin_runtime.dart';

// The WebView runs only the application's bundled worker. The plugin itself is
// bounded wasm32 bytecode; no plugin HTML, JS or host-call channel is exposed.
class PluginCanvasWebViewWorker {
  PluginCanvasWebViewWorker(Uint8List module) {
    ready = _start(module).timeout(const Duration(seconds: 8));
    ready.ignore();
    loaded.future.ignore();
  }
  final controller = WebViewController();
  final loaded = Completer<void>();
  late final Future<void> ready;
  Future<void> tail = Future.value();
  Completer<Object?>? reply;
  bool closed = false;
  Widget get view => ExcludeFocus(child: WebViewWidget(controller: controller));

  Future<void> _start(Uint8List moduleBytes) async {
    await controller.addJavaScriptChannel(
      'CanvasReply',
      onMessageReceived: (m) {
        final pending = reply;
        if (pending == null || pending.isCompleted) return;
        try {
          if (m.message.startsWith('!')) {
            throw FormatException(m.message.substring(1));
          }
          if (m.message.length > maxWasmMessageBytes) {
            throw const FormatException('Frame too large');
          }
          pending.complete(decodeWasmResponse(m.message));
        } catch (e, st) {
          pending.completeError(e, st);
        }
      },
    );
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onPageFinished: (_) {
          if (!loaded.isCompleted) loaded.complete();
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == false) return;
          if (!loaded.isCompleted) {
            loaded.completeError(StateError('Canvas worker failed to load'));
          } else {
            close();
          }
        },
      ),
    );
    // Install the receiver after navigation so every platform has registered
    // its JS channel before the worker can acknowledge initialization.
    await controller.loadHtmlString(
      '<!doctype html><meta charset="utf-8"><title>Plugin</title>',
    );
    final worker = await rootBundle.loadString('web/lazer_wasm_worker.js');
    await loaded.future;
    if (closed) throw StateError('Session closed');
    final started = await controller.runJavaScriptReturningResult("""
      (() => {
        if (!window.CanvasReply || !window.Worker) return false;
        const url = URL.createObjectURL(new Blob([${jsonEncode(worker)}], {type:'text/javascript'}));
        const worker = new Worker(url);
        const fail = () => CanvasReply.postMessage('!Worker unavailable');
        worker.onmessage = ({data}) => {
          if (data === null) {
            URL.revokeObjectURL(url);
            CanvasReply.postMessage('null');
          } else if (data && typeof data.json === 'string') {
            CanvasReply.postMessage(data.json);
          } else {
            CanvasReply.postMessage('!' + (typeof data === 'string' ? data : 'Host calls unavailable'));
          }
        };
        worker.onerror = worker.onmessageerror = fail;
        const bytes = new Uint8Array(${moduleBytes.length});
        window.pageChunk = (offset, chunk) => {
          const binary = atob(chunk);
          for (let i = 0; i < binary.length; i++) bytes[offset+i] = binary.charCodeAt(i);
          if (offset + binary.length === bytes.length) {
            delete window.pageChunk;
            worker.postMessage(['start', bytes.buffer], [bytes.buffer]);
          }
        };
        window.pageCall = request => worker.postMessage(['callText', request]);
        window.closePageWorker = () => worker.terminate();
        return true;
      })();
    """);
    if (started != true) throw StateError('Canvas worker unavailable');
    // Bound the size of each platform message, including for a 3.5 MiB module.
    const chunkSize = 192 * 1024;
    for (var offset = 0; offset < moduleBytes.length; offset += chunkSize) {
      if (closed) throw StateError('Session closed');
      final end = math.min(offset + chunkSize, moduleBytes.length);
      final chunk = Uint8List.sublistView(moduleBytes, offset, end);
      final script = "window.pageChunk($offset,'${base64Encode(chunk)}')";
      if (end == moduleBytes.length) {
        await _request(script, const Duration(seconds: 8));
      } else {
        await controller.runJavaScript(script);
      }
    }
  }

  Future<Object?> _request(String script, Duration budget) async {
    if (closed) throw StateError('Session closed');
    final pending = Completer<Object?>();
    pending.future.ignore();
    reply = pending;
    try {
      final dispatch = controller.runJavaScript(script);
      return await dispatch.then((_) => pending.future).timeout(budget);
    } catch (_) {
      close();
      rethrow;
    } finally {
      reply = null;
    }
  }

  Future<Object?> invoke(String op, Map<String, dynamic> args) {
    final call = tail.then((_) async {
      await ready;
      final request = jsonEncode({'operation': op, 'args': args});
      // At most three UTF-8 bytes per UTF-16 code unit. Avoid encoding
      // ordinary small frame requests twice just to check their length.
      if (request.length > maxWasmMessageBytes ||
          (request.length * 3 > maxWasmMessageBytes &&
              utf8.encode(request).length > maxWasmMessageBytes)) {
        throw const FormatException('Canvas request too large');
      }
      return _request(
        'window.pageCall(${jsonEncode(request)})',
        const Duration(seconds: 3),
      );
    });
    tail = call.then<void>((_) {}, onError: (Object _) {});
    return call;
  }

  void close() {
    if (closed) return;
    closed = true;
    if (!loaded.isCompleted) loaded.complete();
    final p = reply;
    if (p != null && !p.isCompleted) {
      p.completeError(StateError('Session closed'));
    }
    unawaited(_dispose());
  }

  Future<void> _dispose() async {
    try {
      await controller
          .runJavaScript('window.closePageWorker?.()')
          .timeout(const Duration(milliseconds: 250));
    } catch (_) {
      // The platform view may already have been removed with its route.
    } finally {
      await controller.dispose();
    }
  }
}
