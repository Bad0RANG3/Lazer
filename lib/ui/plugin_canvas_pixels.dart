import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

bool _deepCanvasValueEquals(Object? left, Object? right) {
  if (identical(left, right)) return true;
  if (left is List && right is List) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (!_deepCanvasValueEquals(left[index], right[index])) return false;
    }
    return true;
  }
  return left == right;
}

/// Built-in canvas programs. Plugin packages supply only textures and numbers.
abstract final class PluginCanvasPixels {
  static const gpuBatchVersion = 1;

  @visibleForTesting
  static bool debugSimulateProfileMode = false;

  static bool get _mobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  // Also controls packedSpriteVersion negotiation in PluginCanvasPage.
  static bool get useGpuFastPath =>
      !kIsWeb &&
      (kReleaseMode ||
          kProfileMode ||
          kDebugMode && debugSimulateProfileMode) &&
      (defaultTargetPlatform == TargetPlatform.windows || _mobile);

  static bool get useMobileGpuFastPath => useGpuFastPath && _mobile;

  static final _programs = <String, ui.FragmentProgram>{};
  static final _loads = <String, Future<void>>{};
  static const _assets = {
    'composite': 'shaders/canvas_composite.frag',
    'tileMasks': 'shaders/canvas_tile_mask.frag',
    'glyphs': 'shaders/canvas_glyphs.frag',
    'sampleResolve': 'shaders/canvas_sample_resolve.frag',
    'sampleRing': 'shaders/canvas_ring.frag',
    'spritePlanes': 'shaders/canvas_sprite_planes.frag',
  };
  static ui.FragmentProgram? get spritePlanes => _programs['spritePlanes'];
  static ui.FragmentProgram? get sampleRing => _programs['sampleRing'];

  static bool isSpriteCoverageLayer(List layer) =>
      layer.length == 6 && layer[0] == 'sprites' && layer[5] == 'msaa4' ||
      layer.length == 7 &&
          layer[0] == 'sprites' &&
          layer[5] == 'msaa4' &&
          layer[6] == 'tl-br';

  static bool usesSpriteSamples(List layer) {
    return isSpriteCoverageLayer(layer) && !useGpuFastPath;
  }

  static bool isGpuBatch(List layer) =>
      layer.length == 3 &&
      layer[0] == 'gpuBatch' &&
      layer[1] == gpuBatchVersion &&
      layer[2] is List;

  static List<List> gpuBatchLayers(List layer) {
    if (!isGpuBatch(layer)) return const [];
    return [
      for (final child in (layer[2] as List).take(512).whereType<List>())
        if (child.isNotEmpty && child[0] == 'sprites') child,
    ];
  }

  static Iterable<List> drawableLayers(List layers) sync* {
    var remaining = 2048;
    for (final layer in layers.take(512).whereType<List>()) {
      if (isGpuBatch(layer)) {
        for (final child in gpuBatchLayers(layer)) {
          yield child;
          if (--remaining == 0) return;
        }
      } else {
        yield layer;
        if (--remaining == 0) return;
      }
    }
  }

  static Future<void> prepare(Object? layers) async {
    if (layers is! List) return;
    final direct = useGpuFastPath;
    if (_programs.length == _assets.length ||
        direct &&
            _programs.length == _assets.length - 1 &&
            !_programs.containsKey('sampleResolve')) {
      return;
    }
    final needed = <String>{};
    for (final layer in drawableLayers(layers)) {
      if (layer.isEmpty) continue;
      final kind = layer.first;
      final ring = kind == 'ring' && layer.length == 10 && layer[9] == 'msaa4';
      final artwork =
          kind == 'artwork' && layer.length > 8 && layer[8] == 'sampled';
      if (!direct &&
          (ring ||
              artwork ||
              usesSpriteSamples(layer) ||
              kind == 'glyphs' &&
                  layer.length == 4 &&
                  layer[2] == 'straight-rgba8')) {
        needed.add('sampleResolve');
      }
      if (ring) {
        needed.add('sampleRing');
      } else if (_assets.containsKey(kind)) {
        needed.add(kind as String);
      } else if (artwork ||
          kind == 'sprites' &&
              layer.length >= 5 &&
              (layer[4] is int || layer[4] is List)) {
        needed.add('spritePlanes');
      }
    }
    for (final name in needed) {
      if (_programs.containsKey(name)) continue;
      await (_loads[name] ??= ui.FragmentProgram.fromAsset(_assets[name]!)
          .then<void>((value) {
            _programs[name] = value;
          })
          .whenComplete(() {
            _loads.remove(name);
          }));
    }
  }

  static PluginPixelPainter? composite(
    List layer,
    ui.Image base,
    ui.Image top, [
    double rasterScale = 1,
    double grid = 0,
  ]) {
    final program = _programs['composite'];
    if (program == null || layer.length < 8) return null;
    final baseRect = _rect(layer[2]), topRect = _rect(layer[4]);
    final h = layer[5], brightness = layer[6], opacity = layer[7];
    if (baseRect == null ||
        topRect == null ||
        h is! int ||
        h < 1 ||
        h + (h + 2) ~/ 3 != top.height ||
        brightness is! num ||
        !brightness.isFinite ||
        opacity is! num ||
        !opacity.isFinite) {
      return null;
    }
    return _CompositePainter(
      program,
      base,
      top,
      baseRect,
      topRect,
      h,
      brightness.clamp(0, 1).toDouble(),
      opacity.clamp(0, 1).toDouble(),
      rasterScale,
      grid,
      layer.length > 9 && layer[9] is List ? layer[9] : const [],
    );
  }

  static PluginPixelPainter? masks(List layer, ui.Image atlas, double grid) {
    final program = _programs['tileMasks'];
    if (program == null || layer.length != 5 || layer[4] is! List) return null;
    final header = layer[2], tile = layer[3];
    if (header is! int ||
        header < 1 ||
        header >= atlas.height ||
        tile is! int ||
        tile < 1 ||
        tile > 256 ||
        tile + 2 > atlas.width) {
      return null;
    }
    return _MaskPainter(program, atlas, header, tile, layer[4], grid);
  }

  static PluginGlyphPainter? glyphs(
    List layer,
    ui.Image atlas,
    double scale,
    double grid,
  ) {
    final program = _programs['glyphs'];
    if (program == null ||
        layer.length != 4 ||
        layer[3] is! List ||
        scale <= 0) {
      return null;
    }
    return PluginGlyphPainter(
      program,
      atlas,
      scale,
      grid,
      layer[3],
      layer[2] == 'straight' || layer[2] == 'straight-rgba8',
      coverageInk: layer[2] == 'coverage-ink-la8',
    );
  }

  static Rect? _rect(Object? v) {
    if (v is! List ||
        v.length != 4 ||
        !v.every((n) => n is num && n.isFinite && n.abs() <= 65536) ||
        v[2] <= 0 ||
        v[3] <= 0) {
      return null;
    }
    return Rect.fromLTWH(
      v[0].toDouble(),
      v[1].toDouble(),
      v[2].toDouble(),
      v[3].toDouble(),
    );
  }
}

/// CanvasKit retains uniform memory until the recorded picture is replayed.
/// Keep each draw's shader alive for as long as its painted layer is displayed.
abstract class PluginPixelPainter extends CustomPainter {
  final _recorded = <ui.FragmentShader>[];

  void beginDraw() {
    if (_recorded.isEmpty) return;
    final previous = List.of(_recorded);
    _recorded.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final shader in previous) {
        shader.dispose();
      }
    });
  }

  void finishDraw(ui.FragmentShader shader) {
    if (kIsWeb) {
      _recorded.add(shader);
    } else {
      shader.dispose();
    }
  }

  void dispose() {
    for (final shader in _recorded) {
      shader.dispose();
    }
    _recorded.clear();
  }
}

class PluginPixelLayer extends StatefulWidget {
  const PluginPixelLayer({super.key, required this.painter});
  final PluginPixelPainter? painter;

  @override
  State<PluginPixelLayer> createState() => _PluginPixelLayerState();
}

class _PluginPixelLayerState extends State<PluginPixelLayer> {
  ui.Image? _backdrop;
  _CompositePainter? _recordedPainter;
  Size? _recordedSize;
  int _generation = 0;

  void _clearBackdrop() {
    _generation++;
    _recordedPainter = null;
    _recordedSize = null;
    _backdrop?.dispose();
    _backdrop = null;
  }

  @override
  void didUpdateWidget(PluginPixelLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.painter, next = widget.painter;
    if (_recordedPainter != null &&
        (next is! _CompositePainter || next.shouldRepaint(_recordedPainter!))) {
      _clearBackdrop();
    }
    if (!kIsWeb || old == null || identical(old, next)) return;
    if (next != null &&
        next.runtimeType == old.runtimeType &&
        !next.shouldRepaint(old)) {
      next._recorded.addAll(old._recorded);
      old._recorded.clear();
    } else {
      _retire(old);
    }
  }

  void _retire(PluginPixelPainter? painter) {
    if (painter == null || !kIsWeb) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => painter.dispose());
  }

  @override
  void dispose() {
    _clearBackdrop();
    _retire(widget.painter);
    super.dispose();
  }

  // A single full-screen composite contains many texture samples. A repaint
  // boundary retains the display list, but the GPU may still replay it.
  Future<void> _cacheBackdrop(_CompositePainter painter, Size size) async {
    _clearBackdrop();
    _recordedSize = size;
    _recordedPainter = painter;
    final generation = _generation;
    final scale = painter.rasterScale;
    if (!scale.isFinite || scale <= 0 || !size.isFinite || size.isEmpty) return;
    final width = (size.width * scale).ceil();
    final height = (size.height * scale).ceil();
    final mobile = PluginCanvasPixels.useMobileGpuFastPath;
    final maxEdge = mobile ? 4096 : 8192;
    final maxPixels = (mobile ? 4 : 8) * 1024 * 1024;
    if (width > maxEdge || height > maxEdge || width * height > maxPixels) {
      return;
    }
    // Let an in-progress resize or transition invalidate this request first.
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted || generation != _generation) return;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(scale);
    painter.paint(canvas, size);
    final picture = recorder.endRecording();
    try {
      final result = await picture.toImage(width, height);
      if (!mounted || generation != _generation) {
        result.dispose();
        return;
      }
      setState(() => _backdrop = result);
    } catch (_) {
      // Continue painting the live shader when an offscreen image is unavailable.
    } finally {
      picture.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final painter = widget.painter;
    if (PluginCanvasPixels.useGpuFastPath &&
        painter is _CompositePainter &&
        painter.opacity == 1) {
      return LayoutBuilder(
        builder: (context, constraints) {
          if (_recordedSize != constraints.biggest) {
            _cacheBackdrop(painter, constraints.biggest);
          }
          final image = _backdrop;
          if (image == null) return CustomPaint(painter: painter);
          return RawImage(
            image: image,
            alignment: Alignment.topLeft,
            scale: painter.rasterScale,
            fit: BoxFit.none,
            filterQuality: FilterQuality.none,
          );
        },
      );
    }
    return CustomPaint(
      painter: painter,
      isComplex: PluginCanvasPixels.useGpuFastPath && painter is _MaskPainter,
    );
  }
}

abstract class PluginSamplePainter extends PluginPixelPainter {
  Rect? deviceBounds(Size size);
  void paintSamples(Canvas canvas, Size size, {required bool interleaved});

  @override
  void paint(Canvas canvas, Size size) =>
      paintSamples(canvas, size, interleaved: false);
}

class PluginGlyphPainter extends PluginSamplePainter {
  PluginGlyphPainter(
    this.program,
    this.atlas,
    this.scale,
    this.grid,
    this.glyphs,
    this.straight, {
    this.coverageInk = false,
  });
  final ui.FragmentProgram program;
  final ui.Image atlas;
  final double scale, grid;
  final List glyphs;
  final bool straight;
  final bool coverageInk;

  @override
  Rect? deviceBounds(Size size) {
    Rect? bounds;
    for (final q in glyphs.take(512).whereType<List>()) {
      if (q.length < 8 ||
          !q
              .skip(4)
              .take(4)
              .every((v) => v is num && v.isFinite && v.abs() <= 65536)) {
        continue;
      }
      final rect = Rect.fromLTRB(
        q[4] * scale,
        q[5] * scale,
        q[6] * scale,
        q[7] * scale,
      );
      if (!rect.isEmpty) bounds = bounds?.expandToInclude(rect) ?? rect;
    }
    return bounds;
  }

  @override
  void paintSamples(Canvas canvas, Size size, {required bool interleaved}) {
    beginDraw();
    double snap(double n) => grid > 0 ? (n * grid).round() / grid : n;
    for (final q in glyphs.take(512)) {
      if (q is! List ||
          (q.length != 8 && q.length != 9 && q.length != 10) ||
          !q.take(8).every((v) => v is num && v.isFinite && v.abs() <= 65536)) {
        continue;
      }
      final source = Rect.fromLTWH(
        q[0].toDouble(),
        q[1].toDouble(),
        q[2].toDouble(),
        q[3].toDouble(),
      );
      final rect = Rect.fromLTRB(
        snap(q[4].toDouble()),
        snap(q[5].toDouble()),
        snap(q[6].toDouble()),
        snap(q[7].toDouble()),
      );
      if (rect.isEmpty ||
          source.isEmpty ||
          source.left < 0 ||
          source.top < 0 ||
          source.right > atlas.width ||
          source.bottom > atlas.height) {
        continue;
      }
      final color = Color(q.length >= 9 && q[8] is int ? q[8] : 0xffffffff);
      final original = q.length == 10 ? q[9] : null;
      if (original != null &&
          (original is! List ||
              original.length != 4 ||
              !original.every((v) => v is int && v >= 0 && v <= 16384) ||
              original[0] + source.width > original[2] ||
              original[1] + source.height > original[3])) {
        continue;
      }
      double pixel(double edge) =>
          grid > 0 ? (edge * grid).round() * (scale / grid) : edge * scale;
      final values = [
        pixel(rect.left),
        pixel(rect.top),
        pixel(rect.right),
        pixel(rect.bottom),
        source.left,
        source.top,
        source.width,
        source.height,
        atlas.width.toDouble(),
        atlas.height.toDouble(),
        scale,
        color.r,
        color.g,
        color.b,
        color.a,
        coverageInk ? 2.0 : (straight ? 1.0 : 0.0),
        interleaved ? 1.0 : 0.0,
        for (final n in original as List? ?? const [0, 0, 0, 0])
          (n as int).toDouble(),
      ];
      final shader = program.fragmentShader();
      for (var i = 0; i < values.length; i++) {
        shader.setFloat(i, values[i]);
      }
      shader.setImageSampler(0, atlas, filterQuality: FilterQuality.low);
      canvas.drawRect(
        rect.inflate(1 / scale),
        Paint()
          ..isAntiAlias = false
          ..shader = shader,
      );
      finishDraw(shader);
    }
  }

  @override
  bool shouldRepaint(PluginGlyphPainter old) =>
      atlas != old.atlas ||
      scale != old.scale ||
      grid != old.grid ||
      glyphs != old.glyphs ||
      straight != old.straight ||
      coverageInk != old.coverageInk;
}

/// Adjacent primitives share four RGBA8 samples until the end of the batch.
/// The backing surface covers their visible bounds and one physical pixel of fringe.
class PluginSampledLayers extends SingleChildRenderObjectWidget {
  const PluginSampledLayers({
    super.key,
    required super.child,
    required this.painters,
    required this.scale,
  });
  final List<PluginSamplePainter> painters;
  final double scale;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _SampledRender(painters, scale);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _SampledRender).update(painters, scale);
}

class _SampledRender extends RenderProxyBox {
  _SampledRender(this.painters, this.scale);
  List<PluginSamplePainter> painters;
  double scale;
  ui.Image? backdrop, samples;
  ui.FragmentShader? resolve;

  @override
  bool get alwaysNeedsCompositing => true;

  void update(List<PluginSamplePainter> next, double newScale) {
    final previous = painters;
    painters = next;
    scale = newScale;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final painter in previous) {
        painter.dispose();
      }
    });
    markNeedsPaint();
  }

  void _retireImages() {
    final oldBackdrop = backdrop, oldSamples = samples, oldResolve = resolve;
    backdrop = samples = null;
    resolve = null;
    if (oldBackdrop != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        oldResolve?.dispose();
        oldSamples?.dispose();
        oldBackdrop.dispose();
      });
    }
  }

  @override
  void dispose() {
    _retireImages();
    for (final painter in painters) {
      painter.dispose();
    }
    super.dispose();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;
    _retireImages();
    if (PluginCanvasPixels.useGpuFastPath) {
      layer = null;
      context.paintChild(child!, offset);
      final canvas = context.canvas;
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      for (final run in painters) {
        run.paint(canvas, size);
      }
      canvas.restore();
      return;
    }
    Rect? area;
    for (final run in painters) {
      if (run.deviceBounds(size) case final bounds?) {
        area = area?.expandToInclude(bounds) ?? bounds;
      }
    }
    area = area
        ?.inflate(1)
        .intersect(
          Rect.fromLTWH(0, 0, size.width * scale, size.height * scale),
        );
    if (area == null || area.isEmpty) {
      layer = null;
      context.paintChild(child!, offset);
      return;
    }
    final x = area.left.floor(), y = area.top.floor();
    final w = area.right.ceil() - x, h = area.bottom.ceil() - y;
    final program = PluginCanvasPixels._programs['sampleResolve'];
    if (program == null || w > 4096 || h > 4096 || w * h > 4 * 1024 * 1024) {
      layer = null;
      context.paintChild(child!, offset);
      final canvas = context.canvas;
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      for (final run in painters) {
        run.paint(canvas, size);
      }
      canvas.restore();
      return;
    }
    final region = Rect.fromLTWH(x / scale, y / scale, w / scale, h / scale);
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRect(region.intersect(Offset.zero & size));
    final base = OffsetLayer(offset: offset);
    layer = context.pushClipPath(
      true,
      offset,
      Offset.zero & size,
      outside,
      (sub, _) => sub.pushLayer(
        base,
        (content, _) => content.paintChild(child!, Offset.zero),
        Offset.zero,
      ),
      clipBehavior: Clip.hardEdge,
      oldLayer: layer as ClipPathLayer?,
    );
    backdrop = base.toImageSync(region, pixelRatio: scale);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(2);
    final tile = Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble());
    final copy = Paint()
      ..isAntiAlias = false
      ..blendMode = BlendMode.src;
    canvas.drawImage(backdrop!, Offset.zero, copy);
    canvas.translate(-x.toDouble(), -y.toDouble());
    canvas.scale(scale);
    for (final run in painters) {
      run.paintSamples(canvas, size, interleaved: true);
    }
    final picture = recorder.endRecording();
    try {
      samples = picture.toImageSync(w * 2, h * 2);
    } finally {
      picture.dispose();
    }
    resolve = program.fragmentShader()
      ..setFloat(0, w.toDouble())
      ..setFloat(1, h.toDouble())
      ..setImageSampler(0, samples!);
    final output = context.canvas;
    output.save();
    output.translate(offset.dx + region.left, offset.dy + region.top);
    output.scale(1 / scale);
    output.drawRect(
      tile,
      Paint()
        ..isAntiAlias = false
        ..shader = resolve,
    );
    output.restore();
  }
}

class _CompositePainter extends PluginPixelPainter {
  _CompositePainter(
    this.program,
    this.base,
    this.top,
    this.baseRect,
    this.topRect,
    this.topHeight,
    this.brightness,
    this.opacity,
    this.rasterScale,
    this.grid,
    this.projection,
  );
  final ui.FragmentProgram program;
  final ui.Image base, top;
  final Rect baseRect, topRect;
  final int topHeight;
  final double brightness, opacity;
  final double rasterScale, grid;
  final List projection;
  static const _uncropped = <double>[0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 0, 0];

  // Calculate the original quad in device pixels before cropping the texture.
  List<double> _plane(Object? data, Rect crop, int w, int h) {
    if (data is! List ||
        data.length != 6 ||
        !data.every((v) => v is int && v >= 0 && v <= 65536) ||
        data[0] < data[2] ||
        data[1] < data[3] ||
        data[2] < data[4] + w ||
        data[3] < data[5] + h ||
        rasterScale <= 0 ||
        !rasterScale.isFinite) {
      return _uncropped;
    }
    final dx = crop.width / w, dy = crop.height / h;
    final x = crop.left - data[4] * dx, y = crop.top - data[5] * dy;
    double pixel(double v) =>
        (grid > 0 ? (v * grid).round() / grid : v) * rasterScale;
    final l = pixel(x), r = pixel(x + data[2] * dx);
    final t = pixel(y), b = pixel(y + data[3] * dy);
    final u = (data[2] as int) / (data[0] as int),
        v = (data[3] as int) / (data[1] as int);
    if (r <= l || b <= t) return _uncropped;
    return [
      l,
      t,
      r,
      b,
      u / (r - l),
      v / (b - t),
      u,
      v,
      for (final i in [0, 1, 4, 5]) (data[i] as int).toDouble(),
    ];
  }

  @override
  void paint(Canvas canvas, Size size) {
    beginDraw();
    final shader = program.fragmentShader();
    final values = [
      baseRect.left,
      baseRect.top,
      baseRect.width,
      baseRect.height,
      topRect.left,
      topRect.top,
      topRect.width,
      topRect.height,
      base.width.toDouble(),
      base.height.toDouble(),
      top.width.toDouble(),
      topHeight.toDouble(),
      brightness,
      opacity,
      rasterScale,
      ..._plane(
        projection.length == 2 ? projection[0] : null,
        baseRect,
        base.width,
        base.height,
      ),
      ..._plane(
        projection.length == 2 ? projection[1] : null,
        topRect,
        top.width,
        topHeight,
      ),
    ];
    for (var i = 0; i < values.length; i++) {
      shader.setFloat(i, values[i]);
    }
    shader.setImageSampler(0, base);
    shader.setImageSampler(1, top);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
    finishDraw(shader);
  }

  @override
  bool shouldRepaint(_CompositePainter old) =>
      base != old.base ||
      top != old.top ||
      baseRect != old.baseRect ||
      topRect != old.topRect ||
      topHeight != old.topHeight ||
      brightness != old.brightness ||
      opacity != old.opacity ||
      rasterScale != old.rasterScale ||
      grid != old.grid ||
      !_deepCanvasValueEquals(projection, old.projection);
}

class _MaskPainter extends PluginPixelPainter {
  _MaskPainter(
    this.program,
    this.atlas,
    this.header,
    this.tile,
    this.masks,
    this.grid,
  );
  final ui.FragmentProgram program;
  final ui.Image atlas;
  final int header, tile;
  final List masks;
  final double grid;

  @override
  void paint(Canvas canvas, Size size) {
    beginDraw();
    for (final m in masks.take(256)) {
      if (m is! List || m.length != 6) continue;
      final bounds = PluginCanvasPixels._rect(m[0]);
      final start = m[1], w = m[2], h = m[3], argb = m[4], alpha = m[5];
      if (bounds == null ||
          start is! int ||
          start < 0 ||
          w is! int ||
          w < 1 ||
          w > 8192 ||
          h is! int ||
          h < 1 ||
          h > 8192 ||
          start + ((w + tile - 1) ~/ tile) * ((h + tile - 1) ~/ tile) >
              header * atlas.width ||
          argb is! int ||
          alpha is! num ||
          !alpha.isFinite) {
        continue;
      }
      double snap(double n) => grid > 0 ? (n * grid).round() / grid : n;
      final rect = Rect.fromLTRB(
        snap(bounds.left),
        snap(bounds.top),
        snap(bounds.right),
        snap(bounds.bottom),
      );
      if (rect.isEmpty) continue;
      final color = Color(argb);
      final values = [
        rect.left,
        rect.top,
        rect.width,
        rect.height,
        w.toDouble(),
        h.toDouble(),
        atlas.width.toDouble(),
        atlas.height.toDouble(),
        header.toDouble(),
        start.toDouble(),
        tile.toDouble(),
        color.r,
        color.g,
        color.b,
        color.a * alpha.clamp(0, 1),
      ];
      // Each recorded draw owns a separate set of uniforms.
      final shader = program.fragmentShader();
      for (var i = 0; i < values.length; i++) {
        shader.setFloat(i, values[i]);
      }
      shader.setImageSampler(0, atlas, filterQuality: FilterQuality.low);
      canvas.drawRect(
        rect,
        Paint()
          ..isAntiAlias = false
          ..shader = shader,
      );
      finishDraw(shader);
    }
  }

  @override
  bool shouldRepaint(_MaskPainter old) =>
      atlas != old.atlas ||
      header != old.header ||
      tile != old.tile ||
      !_deepCanvasValueEquals(masks, old.masks) ||
      grid != old.grid;
}
