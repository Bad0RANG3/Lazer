import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../plugins/plugin_manager.dart';
import '../plugins/wasm/wasm_module_policy.dart';
import '../plugins/wasm_plugin_runtime.dart';
import 'plugin_canvas_worker_webview.dart';

/// A page owns a single Wasm instance. Only switch engines during startup,
/// before the first stateful page event has been dispatched.
class PluginCanvasWorker {
  PluginCanvasWorker(this.manager, this.plugin) {
    _ready = _open();
    _ready.ignore();
  }

  final PluginManager manager;
  final InstalledPlugin plugin;
  late final Future<void> _ready;
  final _webView = ValueNotifier<PluginCanvasWebViewWorker?>(null);
  WasmPluginRuntime? _runtime;
  bool closed = false;

  // The platform view must mount before its Worker can acknowledge startup.
  Widget get view => ValueListenableBuilder<PluginCanvasWebViewWorker?>(
    valueListenable: _webView,
    builder: (context, worker, _) => worker?.view ?? const SizedBox.shrink(),
  );

  Future<Object?> invoke(String operation, Map<String, dynamic> args) async {
    await _ready;
    if (closed) throw StateError('Session closed');
    final web = _webView.value;
    if (web != null) return web.invoke(operation, args);
    return _runtime!.invoke(operation, args);
  }

  void close() {
    if (closed) return;
    closed = true;
    _webView.value?.close();
    _webView.dispose();
    _runtime?.close();
  }

  Future<void> _open() async {
    final module = await manager.readPageModule(plugin);
    if (closed) throw StateError('Session closed');
    validateWasmPluginModule(module);

    final needsImports = wasmDeclaresImports(module);
    final mobile =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    if (mobile || needsImports) {
      try {
        await _startWebView(module);
        return;
      } catch (_) {
        if (closed || needsImports) rethrow;
        // A restricted or outdated system WebView may lack WebAssembly.
      }
    }

    final runtime = WasmPluginRuntime(
      moduleBytes: module,
      compileCanvas: true,
      timeout: const Duration(seconds: 15),
      startupTimeout: const Duration(seconds: 15),
    );
    _runtime = runtime;
    try {
      await runtime.start();
    } catch (_) {
      await runtime.shutdown();
      _runtime = null;
      if (closed || mobile) rethrow;
      await _startWebView(module);
    }
  }

  Future<void> _startWebView(Uint8List module) async {
    final worker = PluginCanvasWebViewWorker(module);
    _webView.value = worker;
    try {
      await worker.ready;
    } catch (_) {
      worker.close();
      if (!closed) _webView.value = null;
      rethrow;
    }
  }
}
