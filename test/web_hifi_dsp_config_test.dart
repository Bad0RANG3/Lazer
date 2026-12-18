import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/web_hifi_dsp_config.dart';
import 'package:lazer_nextgen/state/hifi_settings.dart';

void main() {
  test('Web DSP config keeps the AudioWorklet JSON shape', () {
    const HifiSettings settings = HifiSettings(
      equalizer: HifiEqualizerState(
        enabled: true,
        preampDb: -3,
        limiterEnabled: true,
        bands: <HifiEqBand>[HifiEqBand(frequencyHz: 1000, gainDb: 4.5, q: 1.4)],
      ),
      crossfeed: HifiCrossfeedState(
        enabled: true,
        strength: 0.4,
        algorithm: HifiCrossfeedAlgorithm.custom,
        delayMs: 0.3,
        cutoffHz: 800,
      ),
    );

    final Map<String, dynamic> json =
        jsonDecode(WebHifiDspConfig.fromSettings(settings).encode())
            as Map<String, dynamic>;
    expect(json['preampDb'], -3.0);
    expect(json['limiterEnabled'], true);
    expect(json['limiterThresholdDb'], -1.0);
    expect(json['crossfeed'], <String, Object?>{
      'enabled': true,
      'strength': 0.4,
      'algorithm': HifiCrossfeedAlgorithm.custom.nativeValue,
      'delayMs': 0.3,
      'cutoffHz': 800.0,
    });
    expect(json['bands'], hasLength(1));
    final Map<String, dynamic> band =
        (json['bands'] as List<dynamic>).single as Map<String, dynamic>;
    expect(band['kind'], HifiEqBandKind.peak.nativeKind);
    expect(band['frequencyHz'], 1000.0);
    expect(band['gainDb'], 4.5);
    expect(band['q'], 1.4);
    expect(band['enabled'], true);
    expect(json['stageOrder'], <int>[0, 1, 2, 3, 4]);
  });

  test('Web DSP config honours the direct-output DSP bypass', () {
    const HifiSettings settings = HifiSettings(
      bitPerfect: true,
      equalizer: HifiEqualizerState(enabled: true, preampDb: 3),
      crossfeed: HifiCrossfeedState(enabled: true),
    );

    final WebHifiDspConfig config = WebHifiDspConfig.fromSettings(settings);
    expect(config.preampDb, 0);
    expect(config.limiterEnabled, false);
    expect(config.crossfeedEnabled, false);
    expect(config.bands, isEmpty);
  });

  test('disabled equalizer sends limiter state without bands', () {
    final WebHifiDspConfig config = WebHifiDspConfig.fromSettings(
      const HifiSettings(),
    );
    expect(config.bands, isEmpty);
    expect(config.limiterEnabled, true);
    expect(config.limiterThresholdDb, -1);
    expect(config.crossfeedEnabled, false);
  });
}
