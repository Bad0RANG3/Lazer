import 'dart:async';

import 'package:flutter/material.dart';

import '../audio/hifi_controller.dart';
import '../l10n/app_localizations.dart';
import '../state/app_state.dart';
import '../state/hifi_settings.dart';
import '../theme/apple_design.dart';
import 'apple_ui.dart';

/// The Web build's HiFi section: the browser DSP has no output device
/// catalog, but its equalizer, limiter and crossfeed are live settings.
class HifiSettingsSection extends StatefulWidget {
  const HifiSettingsSection({super.key, required this.state});

  final AppState state;

  @override
  State<HifiSettingsSection> createState() => _HifiSettingsSectionState();
}

class _HifiSettingsSectionState extends State<HifiSettingsSection> {
  HifiController? _controller;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    _bindController();
  }

  @override
  void didUpdateWidget(covariant HifiSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bindController();
  }

  void _bindController() {
    final HifiController? controller = widget.state.hifi;
    if (identical(controller, _controller)) return;
    _controller?.removeListener(_changed);
    _controller = controller;
    controller?.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller?.removeListener(_changed);
    super.dispose();
  }

  void _apply(HifiSettings next) {
    unawaited(widget.state.setHifiSettings(next));
  }

  void _setEqualizer(HifiSettings settings, HifiEqualizerState equalizer) {
    _apply(settings.copyWith(equalizer: equalizer));
  }

  @override
  Widget build(BuildContext context) {
    final HifiSettings settings = widget.state.hifiSettings;
    final HifiEqualizerState eq = settings.equalizer;
    final HifiCrossfeedState crossfeed = settings.crossfeed;
    final Object? rawMetrics = widget.state.hifi?.readMetrics();
    final Map<Object?, Object?>? metrics = rawMetrics is Map
        ? rawMetrics.cast<Object?, Object?>()
        : null;
    final bool ready = metrics?['webDspReady'] == true;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _WebHifiSectionHeader(
          expanded: _expanded,
          ready: ready,
          onTap: () => setState(() => _expanded = !_expanded),
        ),
        if (_expanded)
          AppleGroupedCard(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    context.tr('Web Audio DSP 状态'),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    ready
                        ? context.tr('Web Audio DSP 已就绪')
                        : context.tr('Web Audio DSP 未就绪'),
                  ),
                  if (widget.state.hifi?.lastApplyError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '${widget.state.hifi!.lastApplyError}',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  const Divider(height: 24),
                  SwitchListTile(
                    key: const ValueKey<String>('web-hifi-eq-toggle'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(context.tr('启用均衡器')),
                    value: eq.enabled,
                    onChanged: (bool value) =>
                        _setEqualizer(settings, eq.copyWith(enabled: value)),
                  ),
                  Row(
                    children: <Widget>[
                      Text(context.tr('预设')),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: eq.matchingPresetId,
                          hint: Text(context.tr('自定义曲线')),
                          items: <DropdownMenuItem<String>>[
                            for (final HifiEqPreset preset in hifiEqPresets)
                              DropdownMenuItem<String>(
                                value: preset.id,
                                child: Text(context.tr(preset.label)),
                              ),
                          ],
                          onChanged: (String? id) {
                            if (id == null) return;
                            final HifiEqPreset preset = hifiEqPresets
                                .firstWhere((HifiEqPreset p) => p.id == id);
                            _setEqualizer(
                              settings,
                              eq.withPreset(preset).copyWith(enabled: true),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                  Row(
                    children: <Widget>[
                      Text(context.tr('前级增益')),
                      const Spacer(),
                      Text('${eq.preampDb.toStringAsFixed(1)} dB'),
                    ],
                  ),
                  Slider(
                    value: eq.preampDb.clamp(-12, 12).toDouble(),
                    min: -12,
                    max: 12,
                    divisions: 48,
                    onChanged: (double value) =>
                        _setEqualizer(settings, eq.copyWith(preampDb: value)),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(context.tr('限幅器')),
                    subtitle: Text(context.tr('样本峰值上限 −1 dBFS，防止 EQ 提升导致削波')),
                    value: eq.limiterEnabled,
                    onChanged: (bool value) => _setEqualizer(
                      settings,
                      eq.copyWith(limiterEnabled: value),
                    ),
                  ),
                  for (int index = 0; index < eq.effectiveBands.length; index++)
                    _EqBandRow(
                      key: ValueKey<String>('web-hifi-band-$index'),
                      band: eq.effectiveBands[index],
                      onEnabledChanged: (bool value) {
                        final List<HifiEqBand> bands = List<HifiEqBand>.of(
                          eq.effectiveBands,
                        );
                        bands[index] = bands[index].copyWith(enabled: value);
                        _setEqualizer(settings, eq.copyWith(bands: bands));
                      },
                      onGainChanged: (double value) => _setEqualizer(
                        settings,
                        eq.withBandGain(index, value),
                      ),
                    ),
                  const Divider(height: 24),
                  SwitchListTile(
                    key: const ValueKey<String>('web-hifi-crossfeed-toggle'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(context.tr('启用 crossfeed')),
                    value: crossfeed.enabled,
                    onChanged: (bool value) => _apply(
                      settings.copyWith(
                        crossfeed: crossfeed.copyWith(enabled: value),
                      ),
                    ),
                  ),
                  Text(
                    '${context.tr('强度')} ${crossfeed.strength.toStringAsFixed(2)}',
                  ),
                  Slider(
                    value: crossfeed.strength.clamp(0, 1).toDouble(),
                    min: 0,
                    max: 1,
                    divisions: 20,
                    onChanged: (double value) => _apply(
                      settings.copyWith(
                        crossfeed: crossfeed.copyWith(strength: value),
                      ),
                    ),
                  ),
                  Row(
                    children: <Widget>[
                      Text(context.tr('算法')),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButton<HifiCrossfeedAlgorithm>(
                          isExpanded: true,
                          value: crossfeed.algorithm,
                          items: <DropdownMenuItem<HifiCrossfeedAlgorithm>>[
                            for (final HifiCrossfeedAlgorithm algorithm
                                in HifiCrossfeedAlgorithm.values)
                              DropdownMenuItem<HifiCrossfeedAlgorithm>(
                                value: algorithm,
                                child: Text(context.tr(algorithm.label)),
                              ),
                          ],
                          onChanged: (HifiCrossfeedAlgorithm? value) {
                            if (value == null) return;
                            _apply(
                              settings.copyWith(
                                crossfeed: crossfeed.copyWith(algorithm: value),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _WebHifiSectionHeader extends StatelessWidget {
  const _WebHifiSectionHeader({
    required this.expanded,
    required this.ready,
    required this.onTap,
  });

  final bool expanded;
  final bool ready;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return InkWell(
      key: const ValueKey<String>('web-hifi-expand-toggle'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 22, 12, 7),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                context.tr('高保真播放'),
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: apple.secondaryLabel,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            Text(
              ready
                  ? context.tr('Web Audio DSP 已就绪')
                  : context.tr('Web Audio DSP 未就绪'),
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: apple.secondaryLabel),
            ),
            const SizedBox(width: 4),
            Icon(
              expanded
                  ? Icons.keyboard_arrow_up_rounded
                  : Icons.keyboard_arrow_down_rounded,
              size: 20,
              color: apple.secondaryLabel,
            ),
          ],
        ),
      ),
    );
  }
}

class _EqBandRow extends StatelessWidget {
  const _EqBandRow({
    super.key,
    required this.band,
    required this.onEnabledChanged,
    required this.onGainChanged,
  });

  final HifiEqBand band;
  final ValueChanged<bool> onEnabledChanged;
  final ValueChanged<double> onGainChanged;

  @override
  Widget build(BuildContext context) {
    final String frequency = band.frequencyHz >= 1000
        ? '${(band.frequencyHz / 1000).toStringAsFixed(band.frequencyHz % 1000 == 0 ? 0 : 1)} kHz'
        : '${band.frequencyHz.round()} Hz';
    return Row(
      children: <Widget>[
        Checkbox(
          value: band.enabled,
          onChanged: (bool? v) => onEnabledChanged(v ?? false),
        ),
        SizedBox(width: 64, child: Text(frequency)),
        Expanded(
          child: Slider(
            value: band.gainDb.clamp(-12, 12).toDouble(),
            min: -12,
            max: 12,
            divisions: 48,
            onChanged: onGainChanged,
          ),
        ),
        SizedBox(
          width: 56,
          child: Text(
            '${band.gainDb.toStringAsFixed(1)} dB',
            textAlign: TextAlign.end,
          ),
        ),
      ],
    );
  }
}
