@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_refresh.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_worker_io.dart';
// The bundled WebView exposes its test override through this library.
// ignore: implementation_imports
import 'package:webview_core/src/platform_bridge.dart';
import 'package:webview_core/webview_core.dart';

import 'support/wasm_module.dart';

class _Manager extends Fake implements PluginManager {
  @override
  Future<Uint8List> readPageModule(InstalledPlugin plugin) async =>
      wasmModule();
}

class _Plugin extends Fake implements InstalledPlugin {}

class _WebView extends Fake implements WebViewPlatformBridge {
  late WebViewPlatformCallbacks callbacks;
  int starts = 0;
  String bootstrap = '';
  int calls = 0;
  bool available = true;
  bool disposed = false;

  @override
  void registerController(
    int controllerId,
    WebViewPlatformCallbacks callbacks,
  ) {
    this.callbacks = callbacks;
    if (!available) {
      scheduleMicrotask(() => callbacks.handleViewCreated(controllerId));
    }
  }

  @override
  Widget buildView({
    required BuildContext context,
    required WebViewCreationParams params,
    Key? key,
  }) {
    callbacks.handleViewCreated(params.controllerId);
    if (params.initialHtml != null) {
      callbacks.handlePageFinished(params.controllerId, 'about:blank');
    }
    return const SizedBox.shrink();
  }

  @override
  Future<void> addJavaScriptChannel(int controllerId, String name) async {}

  @override
  Future<void> setHasNavigationDecision(int controllerId, bool enabled) async {}

  @override
  Future<void> loadHtmlString(
    int controllerId,
    String html, {
    String? baseUrl,
  }) async {
    callbacks.handlePageFinished(controllerId, 'about:blank');
  }

  @override
  Future<Object?> runJavaScriptReturningResult(
    int controllerId,
    String script,
  ) async {
    bootstrap = script;
    starts++;
    return true;
  }

  @override
  Future<void> runJavaScript(int controllerId, String script) async {
    if (script.startsWith('window.pageChunk(')) {
      callbacks.handleJavaScriptMessage(
        controllerId,
        'CanvasReply',
        available ? 'null' : '!Worker unavailable',
      );
    } else if (script.startsWith('window.pageCall(')) {
      calls++;
      final payload = jsonDecode(
        script.substring('window.pageCall('.length, script.length - 1),
      );
      callbacks.handleJavaScriptMessage(
        controllerId,
        'CanvasReply',
        payload as String,
      );
    }
  }

  @override
  void unregisterController(int controllerId) {}

  @override
  Future<void> dispose(int controllerId) async => disposed = true;
}

void main() {
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('$platform mounts the worker before awaiting the first frame', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      rootBundle.evict('web/lazer_wasm_worker.js');
      // Asset reads normally run on the engine's IO thread. Complete this
      // one on the widget test clock before checking the mount handshake.
      tester.binding.defaultBinaryMessenger.setMockMessageHandler(
        'flutter/assets',
        (message) async =>
            ByteData.sublistView(utf8.encode('self.onmessage = () => {};')),
      );
      final bridge = _WebView();
      WebViewPlatformBridge.debugOverrideInstance = bridge;
      final worker = PluginCanvasWorker(_Manager(), _Plugin());
      try {
        const input = {'text': "it's \"歌词\"\n🎶", 'packedSpriteVersion': 1};
        final first = worker.invoke('page_event', input);
        await tester.pumpWidget(worker.view);
        await tester.pump();
        await tester.pump();
        expect(bridge.starts, 1);
        expect(await first, {'operation': 'page_event', 'args': input});
        await worker.invoke('page_event', {'event': 'frame'});
        expect(bridge.bootstrap, contains('new Worker('));
        expect(bridge.calls, 2);
        expect(bridge.starts, 1);
      } finally {
        worker.close();
        await tester.pumpWidget(const SizedBox.shrink());
        WebViewPlatformBridge.debugOverrideInstance = null;
        debugDefaultTargetPlatformOverride = null;
      }
      expect(bridge.disposed, isTrue);
    });
  }

  test(
    'a browser without Wasm falls back before dispatching the event',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      rootBundle.evict('web/lazer_wasm_worker.js');
      final bridge = _WebView()..available = false;
      WebViewPlatformBridge.debugOverrideInstance = bridge;
      final worker = PluginCanvasWorker(_Manager(), _Plugin());
      try {
        const args = {'event': 'open'};
        expect(await worker.invoke('page_event', args), {
          'operation': 'page_event',
          'args': args,
        });
        expect(bridge.starts, 1);
        expect(bridge.calls, 0);
        expect(bridge.disposed, isTrue);
      } finally {
        worker.close();
        WebViewPlatformBridge.debugOverrideInstance = null;
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'Android restores the window refresh preference when playback stops',
    (tester) async {
      const channel = MethodChannel('dev.naominet.lazer/system_ui');
      final rates = <double>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'setPluginCanvasRefreshRate');
        rates.add(call.arguments['fps'] as double);
        return null;
      });
      final first = PluginCanvasRefresh();
      final second = PluginCanvasRefresh();
      first.update(active: true, fps: 120);
      second.update(active: true, fps: 120);
      first.dispose();
      second.update(active: false, fps: 120);
      second.update(active: true, fps: 60);
      second.update(active: true, fps: 500);
      second.dispose();
      await tester.pump();
      expect(rates, [120, 0, 500, 0]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
