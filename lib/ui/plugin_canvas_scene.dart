import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../widgets/artwork_image.dart';
import 'plugin_canvas_artwork.dart';
import 'plugin_canvas_pixels.dart';
import 'plugin_canvas_sprites.dart';

class _SceneListStart {
  const _SceneListStart(this.length);

  final int length;
}

class _SceneListEnd {
  const _SceneListEnd();
}

const _sceneListEnd = _SceneListEnd();

class _SceneLayerSnapshot {
  _SceneLayerSnapshot(List layer) : _values = _flatten(layer);

  final List<Object?> _values;

  static List<Object?> _flatten(List layer) {
    final values = <Object?>[];
    final pending = <Object?>[layer];
    while (pending.isNotEmpty) {
      final value = pending.removeLast();
      if (value is List) {
        values.add(_SceneListStart(value.length));
        pending.add(_sceneListEnd);
        for (var index = value.length - 1; index >= 0; index--) {
          pending.add(value[index]);
        }
      } else {
        values.add(value);
      }
    }
    return List<Object?>.unmodifiable(values);
  }

  bool matches(List layer) {
    var position = 0;
    final pending = <Object?>[layer];
    while (pending.isNotEmpty) {
      final value = pending.removeLast();
      if (value is List) {
        if (position >= _values.length) return false;
        final token = _values[position];
        if (token is! _SceneListStart || token.length != value.length) {
          return false;
        }
        position++;
        pending.add(_sceneListEnd);
        for (var index = value.length - 1; index >= 0; index--) {
          pending.add(value[index]);
        }
        continue;
      }
      if (position >= _values.length) return false;
      final expected = _values[position++];
      if (value is _SceneListEnd) {
        if (!identical(expected, _sceneListEnd)) return false;
      } else if (value != expected) {
        return false;
      }
    }
    return position == _values.length;
  }
}

class _SceneLayerCacheEntry {
  _SceneLayerCacheEntry({
    required this.layer,
    required this.textureImages,
    required this.rasterScale,
    required this.vertexGrid,
    required this.coverUrl,
    required this.coverProvider,
    required this.artworkSource,
    required this.widget,
  });

  final _SceneLayerSnapshot layer;
  final List<ui.Image?> textureImages;
  final double rasterScale, vertexGrid;
  final String? coverUrl;
  final ImageProvider? coverProvider;
  final PluginArtworkSource? artworkSource;
  final Widget widget;
}

class _SceneLayerCache {
  final _entries = <int, _SceneLayerCacheEntry>{};
  final _active = <int>{};
  final _spriteBuffers = <int, PluginSpritePaintBuffer>{};
  final _activeSpriteBuffers = <int>{};
  int _generation = 0;

  void begin() {
    _generation++;
    _active.clear();
    _activeSpriteBuffers.clear();
  }

  int get generation => _generation;

  PluginSpritePaintBuffer spriteBuffer(int key) {
    _activeSpriteBuffers.add(key);
    return _spriteBuffers.putIfAbsent(key, PluginSpritePaintBuffer.new);
  }

  Widget? lookup({
    required int index,
    required List layer,
    required List<ui.Image?> textureImages,
    required double rasterScale,
    required double vertexGrid,
    required String? coverUrl,
    required ImageProvider? coverProvider,
    required PluginArtworkSource? artworkSource,
  }) {
    _active.add(index);
    final entry = _entries[index];
    if (entry == null ||
        !entry.layer.matches(layer) ||
        !_sameImages(entry.textureImages, textureImages) ||
        entry.rasterScale != rasterScale ||
        entry.vertexGrid != vertexGrid ||
        entry.coverUrl != coverUrl ||
        entry.coverProvider != coverProvider ||
        !identical(entry.artworkSource, artworkSource)) {
      return null;
    }
    return entry.widget;
  }

  void store({
    required int index,
    required List layer,
    required List<ui.Image?> textureImages,
    required double rasterScale,
    required double vertexGrid,
    required String? coverUrl,
    required ImageProvider? coverProvider,
    required PluginArtworkSource? artworkSource,
    required Widget widget,
  }) {
    _active.add(index);
    _entries[index] = _SceneLayerCacheEntry(
      layer: _SceneLayerSnapshot(layer),
      textureImages: List<ui.Image?>.unmodifiable(textureImages),
      rasterScale: rasterScale,
      vertexGrid: vertexGrid,
      coverUrl: coverUrl,
      coverProvider: coverProvider,
      artworkSource: artworkSource,
      widget: widget,
    );
  }

  static bool _sameImages(List<ui.Image?> left, List<ui.Image?> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (!identical(left[index], right[index])) return false;
    }
    return true;
  }

  void end() {
    _entries.removeWhere((index, _) => !_active.contains(index));
    final retired = <PluginSpritePaintBuffer>[];
    _spriteBuffers.removeWhere((key, buffer) {
      if (_activeSpriteBuffers.contains(key)) return false;
      retired.add(buffer);
      return true;
    });
    if (retired.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final buffer in retired) {
          buffer.dispose();
        }
      });
    }
  }

  void dispose() {
    for (final buffer in _spriteBuffers.values) {
      buffer.dispose();
    }
    _entries.clear();
    _active.clear();
    _spriteBuffers.clear();
    _activeSpriteBuffers.clear();
  }
}

/// A plugin composes positioned images, labels and controls in its logical
/// coordinate system. Artwork refers to the current song via a host-owned slot.
class PluginCanvasScene extends StatefulWidget {
  const PluginCanvasScene({
    super.key,
    required this.layers,
    required this.assets,
    this.textures = const {},
    this.spriteTextures = const {},
    this.fontFamilies = const {},
    this.vertexGrid = 0,
    this.rasterScale = 1,
    required this.coverUrl,
    this.coverProvider,
    required this.mesh,
    required this.onAction,
  });

  final List layers;
  final double vertexGrid;
  final double rasterScale;
  static double gridFor(Object? bits, double deviceScale) =>
      bits is int &&
          bits >= 0 &&
          bits <= 8 &&
          deviceScale.isFinite &&
          deviceScale > 0
      ? (1 << bits) * deviceScale
      : 0;
  final Map<String, Uint8List> assets;
  final Map<String, ui.Image> textures;
  final Map<String, ui.Image> spriteTextures;
  final Map<String, String> fontFamilies;
  final String? coverUrl;
  final ImageProvider? coverProvider;
  final Widget mesh;
  final ValueChanged<String> onAction;

  @override
  State<PluginCanvasScene> createState() => _PluginCanvasSceneState();

  static double _number(
    dynamic value,
    double fallback,
    double min,
    double max,
  ) => value is num && value.isFinite
      ? value.clamp(min, max).toDouble()
      : fallback;

  static Color _color(dynamic value, [int fallback = 0]) =>
      Color(value is int ? value : fallback);

  List<String> _families(Object? value) {
    if (fontFamilies.isEmpty || value == null) return const [];
    if (value is String) {
      final family = fontFamilies[value];
      return family == null ? const [] : [family];
    }
    if (value is! List) return const [];
    return [for (final alias in value.take(16)) ?fontFamilies[alias]];
  }

  static FontWeight _weight(Object? value, double fallback) =>
      FontWeight.values[(_number(value, fallback, 100, 900) / 100).round() - 1];

  Widget _buildScene(BuildContext context, _SceneLayerCache cache) {
    if (_canLoadArtwork &&
        layers
            .whereType<List>()
            .take(512)
            .any(
              (v) =>
                  v.length > 8 && v[0] == 'artwork' && v[8] == 'sampled' ||
                  v.length > 7 && v[0] == 'mappedArtwork' && v[7] is List ||
                  v.length > 8 &&
                      v[0] == 'composite' &&
                      v[8] is List &&
                      (v[8] as List).length == 3,
            )) {
      return PluginArtworkLoader(
        provider:
            coverProvider ?? ArtworkImage.forSize(coverUrl!, logicalEdge: 1024),
        builder: (source) => _stack(context, source, cache),
      );
    }
    return _stack(context, null, cache);
  }

  static LinearGradient? _gradient(dynamic value) {
    if (value is! List ||
        value.length < 2 ||
        value.length > 8 ||
        !value.every((c) => c is int)) {
      return null;
    }
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: value.map((c) => Color(c as int)).toList(),
    );
  }

  Widget? _mappedArtwork(
    List mapping,
    PluginArtworkSource? source, {
    Widget Function(ui.Image?)? builder,
  }) {
    if (mapping.length != 3 && mapping.length != 5 ||
        coverProvider == null && (coverUrl?.isEmpty ?? true)) {
      return null;
    }
    final base = textures[mapping[0]], map = textures[mapping[1]];
    if (base == null || map == null) return null;
    final passes = mapping.length == 3
        ? PluginMappedArtwork.parsePasses(mapping[2], base, map)
        : null;
    if (mapping.length == 3 && passes == null) return null;
    if (passes != null && source == null && _canLoadArtwork) return null;
    final clear = mapping.length == 5 ? textures[mapping[4]] : null;
    if (mapping.length == 5 && mapping[4] != null && clear == null) return null;
    return PluginMappedArtwork(
      base: base,
      map: map,
      clear: clear,
      passes: passes,
      source: passes == null ? null : source,
      artwork:
          coverProvider ?? ArtworkImage.forSize(coverUrl!, logicalEdge: 1024),
      x: passes == null ? _number(mapping[2], 0, 0, 4096).toInt() : 0,
      y: passes == null ? _number(mapping[3], 0, 0, 4096).toInt() : 0,
      builder: builder,
    );
  }

  static int _spriteBufferKey(int layerIndex, int childIndex) =>
      (layerIndex << 10) | (childIndex + 1);

  PluginSpritePainter? _sprites(
    List v, {
    PluginSpritePaintBuffer? buffer,
    int? frameToken,
  }) {
    final coverage = PluginCanvasPixels.isSpriteCoverageLayer(v);
    if (v.length != 4 &&
        v.length != 5 &&
        !(v.length == 6 && v[5] == 4) &&
        !coverage) {
      return null;
    }
    final textureName = v[1] is String ? v[1] as String : null;
    final rawFormat = v.length >= 5 ? v[4] : null;
    final resolved =
        textureName == null || rawFormat is! int && rawFormat is! List
        ? null
        : spriteTextures[PluginCanvasTextures.spriteKey(
            textureName,
            rawFormat,
          )];
    final image =
        resolved ?? (textureName == null ? null : textures[textureName]);
    if (image == null) return null;
    // An atlas outside the mobile cache budget still needs its coverage
    // plane. Draw it with the existing per-quad shader in the same layer.
    final sampled =
        coverage &&
        resolved == null &&
        (!PluginCanvasPixels.useGpuFastPath ||
            PluginCanvasPixels.useMobileGpuFastPath);
    final quads = PluginSpritePainter.decodeQuads(v[3]);
    if (quads == null) return null;
    final format = resolved == null ? rawFormat : null;
    PluginSpriteTileLayout? tiles;
    if (v.length >= 5 && resolved == null) {
      if (PluginCanvasPixels.spritePlanes == null) return null;
      if (format is int) {
        if (format <= 0 || format + (format + 2) ~/ 3 != image.height) {
          return null;
        }
      } else {
        tiles = PluginSpriteTileLayout.parse(format, image);
        if (tiles == null) return null;
      }
    }
    return PluginSpritePainter(
      image,
      quads,
      v[2] == 'add' ? BlendMode.plus : BlendMode.srcOver,
      vertexGrid,
      format is int ? format : null,
      resolved != null || format == null
          ? null
          : PluginCanvasPixels.spritePlanes,
      tiles,
      sampled && v.length >= 6 ? rasterScale : 0,
      sampled,
      v.length == 7,
      buffer,
      frameToken,
    );
  }

  PluginSpriteBatchPainter? _gpuBatch(
    List v,
    int layerIndex,
    _SceneLayerCache cache,
  ) {
    final layers = PluginCanvasPixels.gpuBatchLayers(v);
    if (layers.isEmpty) return null;
    final painters = <PluginSpritePainter>[];
    for (var childIndex = 0; childIndex < layers.length; childIndex++) {
      final layer = layers[childIndex];
      if (_sprites(
            layer,
            buffer: cache.spriteBuffer(
              _spriteBufferKey(layerIndex, childIndex),
            ),
            frameToken: cache.generation,
          )
          case final painter?) {
        painters.add(painter);
      }
    }
    return painters.isEmpty ? null : PluginSpriteBatchPainter(painters);
  }

  List<ui.Image?> _cacheTextureImages(List v) {
    if (v.first == 'tileMasks') {
      return [v.length > 1 && v[1] is String ? textures[v[1] as String] : null];
    }
    if (v.first != 'composite') return const [];
    final result = <ui.Image?>[
      v.length > 1 && v[1] is String ? textures[v[1] as String] : null,
      v.length > 3 && v[3] is String ? textures[v[3] as String] : null,
    ];
    final mapping = v.length > 8 && v[8] is List ? v[8] as List : null;
    if (mapping != null) {
      for (final index in [0, 1, 4]) {
        final name = index < mapping.length ? mapping[index] : null;
        if (name is String) result.add(textures[name]);
      }
    }
    return result;
  }

  PluginArtworkSource? _cacheArtworkSource(
    List v,
    PluginArtworkSource? source,
  ) {
    if (v.first != 'composite' ||
        v.length <= 8 ||
        v[8] is! List ||
        (v[8] as List).length != 3) {
      return null;
    }
    return source;
  }

  List<PluginSpriteBatchPainter> _gpuBatchRuns(
    List v,
    int layerIndex,
    _SceneLayerCache cache,
  ) {
    final result = <PluginSpriteBatchPainter>[];
    var group = <PluginSpritePainter>[];
    bool? sampled;
    void flush() {
      if (group.isEmpty) return;
      result.add(PluginSpriteBatchPainter(group));
      group = [];
    }

    final layers = PluginCanvasPixels.gpuBatchLayers(v);
    for (var childIndex = 0; childIndex < layers.length; childIndex++) {
      final painter = _sprites(
        layers[childIndex],
        buffer: cache.spriteBuffer(_spriteBufferKey(layerIndex, childIndex)),
        frameToken: cache.generation,
      );
      if (painter == null) continue;
      if (sampled != null && sampled != painter.isSampled) flush();
      sampled = painter.isSampled;
      group.add(painter);
    }
    flush();
    return result;
  }

  Widget _dynamicSpriteLayer(PluginSamplePainter painter) {
    final child = kIsWeb
        ? CustomPaint(
            willChange: true,
            child: PluginPixelLayer(painter: painter),
          )
        : CustomPaint(painter: painter, willChange: true);
    return Positioned.fill(child: IgnorePointer(child: child));
  }

  PluginRingPainter? _ring(List v) {
    if (v.length != 9 && !(v.length == 10 && v[9] == 'msaa4') ||
        v[5] is! int ||
        !v.sublist(1, 5).every((n) => n is num && n.isFinite)) {
      return null;
    }
    return PluginRingPainter(
      center: Offset(
        _number(v[1], 0, -8192, 8192),
        _number(v[2], 0, -8192, 8192),
      ),
      radius: _number(v[3], 0, 0, 8192),
      stroke: _number(v[4], 1, 0, 512),
      color: v[5],
      segments: _number(v[6], 60, 3, 256).toInt(),
      feather: _number(v[7], 0, 0, 128),
      blend: v[8] == 'add' ? BlendMode.plus : BlendMode.srcOver,
    );
  }

  PluginSpritePainter? _sampledArtwork(
    List layer,
    PluginArtworkSource? source, {
    PluginSpritePaintBuffer? buffer,
    int? frameToken,
  }) {
    final program = PluginCanvasPixels.spritePlanes;
    if (source == null ||
        program == null ||
        !layer.sublist(1, 5).every((v) => v is num && v.isFinite)) {
      return null;
    }
    final x = _number(layer[1], 0, -8192, 8192);
    final y = _number(layer[2], 0, -8192, 8192);
    final w = _number(layer[3], 0, 0, 8192);
    final h = _number(layer[4], 0, 0, 8192);
    if (w == 0 || h == 0) return null;
    final flipped = layer[7] == true;
    final tint = 0xffffff | ((_number(layer[6], 1, 0, 1) * 255).round() << 24);
    return PluginSpritePainter(
      source.planes,
      [
        [
          0,
          flipped ? source.height : 0,
          source.width,
          flipped ? -source.height : source.height,
          x,
          y,
          x + w,
          y,
          x + w,
          y + h,
          x,
          y + h,
          tint,
        ],
      ],
      BlendMode.srcOver,
      vertexGrid,
      source.height,
      program,
      null,
      rasterScale,
      true,
      true,
      buffer,
      frameToken,
    );
  }

  Widget? _layer(
    BuildContext context,
    List v,
    PluginArtworkSource? source,
    int index,
    _SceneLayerCache cache,
  ) {
    if (v.isEmpty) return null;
    final cacheable = v.first == 'composite' || v.first == 'tileMasks';
    if (cacheable) {
      final cached = cache.lookup(
        index: index,
        layer: v,
        textureImages: _cacheTextureImages(v),
        rasterScale: rasterScale,
        vertexGrid: vertexGrid,
        coverUrl: coverUrl,
        coverProvider: coverProvider,
        artworkSource: _cacheArtworkSource(v, source),
      );
      if (cached != null) return cached;
    }
    Widget? cacheStatic(Widget? widget) {
      if (widget == null || !cacheable) return widget;
      cache.store(
        index: index,
        layer: v,
        textureImages: _cacheTextureImages(v),
        rasterScale: rasterScale,
        vertexGrid: vertexGrid,
        coverUrl: coverUrl,
        coverProvider: coverProvider,
        artworkSource: _cacheArtworkSource(v, source),
        widget: widget,
      );
      return widget;
    }

    if (v.first == 'glyphs' && v.length == 4) {
      final atlas = textures[v[1]];
      if (atlas == null) return null;
      return Positioned.fill(
        child: IgnorePointer(
          child: PluginPixelLayer(
            painter: PluginCanvasPixels.glyphs(
              v,
              atlas,
              rasterScale,
              vertexGrid,
            ),
          ),
        ),
      );
    }
    if (v.first == 'composite' && v.length >= 8) {
      final base = textures[v[1]], top = textures[v[3]];
      if (base == null || top == null) return null;
      Widget composite(ui.Image? mapped) => PluginPixelLayer(
        painter: PluginCanvasPixels.composite(
          v,
          mapped ?? base,
          top,
          rasterScale,
          vertexGrid,
        ),
      );
      final mapping = v.length > 8 ? v[8] : null;
      final item = mapping is List
          ? _mappedArtwork(mapping, source, builder: composite)
          : null;
      return cacheStatic(
        Positioned.fill(
          child: RepaintBoundary(
            child: IgnorePointer(child: item ?? composite(null)),
          ),
        ),
      );
    }
    if (v.first == 'tileMasks' && v.length == 5) {
      final atlas = textures[v[1]];
      if (atlas == null) return null;
      return cacheStatic(
        Positioned.fill(
          child: RepaintBoundary(
            child: IgnorePointer(
              child: PluginPixelLayer(
                painter: PluginCanvasPixels.masks(v, atlas, vertexGrid),
              ),
            ),
          ),
        ),
      );
    }
    if (v[0] == 'sprites') {
      final painter = _sprites(
        v,
        buffer: cache.spriteBuffer(_spriteBufferKey(index, 0)),
        frameToken: cache.generation,
      );
      if (painter == null) return null;
      return _dynamicSpriteLayer(painter);
    }
    if (v[0] == 'gpuBatch') {
      final painter = _gpuBatch(v, index, cache);
      if (painter == null) return null;
      return _dynamicSpriteLayer(painter);
    }
    if (v[0] == 'mesh') {
      return Positioned.fill(child: IgnorePointer(child: mesh));
    }
    if (v[0] == 'ring') {
      final painter = _ring(v);
      if (painter == null) return null;
      return Positioned.fill(
        child: IgnorePointer(child: CustomPaint(painter: painter)),
      );
    }
    if (v.length < 6 || !v.sublist(1, 5).every((n) => n is num && n.isFinite)) {
      return null;
    }
    final w = _number(v[3], 0, 0, 8192);
    final h = _number(v[4], 0, 0, 8192);
    if (w == 0 || h == 0) return null;
    dynamic at(int i) => i < v.length ? v[i] : null;
    BorderRadius radius(dynamic r) =>
        BorderRadius.circular(_number(r, 0, 0, 512));
    Widget item;
    switch (v[0]) {
      case 'mappedArtwork':
        final mapped = _mappedArtwork([
          v[5],
          at(6),
          at(7),
          if (at(7) is! List) ...[at(8), at(9)],
        ], source);
        if (mapped == null) return null;
        item = mapped;
      case 'ellipse':
        final stroke = _number(at(6), 0, 0, 512);
        item = DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.all(Radius.elliptical(w / 2, h / 2)),
            color: stroke == 0 ? _color(v[5]) : null,
            border: stroke > 0
                ? Border.all(color: _color(v[5]), width: stroke)
                : null,
          ),
        );
      case 'rect':
        final gradient = _gradient(v[5]);
        item = DecoratedBox(
          decoration: BoxDecoration(
            color: gradient == null ? _color(v[5]) : null,
            gradient: gradient,
            borderRadius: radius(at(6)),
          ),
        );
      case 'text':
        if (v[5] is! String) return null;
        final align = switch (at(9)) {
          'left' => Alignment.centerLeft,
          'right' => Alignment.centerRight,
          _ => Alignment.center,
        };
        final gradient = _gradient(at(7));
        final glow = at(11);
        final families = _families(at(13));
        final style = TextStyle(
          inherit: false,
          fontFamily: families.firstOrNull ?? 'Roboto',
          fontFamilyFallback: families.length > 1 ? families.sublist(1) : null,
          color: gradient == null ? _color(at(7), 0xffffffff) : Colors.white,
          fontSize: _number(at(6), 16, 1, 256),
          height: 1,
          letterSpacing: _number(at(12), 0, -4, 20),
          fontWeight: _weight(at(8), 600),
          fontStyle: at(10) == true ? FontStyle.italic : FontStyle.normal,
        );
        Widget label(TextStyle style) => Text(
          v[5] as String,
          maxLines: 1,
          textScaler: TextScaler.noScaling,
          style: style,
        );
        Widget glyphs = label(style);
        if (gradient != null) {
          glyphs = ShaderMask(
            shaderCallback: gradient.createShader,
            blendMode: BlendMode.srcIn,
            child: glyphs,
          );
        }
        if (glow is int) {
          glyphs = Stack(
            alignment: Alignment.center,
            children: [
              ExcludeSemantics(
                child: RichText(
                  textScaler: TextScaler.noScaling,
                  maxLines: 1,
                  text: TextSpan(
                    text: v[5] as String,
                    style: style.copyWith(
                      color: Colors.transparent,
                      shadows: [
                        Shadow(color: Color(glow), blurRadius: 6),
                        Shadow(color: Color(glow), blurRadius: 12),
                      ],
                    ),
                  ),
                ),
              ),
              glyphs,
            ],
          );
        }
        item = Align(
          alignment: align,
          child: FittedBox(fit: BoxFit.scaleDown, child: glyphs),
        );
      case 'image':
      case 'artwork':
        final artwork = v[0] == 'artwork';
        final fill = at(8) == 'fill' || at(8) == 'sampled';
        final bytes = assets[v[5]];
        if (artwork &&
                coverProvider == null &&
                (coverUrl == null || coverUrl!.isEmpty) ||
            !artwork && bytes == null) {
          return null;
        }
        item = Image(
          image: artwork
              ? coverProvider ??
                    ArtworkImage.forSize(
                      coverUrl!,
                      logicalEdge: 320,
                      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                    )
              : ResizeImage.resizeIfNeeded(1200, null, MemoryImage(bytes!)),
          gaplessPlayback: true,
          fit: artwork && !fill ? BoxFit.cover : BoxFit.fill,
          filterQuality: artwork && fill
              ? FilterQuality.low
              : FilterQuality.medium,
          errorBuilder: (_, _, _) => const SizedBox.shrink(),
        );
        if (at(7) == true) item = Transform.flip(flipY: true, child: item);
        final opacity = _number(at(6), 1, 0, 1);
        if (opacity < 1) item = Opacity(opacity: opacity, child: item);
      case 'button':
        final id = v[5], label = at(6);
        if (id is! String || label is! String) return null;
        final enabled = at(12) != false;
        final caption = at(11) is String ? v[11] as String : label;
        final corners = radius(at(10));
        final families = _families(at(13));
        final control = Material(
          color: _color(at(7)),
          borderRadius: corners,
          child: InkWell(
            onTap: enabled ? () => onAction(id) : null,
            borderRadius: corners,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  caption,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    inherit: false,
                    fontFamily: families.firstOrNull,
                    fontFamilyFallback: families.length > 1
                        ? families.sublist(1)
                        : null,
                    height: 1,
                    fontSize: _number(at(9), 16, 1, 128),
                    fontWeight: _weight(at(14), 800),
                    color: _color(at(8), 0xffffffff),
                  ),
                ),
              ),
            ),
          ),
        );
        item = Semantics(
          button: true,
          label: label,
          enabled: enabled,
          excludeSemantics: true,
          onTap: enabled ? () => onAction(id) : null,
          child: Tooltip(
            message: label,
            excludeFromSemantics: true,
            child: Opacity(opacity: enabled ? 1 : .45, child: control),
          ),
        );
      default:
        return null;
    }
    return Positioned(
      left: _number(v[1], 0, -8192, 8192),
      top: _number(v[2], 0, -8192, 8192),
      width: w,
      height: h,
      child: v[0] == 'button' ? item : IgnorePointer(child: item),
    );
  }

  bool get _canLoadArtwork =>
      coverProvider is MemoryImage ||
      coverProvider is ArtworkImage ||
      coverProvider == null && (coverUrl?.isNotEmpty ?? false);

  Widget _stack(
    BuildContext context,
    PluginArtworkSource? source,
    _SceneLayerCache cache,
  ) {
    cache.begin();
    var children = <Widget>[];
    final runs = <PluginSamplePainter>[];
    void resolveSamples() {
      if (runs.isEmpty) return;
      final background = Stack(fit: StackFit.expand, children: children);
      children = [
        Positioned.fill(
          child: PluginSampledLayers(
            painters: List.of(runs),
            scale: rasterScale,
            child: background,
          ),
        ),
      ];
      runs.clear();
    }

    var index = 0;
    for (final v in layers.whereType<List>().take(512)) {
      final layerIndex = index++;
      if (v.isEmpty) continue;
      if (v.length > 8 &&
          v[0] == 'artwork' &&
          v[8] == 'sampled' &&
          _canLoadArtwork) {
        if (_sampledArtwork(
              v,
              source,
              buffer: cache.spriteBuffer(_spriteBufferKey(layerIndex, 0)),
              frameToken: cache.generation,
            )
            case final painter?) {
          runs.add(painter);
        }
        continue;
      }
      if (v.length == 4 &&
          v[0] == 'glyphs' &&
          (v[2] == 'straight-rgba8' || v[2] == 'coverage-ink-la8')) {
        final atlas = textures[v[1]];
        if (atlas != null) {
          final painter = PluginCanvasPixels.glyphs(
            v,
            atlas,
            rasterScale,
            vertexGrid,
          );
          if (painter != null) runs.add(painter);
        }
        continue;
      }
      if (PluginCanvasPixels.usesSpriteSamples(v)) {
        if (_sprites(
              v,
              buffer: cache.spriteBuffer(_spriteBufferKey(layerIndex, 0)),
              frameToken: cache.generation,
            )
            case final painter?) {
          runs.add(painter);
        }
        continue;
      }
      if (v[0] == 'gpuBatch') {
        for (final painter in _gpuBatchRuns(v, layerIndex, cache)) {
          if (painter.isSampled) {
            runs.add(painter);
          } else {
            resolveSamples();
            children.add(_dynamicSpriteLayer(painter));
          }
        }
        continue;
      }
      if (v.length == 10 && v[0] == 'ring' && v[9] == 'msaa4') {
        final ring = _ring(v), program = PluginCanvasPixels.sampleRing;
        if (ring != null && program != null) {
          runs.add(
            PluginSampledRingPainter(ring, rasterScale, vertexGrid, program),
          );
          continue;
        }
      }
      resolveSamples();
      if (_layer(context, v, source, layerIndex, cache) case final child?) {
        children.add(child);
      }
    }
    resolveSamples();
    final result = Stack(fit: StackFit.expand, children: children);
    cache.end();
    return result;
  }
}

class _PluginCanvasSceneState extends State<PluginCanvasScene> {
  final _cache = _SceneLayerCache();

  @override
  Widget build(BuildContext context) => widget._buildScene(context, _cache);

  @override
  void dispose() {
    _cache.dispose();
    super.dispose();
  }
}
