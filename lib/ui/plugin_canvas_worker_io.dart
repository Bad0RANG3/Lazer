import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../plugins/plugin_manager.dart';
import '../plugins/wasm/wasm_module_policy.dart';
import '../plugins/wasm_plugin_runtime.dart';
import 'plugin_canvas_worker_webview.dart';

/// Runs a canvas page through the native Wasm executor when the page module
/// does not require a host import. The WebView worker remains available for
/// modules that need the previous execution environment or for native engine
/// compatibility failures.
class PluginCanvasWorker {
  PluginCanvasWorker(this.manager, this.plugin) {
    _backend = _open();
    _backend.ignore();
  }

  final PluginManager manager;
  final InstalledPlugin plugin;
  late final Future<_PluginCanvasWorkerBackend> _backend;
  bool closed = false;

  Widget get view => FutureBuilder<_PluginCanvasWorkerBackend>(
    future: _backend,
    builder: (context, snapshot) =>
        snapshot.data?.view ?? const SizedBox.shrink(),
  );

  Future<Object?> invoke(String operation, Map<String, dynamic> args) async {
    final backend = await _backend;
    if (closed) throw StateError('Session closed');
    return backend.invoke(operation, args);
  }

  void close() {
    if (closed) return;
    closed = true;
    _backend.then((backend) => backend.close()).ignore();
  }

  Future<_PluginCanvasWorkerBackend> _open() async {
    final module = await manager.readPageModule(plugin);
    if (closed) throw StateError('Session closed');
    validateWasmPluginModule(module);

    if (wasmDeclaresImports(module)) {
      return _createWebViewBackend(module);
    }

    final runtime = WasmPluginRuntime(
      moduleBytes: module,
      compileCanvas: true,
      timeout: const Duration(seconds: 15),
      startupTimeout: const Duration(seconds: 15),
    );
    try {
      await runtime.start();
      if (closed) {
        await _shutdown(runtime);
        throw StateError('Session closed');
      }
      return _NativePluginCanvasWorkerBackend(runtime);
    } catch (error, stack) {
      await _shutdown(runtime);
      if (closed) Error.throwWithStackTrace(error, stack);
      return _createWebViewBackend(module);
    }
  }

  _PluginCanvasWorkerBackend _createWebViewBackend(Uint8List module) =>
      _WebViewPluginCanvasWorkerBackend(
        PluginCanvasWebViewWorker(manager, plugin, module: module),
      );

  static Future<void> _shutdown(WasmPluginRuntime runtime) async {
    try {
      await runtime.shutdown();
    } catch (_) {
      // The native engine has already been closed. A fallback worker can still
      // be created when shutdown only reports the original startup failure.
    }
  }
}

abstract interface class _PluginCanvasWorkerBackend {
  Widget get view;

  Future<Object?> invoke(String operation, Map<String, dynamic> args);

  void close();
}

final class _NativePluginCanvasWorkerBackend
    implements _PluginCanvasWorkerBackend {
  _NativePluginCanvasWorkerBackend(this.runtime);

  final WasmPluginRuntime runtime;

  @override
  Widget get view => const SizedBox.shrink();

  @override
  Future<Object?> invoke(String operation, Map<String, dynamic> args) =>
      runtime.invoke(operation, args);

  @override
  void close() => runtime.close();
}

final class _WebViewPluginCanvasWorkerBackend
    implements _PluginCanvasWorkerBackend {
  _WebViewPluginCanvasWorkerBackend(this.worker);

  final PluginCanvasWebViewWorker worker;

  @override
  Widget get view => worker.view;

  @override
  Future<Object?> invoke(String operation, Map<String, dynamic> args) =>
      worker.invoke(operation, args);

  @override
  void close() => worker.close();
}
