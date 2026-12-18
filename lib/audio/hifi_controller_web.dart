import 'dart:async';

import 'package:flutter/foundation.dart';

import '../state/build_safe_notifier.dart';
import '../state/hifi_settings.dart';
import 'web_hifi_dsp_config.dart';
import 'web_hifi_dsp_runtime.dart';

/// What the settings page needs to draw itself.
class HifiStatus {
  const HifiStatus({
    required this.nativeAvailable,
    required this.nativeReason,
    required this.engineDescription,
    this.catalogKind,
    this.streamInfo,
    this.webDspReady = false,
    this.webDspError,
  });

  final bool nativeAvailable;
  final String? nativeReason;
  final String engineDescription;
  final String? catalogKind;
  final Object? streamInfo;
  final bool webDspReady;
  final String? webDspError;
}

/// Web HiFi controller: the native FFmpeg/OS session is absent, but the
/// browser gets the same DSP chain through an AudioWorklet running the wasm
/// port of the native DSP core.
class HifiController extends ChangeNotifier with BuildSafeNotifier {
  HifiController(
    this._settings, {
    this.engine,
    this.catalogApi,
    required this.persist,
  });

  final Future<void> Function(HifiSettings settings) persist;
  final Object? engine;
  final Object? catalogApi;

  HifiSettings _settings;
  bool _disposed = false;
  late final WebHifiDspRuntime _webDsp = WebHifiDspRuntime(
    onStateChanged: () {
      if (!_disposed) notifyListeners();
    },
  );

  HifiSettings get settings => _settings;
  List<Object> get devices => const <Object>[];
  Object? get selectedDevice => null;
  Object? get defaultDevice => null;
  Object? get streamInfo => null;
  bool get busy => _webDsp.initializing;
  double? get endpointVolume => null;
  Object? get lastApplyError => _webDsp.error;
  bool get nativeAvailable => false;
  bool get usesIosSystemRoute => false;
  bool get supportsDevices => false;
  bool get supportsExclusiveMode => false;
  bool get supportsBitPerfect => false;
  bool get supportsDoP => false;
  bool get supportsNativeDsd => false;
  bool get supportsDsdRatePolicy => false;
  bool get supportsVolumeNormalization => false;

  HifiStatus get status => HifiStatus(
    nativeAvailable: false,
    nativeReason: '浏览器没有原生音频引擎（Web HiFi DSP 已另行启用）',
    engineDescription: _webDsp.ready
        ? 'Web Audio DSP (AudioWorklet)'
        : 'just_audio (web)',
    catalogKind: 'web-dsp',
    webDspReady: _webDsp.ready,
    webDspError: _webDsp.error,
  );

  bool get webDspReady => _webDsp.ready;
  bool get webDspActive => _webDsp.hasNodes;
  bool get webDspInitializing => _webDsp.initializing;
  String? get webDspError => _webDsp.error;
  int get webDspNodeCount => _webDsp.nodeCount;
  int get webDspMetricMessages => _webDsp.metricMessages;
  double get webDspLastReductionDb => _webDsp.lastReductionDb;

  Object? readMetrics() => <String, Object?>{
    'webDspReady': webDspReady,
    'webDspNodes': webDspNodeCount,
    'webDspMetricMessages': webDspMetricMessages,
    'webDspLastReductionDb': webDspLastReductionDb,
  };

  void attach() {
    _webDsp.armGestureResume();
    unawaited(_webDsp.setConfig(WebHifiDspConfig.fromSettings(_settings)));
  }

  HifiSettings normalizeSettings(HifiSettings settings) => settings;

  Future<void> update(HifiSettings next, {bool forceApply = false}) async {
    _settings = next;
    notifyListeners();
    await persist(next);
    await _webDsp.setConfig(WebHifiDspConfig.fromSettings(next));
  }

  Future<void> apply() async {
    await _webDsp.setConfig(WebHifiDspConfig.fromSettings(_settings));
  }

  Future<void> refreshDevices() async {}
  Future<void> refreshEndpointVolume() async {}
  Future<bool> setEndpointVolume(double volume) async => false;
  List<Object> probeExclusiveFormats() => const <Object>[];

  @override
  void dispose() {
    _disposed = true;
    _webDsp.dispose();
    super.dispose();
  }
}
