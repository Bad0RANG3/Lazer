import 'dart:convert';

import '../state/hifi_settings.dart';

/// The DSP settings sent to the Web AudioWorklet.
///
/// This is a small JSON-safe mirror of [LazerDspRequest]. The worklet and its
/// wasm DSP are the only Web audio path that knows these field names.
class WebHifiDspConfig {
  const WebHifiDspConfig({
    required this.preampDb,
    required this.limiterEnabled,
    required this.limiterThresholdDb,
    required this.crossfeedEnabled,
    required this.crossfeedStrength,
    required this.crossfeedAlgorithm,
    required this.crossfeedDelayMs,
    required this.crossfeedCutoffHz,
    required this.bands,
    required this.stageOrder,
  });

  factory WebHifiDspConfig.fromSettings(HifiSettings settings) =>
      WebHifiDspConfig.fromRequest(settings.toDspRequest());

  factory WebHifiDspConfig.fromRequest(LazerDspRequest request) =>
      WebHifiDspConfig(
        preampDb: request.preampDb,
        limiterEnabled: request.limiterEnabled,
        limiterThresholdDb: request.limiterThresholdDb,
        crossfeedEnabled: request.crossfeedEnabled,
        crossfeedStrength: request.crossfeedStrength,
        crossfeedAlgorithm: request.crossfeedAlgorithm,
        crossfeedDelayMs: request.crossfeedDelayMs,
        crossfeedCutoffHz: request.crossfeedCutoffHz,
        bands: <WebHifiDspBand>[
          for (final HifiEqBandMessage band in request.bands)
            WebHifiDspBand(
              kind: band.kind,
              frequencyHz: band.frequencyHz,
              gainDb: band.gainDb,
              q: band.q,
              enabled: band.enabled != 0,
            ),
        ],
        stageOrder: List<int>.unmodifiable(request.stageOrder),
      );

  final double preampDb;
  final bool limiterEnabled;
  final double limiterThresholdDb;
  final bool crossfeedEnabled;
  final double crossfeedStrength;
  final int crossfeedAlgorithm;
  final double crossfeedDelayMs;
  final double crossfeedCutoffHz;
  final List<WebHifiDspBand> bands;
  final List<int> stageOrder;

  Map<String, Object?> toJson() => <String, Object?>{
    'preampDb': preampDb,
    'limiterEnabled': limiterEnabled,
    'limiterThresholdDb': limiterThresholdDb,
    'crossfeed': <String, Object?>{
      'enabled': crossfeedEnabled,
      'strength': crossfeedStrength,
      'algorithm': crossfeedAlgorithm,
      'delayMs': crossfeedDelayMs,
      'cutoffHz': crossfeedCutoffHz,
    },
    'bands': <Map<String, Object?>>[
      for (final WebHifiDspBand band in bands) band.toJson(),
    ],
    'stageOrder': stageOrder,
  };

  String encode() => jsonEncode(toJson());
}

/// One EQ band in the flat JSON shape consumed by the wasm worklet.
class WebHifiDspBand {
  const WebHifiDspBand({
    required this.kind,
    required this.frequencyHz,
    required this.gainDb,
    required this.q,
    required this.enabled,
  });

  final int kind;
  final double frequencyHz;
  final double gainDb;
  final double q;
  final bool enabled;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'frequencyHz': frequencyHz,
    'gainDb': gainDb,
    'q': q,
    'enabled': enabled,
  };
}
