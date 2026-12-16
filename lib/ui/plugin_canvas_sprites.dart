import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../plugins/plugin_package.dart' show canvasTexturePixels;
import 'plugin_canvas_pixels.dart';

part 'plugin_canvas_geometry.dart';

/// One native-resolution texture per package file, including shared aliases.
class PluginCanvasTextures {
  final images = <String, ui.Image>{};
  final spriteTextures = <String, ui.Image>{};
  final _inline = <String>{};
  // Aliases share the resolved texture. Remember a failed allocation so
  // subsequent frames can immediately use the live shader.
  final _mobilePlanes = <(ui.Image, String), ui.Image?>{};
  static const _maxAtlasPixels = 4 * 1024 * 1024;
  static const _maxMobilePixels = 12 * 1024 * 1024;
  int _mobilePixels = 0;
  int _epoch = 0;
  static const _png = 'data:image/png;base64,';

  static String spriteKey(String name, Object format) =>
      format is int ? '$name|$format' : '$name|${jsonEncode(format)}';

  /// Decode a page's generated glyph masks before publishing its next frame.
  Future<void> prepareGlyphs(Object? layers) async {
    final epoch = ++_epoch;
    final keep = <String>{};
    if (layers is List) {
      for (final layer in layers.take(512).whereType<List>()) {
        if (layer.length != 4 || layer[0] != 'glyphs') continue;
        final source = layer[1];
        if (source is String && source.startsWith(_png)) keep.add(source);
      }
    }
    if (keep.length > 16) throw const FormatException('Too many glyph images');
    final fresh = <String, ui.Image>{};
    var totalPixels = 0;
    try {
      for (final source in keep) {
        final existing = images[source];
        if (source.length > 256 * 1024) {
          throw const FormatException('Glyph image too large');
        }
        final bytes = existing == null
            ? base64Decode(source.substring(_png.length))
            : null;
        totalPixels += bytes == null
            ? existing!.width * existing.height
            : canvasTexturePixels(bytes);
        if (totalPixels > 2 * 1024 * 1024) {
          throw const FormatException('Glyph images too large');
        }
        if (bytes != null) {
          final codec = await ui.instantiateImageCodec(bytes);
          try {
            fresh[source] = (await codec.getNextFrame()).image;
          } finally {
            codec.dispose();
          }
          if (epoch != _epoch) return;
        }
      }
      final retired = [
        for (final key in _inline.difference(keep)) images.remove(key)!,
      ];
      images.addAll(fresh);
      fresh.clear();
      _inline
        ..clear()
        ..addAll(keep);
      if (retired.isNotEmpty) {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          for (final image in retired) {
            image.dispose();
          }
        });
      }
      if (PluginCanvasPixels.useGpuFastPath) {
        await _prepareSpriteTextures(layers, epoch);
      }
    } finally {
      for (final image in fresh.values) {
        image.dispose();
      }
    }
  }

  Future<void> _prepareSpriteTextures(Object? layers, int epoch) async {
    if (layers is! List) return;
    final mobile = PluginCanvasPixels.useMobileGpuFastPath;
    if (mobile && PluginCanvasPixels.spritePlanes == null) return;
    final pending = <String, ui.Image>{};
    final planes = <(ui.Image, String), ui.Image?>{};
    var pixels = _mobilePixels;
    try {
      for (final layer in PluginCanvasPixels.drawableLayers(layers)) {
        if (layer.length < 5 ||
            layer[0] != 'sprites' ||
            layer[1] is! String ||
            layer[4] is! int && layer[4] is! List) {
          continue;
        }
        final format = layer[4];
        if (!mobile &&
            format is List &&
            PluginCanvasPixels.isSpriteCoverageLayer(layer)) {
          continue;
        }
        final name = layer[1] as String;
        if (_inline.contains(name)) continue;
        final key = spriteKey(name, format);
        if (spriteTextures.containsKey(key) || pending.containsKey(key)) {
          continue;
        }
        final source = images[name];
        if (source == null) continue;
        final ui.Image? resolved;
        final planeKey = (source, spriteKey('', format));
        if (mobile) {
          if (_mobilePlanes.containsKey(planeKey)) {
            final cached = _mobilePlanes[planeKey];
            if (cached != null) spriteTextures[key] = cached;
            continue;
          }
          if (planes.containsKey(planeKey)) {
            final cached = planes[planeKey];
            if (cached != null) pending[key] = cached;
            continue;
          }
          if (format is int) {
            final area = source.width * format;
            if (format <= 0 ||
                format + (format + 2) ~/ 3 != source.height ||
                area > _maxAtlasPixels ||
                pixels + area > _maxMobilePixels) {
              continue;
            }
            resolved = await _resolveMobilePlane(source, format);
          } else {
            final layout = PluginSpriteTileLayout.parse(format, source);
            if (layout == null ||
                pixels + layout.width * layout.height > _maxMobilePixels) {
              continue;
            }
            // A multi-byte tile index must never be linearly filtered. Resolve
            // it with integer addressing once, then batch HUD quads normally.
            resolved = await _resolveSpriteTexture(source, format);
          }
        } else {
          resolved = await _resolveSpriteTexture(source, format);
        }
        if (epoch != _epoch) {
          resolved?.dispose();
          return;
        }
        if (mobile) {
          planes[planeKey] = resolved;
          if (resolved != null) pixels += resolved.width * resolved.height;
        }
        if (resolved != null) pending[key] = resolved;
      }
      spriteTextures.addAll(pending);
      _mobilePlanes.addAll(planes);
      _mobilePixels = pixels;
      pending.clear();
    } finally {
      if (pending.isNotEmpty) {
        for (final image in pending.values.toSet()) {
          image.dispose();
        }
      }
    }
  }

  // Impeller can bind ImageShader directly for drawVertices. Resolve the
  // coverage rows at texel centers once, without reading the atlas into Dart.
  Future<ui.Image?> _resolveMobilePlane(ui.Image source, int height) async {
    final program = PluginCanvasPixels.spritePlanes;
    if (program == null) return null;
    final shader = _spriteShader(
      program,
      source,
      source.width.toDouble(),
      height.toDouble(),
      null,
      (1.0, 1.0, 1.0, 1.0),
    );
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, source.width.toDouble(), height.toDouble()),
      Paint()
        ..isAntiAlias = false
        ..blendMode = BlendMode.src
        ..shader = shader,
    );
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(source.width, height);
    } catch (_) {
      // Keep the live plane shader available on constrained devices.
      return null;
    } finally {
      picture.dispose();
      shader.dispose();
    }
  }

  Future<ui.Image?> _resolveSpriteTexture(
    ui.Image source,
    Object format,
  ) async {
    final tileLayout = format is List
        ? PluginSpriteTileLayout.parse(format, source)
        : null;
    if (format is List && tileLayout == null) return null;
    final width = source.width;
    final height = switch (format) {
      int value when value > 0 && value + (value + 2) ~/ 3 == source.height =>
        value,
      List _ when tileLayout != null => tileLayout.height,
      _ => 0,
    };
    final logicalWidth = tileLayout?.width ?? width;
    if (logicalWidth <= 0 ||
        height <= 0 ||
        logicalWidth * height >
            (PluginCanvasPixels.useMobileGpuFastPath
                ? 6 * 1024 * 1024
                : _maxAtlasPixels)) {
      return null;
    }
    final pixels = await source.toByteData(
      format: ui.ImageByteFormat.rawStraightRgba,
    );
    if (pixels == null) return null;
    final input = pixels.buffer.asUint8List(
      pixels.offsetInBytes,
      pixels.lengthInBytes,
    );
    final output = await compute(_unpackAtlas, (
      input,
      width,
      height,
      tileLayout,
    ));
    if (output == null) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(output);
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: logicalWidth,
      height: height,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    try {
      final codec = await descriptor.instantiateCodec();
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
  }

  static Uint8List? _unpackAtlas(
    (Uint8List, int, int, PluginSpriteTileLayout?) data,
  ) {
    final (input, width, height, tiles) = data;
    final logicalWidth = tiles?.width ?? width;
    final output = Uint8List(logicalWidth * height * 4);
    final edge = tiles?.edge ?? math.max(width, height);
    final blockSize = edge + 1;
    final blockStride = blockSize + (blockSize + 2) ~/ 3;
    final blockColumns = width ~/ blockSize;
    var entry = 0;
    for (var top = 0; top < height; top += edge) {
      for (var left = 0; left < logicalWidth; left += edge) {
        var origin = 0;
        if (tiles != null) {
          final index = 4 * entry++;
          final block = input[index] * 256 + input[index + 1];
          final x = (block % blockColumns) * blockSize;
          final y = tiles.indexRows + (block ~/ blockColumns) * blockStride;
          if ((y + blockStride) * width * 4 > input.length) return null;
          origin = y * width + x;
        }
        final mask = origin + (tiles == null ? height : blockSize) * width;
        final rows = math.min(edge, height - top);
        final columns = math.min(edge, logicalWidth - left);
        for (var y = 0; y < rows; y++) {
          var rgb = 4 * (origin + y * width);
          var alphaIndex = 4 * (mask + y ~/ 3 * width) + y % 3;
          var dest = 4 * ((top + y) * logicalWidth + left);
          for (var x = 0; x < columns; x++) {
            final alpha = input[alphaIndex];
            output[dest] = (input[rgb] * alpha + 127) ~/ 255;
            output[dest + 1] = (input[rgb + 1] * alpha + 127) ~/ 255;
            output[dest + 2] = (input[rgb + 2] * alpha + 127) ~/ 255;
            output[dest + 3] = alpha;
            rgb += 4;
            alphaIndex += 4;
            dest += 4;
          }
        }
      }
    }
    return output;
  }

  Future<void> load(Map<String, Uint8List> files) async {
    _epoch++;
    final retiredSprites = spriteTextures.values.toSet().toList();
    spriteTextures.clear();
    _mobilePlanes.clear();
    _mobilePixels = 0;
    final decoded = Map<Uint8List, ui.Image>.identity();
    final replaced = <ui.Image>[];
    try {
      for (final entry in files.entries) {
        var image = decoded[entry.value];
        if (image == null) {
          final codec = await ui.instantiateImageCodec(entry.value);
          try {
            image = (await codec.getNextFrame()).image;
            decoded[entry.value] = image;
          } finally {
            codec.dispose();
          }
        }
        final previous = images[entry.key];
        if (previous != null && !identical(previous, image)) {
          replaced.add(previous);
        }
        images[entry.key] = image;
      }
    } catch (_) {
      dispose();
      rethrow;
    }
    if (retiredSprites.isNotEmpty) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        for (final image in retiredSprites) {
          image.dispose();
        }
      });
    }
    final stillUsed = images.values.toSet();
    for (final image in replaced.toSet()) {
      if (!stillUsed.contains(image)) image.dispose();
    }
  }

  void dispose() {
    _epoch++;
    _inline.clear();
    _mobilePlanes.clear();
    _mobilePixels = 0;
    for (final image in spriteTextures.values.toSet()) {
      image.dispose();
    }
    spriteTextures.clear();
    for (final image in images.values.toSet()) {
      image.dispose();
    }
    images.clear();
  }
}

class PluginRingPainter extends CustomPainter {
  const PluginRingPainter({
    required this.center,
    required this.radius,
    required this.stroke,
    required this.color,
    required this.segments,
    required this.feather,
    required this.blend,
  });
  final Offset center;
  final double radius, stroke, feather;
  final int color, segments;
  final BlendMode blend;

  @override
  void paint(Canvas canvas, Size size) {
    // A mitered outline has the requested width at the midpoint of each edge.
    final miter = 1 / math.cos(math.pi / segments);
    final half = stroke / 2 * miter;
    final radii = [
      if (feather > 0) radius - half - feather * miter,
      radius - half,
      radius + half,
      if (feather > 0) radius + half + feather * miter,
    ];
    final stride = radii.length;
    final vertices = Float32List(segments * stride * 2);
    final colors = Int32List(segments * stride);
    final indices = <int>[];
    for (int i = 0; i < segments; i++) {
      final angle = 2 * math.pi * i / segments;
      final x = math.cos(angle), y = math.sin(angle);
      for (int k = 0; k < stride; k++) {
        final a = stride * i + k;
        final r = math.max(0, radii[k]);
        vertices[2 * a] = center.dx + x * r;
        vertices[2 * a + 1] = center.dy + y * r;
        colors[a] = feather > 0 && (k == 0 || k == stride - 1)
            ? color & 0xffffff
            : color;
        if (k + 1 == stride) continue;
        final b = ((i + 1) % segments) * stride + k;
        indices.addAll([a, a + 1, b + 1, a, b + 1, b]);
      }
    }
    final mesh = ui.Vertices.raw(
      ui.VertexMode.triangles,
      vertices,
      colors: colors,
      indices: Uint16List.fromList(indices),
    );
    canvas.drawVertices(
      mesh,
      BlendMode.dst,
      Paint()
        ..isAntiAlias = false
        ..blendMode = blend,
    );
    mesh.dispose();
  }

  @override
  bool shouldRepaint(PluginRingPainter old) =>
      old.center != center ||
      old.radius != radius ||
      old.stroke != stroke ||
      old.color != color ||
      old.segments != segments ||
      old.feather != feather ||
      old.blend != blend;
}

class PluginSampledRingPainter extends PluginSamplePainter {
  PluginSampledRingPainter(this.ring, this.scale, this.grid, this.program);
  final PluginRingPainter ring;
  final double scale, grid;
  final ui.FragmentProgram program;

  @override
  Rect deviceBounds(Size size) => Rect.fromCircle(
    center: ring.center * scale,
    radius:
        (ring.radius +
            (ring.stroke / 2 + 2 * ring.feather) /
                math.cos(math.pi / ring.segments)) *
        scale,
  );

  @override
  void paintSamples(Canvas canvas, Size size, {required bool interleaved}) {
    beginDraw();
    final center = ring.center * scale;
    final count = ring.segments;
    final radius = _f32(ring.radius * scale);
    final feather = _f32(ring.feather * scale);
    final solid = _f32(ring.stroke * scale), half = _f32(solid * .5);
    final lineWidth = _f32(solid + feather);
    final integral =
        (feather - 1).abs() < .0001 &&
        (lineWidth - lineWidth.round()).abs() < .00001;
    final outer = integral ? lineWidth.round() * .5 + 1 : _f32(half + feather);
    final distance = [-outer, -half, half, outer];
    final lastAngle = _f32(_f32(_f32(math.pi) * 2 * (count - 1)) / count);
    final axis = <Offset>[];
    for (var i = 0; i < count; i++) {
      final angle = _f32(lastAngle * _f32(i / (count - 1)));
      final direction = _point32(Offset(math.cos(angle), math.sin(angle)));
      axis.add(_point32(center + _point32(direction * radius)));
    }
    final normals = <Offset>[];
    for (var i = 0; i < count; i++) {
      final d = _point32(axis[(i + 1) % count] - axis[i]);
      final length = _f32(
        math.sqrt(_f32(_f32(d.dx * d.dx) + _f32(d.dy * d.dy))),
      );
      normals.add(
        length == 0
            ? Offset.zero
            : _point32(Offset(d.dy, -d.dx) * _f32(1 / length)),
      );
    }
    final viewport = Size(_f32(size.width * scale), _f32(size.height * scale));
    double project(double value, double extent, double sign) {
      final clip = _f32(_f32(value * _f32(sign * 2 / extent)) - sign);
      final screen = _f32(_f32(clip * (extent * .5)) + extent * .5);
      return sign > 0 ? screen : _f32(extent - screen);
    }

    final vertices = <List<Offset>>[];
    for (var i = 0; i < count; i++) {
      final m = _point32(
        _point32(normals[(i + count - 1) % count] + normals[i]) * .5,
      );
      final squared = _f32(_f32(m.dx * m.dx) + _f32(m.dy * m.dy));
      final join = squared > 0 ? _point32(m * _f32(1 / squared)) : m;
      final crossSection = <Offset>[];
      for (final offset in distance) {
        final point = _point32(axis[i] + _point32(join * offset));
        crossSection.add(
          Offset(
            project(point.dx, viewport.width, 1),
            project(point.dy, viewport.height, -1),
          ),
        );
      }
      vertices.add(crossSection);
    }
    final tint = Color(ring.color);
    final profile = integral ? lineWidth.round() + 2.0 : 0.0;
    for (var i = 0; i < count; i++) {
      final from = vertices[i], to = vertices[(i + 1) % count];
      final bounds = Rect.fromPoints(
        from.first,
        to.first,
      ).expandToInclude(Rect.fromPoints(from.last, to.last)).inflate(1);
      final logical = Rect.fromLTRB(
        bounds.left / scale,
        bounds.top / scale,
        bounds.right / scale,
        bounds.bottom / scale,
      ).intersect(Offset.zero & size);
      if (logical.isEmpty) continue;
      final uniforms = <double>[
        tint.r,
        tint.g,
        tint.b,
        tint.a,
        interleaved ? -scale : scale,
        profile,
      ];
      void strip(int a, int b, double low, double high) {
        _ringTriangle(
          uniforms,
          to[a],
          from[a],
          from[b],
          low,
          low,
          high,
          viewport,
          grid / scale,
        );
        _ringTriangle(
          uniforms,
          from[b],
          to[b],
          to[a],
          high,
          high,
          low,
          viewport,
          grid / scale,
        );
      }

      if (integral) {
        strip(3, 0, 0, profile);
      } else {
        strip(2, 1, 1, 1);
        strip(2, 3, 1, 0);
        strip(1, 0, 1, 0);
      }
      final shader = program.fragmentShader();
      for (var j = 0; j < uniforms.length; j++) {
        shader.setFloat(j, uniforms[j]);
      }
      canvas.drawRect(
        logical,
        Paint()
          ..isAntiAlias = false
          ..blendMode = ring.blend
          ..shader = shader,
      );
      finishDraw(shader);
    }
  }

  @override
  bool shouldRepaint(PluginSampledRingPainter old) =>
      ring.shouldRepaint(old.ring) ||
      grid != old.grid ||
      scale != old.scale ||
      program != old.program;
}

class PluginSpriteTileLayout {
  const PluginSpriteTileLayout(
    this.width,
    this.height,
    this.edge,
    this.indexRows,
  );
  final int width, height, edge, indexRows;

  static PluginSpriteTileLayout? parse(Object? value, ui.Image atlas) {
    if (value is! List ||
        value.length != 3 ||
        !value.every((v) => v is int && v > 0 && v <= 4096)) {
      return null;
    }
    final w = value[0] as int, h = value[1] as int, s = value[2] as int;
    if (s > 64 || atlas.width % (s + 1) != 0) return null;
    final tiles = ((w + s - 1) ~/ s) * ((h + s - 1) ~/ s);
    final rows = (tiles + atlas.width - 1) ~/ atlas.width;
    final stride = s + 1 + (s + 3) ~/ 3;
    if (rows >= atlas.height || (atlas.height - rows) % stride != 0) {
      return null;
    }
    return PluginSpriteTileLayout(w, h, s, rows);
  }
}

ui.FragmentShader _spriteShader(
  ui.FragmentProgram program,
  ui.Image image,
  double width,
  double height,
  PluginSpriteTileLayout? tiles,
  (double, double, double, double) color, [
  List<double> geometry = const [0.0],
]) {
  final shader = program.fragmentShader();
  final values = [
    image.width.toDouble(),
    image.height.toDouble(),
    height,
    width,
    (tiles?.edge ?? 0).toDouble(),
    (tiles?.indexRows ?? 0).toDouble(),
    color.$1,
    color.$2,
    color.$3,
    color.$4,
    ...geometry,
  ];
  for (var i = 0; i < values.length; i++) {
    shader.setFloat(i, values[i]);
  }
  shader.setImageSampler(0, image, filterQuality: FilterQuality.low);
  return shader;
}

// Project a textured unit square in homogeneous coordinates. In particular,
// a billboard crossing the camera must be clipped before perspective division.
void _drawProjectedSprite(
  Canvas canvas,
  ui.Image image,
  Rect source,
  List q,
  int color,
  BlendMode blend, [
  ui.FragmentShader? packed,
]) {
  final w0 = 1.0 / q[13], w1 = 1.0 / q[14], w3 = 1.0 / q[16];
  final x = q[4] * w0, y = q[5] * w0;
  final matrix = Float64List.fromList([
    q[6] * w1 - x,
    q[7] * w1 - y,
    0,
    w1 - w0,
    q[10] * w3 - x,
    q[11] * w3 - y,
    0,
    w3 - w0,
    0,
    0,
    1,
    0,
    x,
    y,
    0,
    w0,
  ]);
  final paint = Paint()
    ..filterQuality = FilterQuality.low
    ..isAntiAlias = false
    ..blendMode = blend
    ..colorFilter = ColorFilter.mode(Color(color), BlendMode.modulate);
  canvas.save();
  canvas.transform(matrix);
  if (packed == null) {
    canvas.drawImageRect(image, source, const Rect.fromLTWH(0, 0, 1, 1), paint);
  } else {
    canvas.scale(1 / source.width, 1 / source.height);
    canvas.translate(-source.left, -source.top);
    canvas.drawRect(source, paint..shader = packed);
  }
  canvas.restore();
}

class PluginSpritePaintBuffer {
  final positions = <double>[];
  final uv = <double>[];
  final colors = <int>[];
  final indices = <int>[];
  final paint = Paint()..isAntiAlias = false;
  ui.Image? _shaderImage;
  ui.ImageShader? _shader;
  Float32List _xy = Float32List(0);
  Float32List _uv = Float32List(0);
  Int32List _colors = Int32List(0);
  Uint16List _indices = Uint16List(0);

  void _reservePacked(int count) {
    if (_colors.length < count * 4) {
      final capacity = 1 << (count - 1).bitLength;
      _xy = Float32List(capacity * 8);
      _uv = Float32List(capacity * 8);
      _colors = Int32List(capacity * 4);
      _indices = Uint16List(capacity * 6);
    }
  }

  int _appendPacked(Canvas canvas, PluginSpritePainter painter, int drawn) {
    final image = painter.image, grid = painter.grid;
    final quads = painter.quads as _PackedSpriteQuads;
    final data = quads.fields;
    final width = image.width, height = image.height;
    final diagonal = painter.topLeftDiagonal ? 0 : 1;
    for (
      var start = 0;
      start < data.length;
      start += _PackedSpriteQuads.stride
    ) {
      final x = data[start], y = data[start + 1];
      final right = x + data[start + 2], bottom = y + data[start + 3];
      if (!(x >= 0 &&
          y >= 0 &&
          x < right &&
          y < bottom &&
          right <= width &&
          bottom <= height)) {
        continue;
      }
      final offset = drawn * 8;
      var valid = true;
      var behind = true;
      var crossesCamera = false;
      for (var i = 0; i < 4; i++) {
        final weight = data[start + 16 + i];
        final channel = data[start + 12 + i];
        final px = data[start + 4 + i * 2], py = data[start + 5 + i * 2];
        if (!(weight.abs() >= .00001 &&
            weight.abs() <= 10000 &&
            channel >= 0 &&
            channel <= 1 &&
            px.abs() <= 65536 &&
            py.abs() <= 65536)) {
          valid = false;
          break;
        }
        if (weight > 0) behind = false;
        if (weight < 0) crossesCamera = true;
        final index = offset + i * 2;
        _xy[index] = grid > 0 ? (px * grid).round() / grid : px;
        _xy[index + 1] = grid > 0 ? (py * grid).round() / grid : py;
        _uv[index] = i == 0 || i == 3 ? x : right;
        _uv[index + 1] = i < 2 ? y : bottom;
      }
      if (!valid || behind) continue;
      final tint =
          ((data[start + 15] * 255).round() << 24) |
          ((data[start + 12] * 255).round() << 16) |
          ((data[start + 13] * 255).round() << 8) |
          (data[start + 14] * 255).round();
      if (tint >>> 24 == 0) continue;
      if (crossesCamera) {
        _flushPacked(canvas, image, painter.blend, drawn);
        drawn = 0;
        _drawProjectedSprite(
          canvas,
          image,
          Rect.fromLTRB(x, y, right, bottom),
          quads[start ~/ _PackedSpriteQuads.stride],
          tint,
          painter.blend,
        );
        continue;
      }
      final vertex = drawn * 4, index = drawn * 6;
      _colors.fillRange(vertex, vertex + 4, tint);
      _indices[index] = vertex + diagonal;
      _indices[index + 1] = vertex + diagonal + 1;
      _indices[index + 2] = vertex + diagonal + 2;
      _indices[index + 3] = vertex + diagonal;
      _indices[index + 4] = vertex + diagonal + 2;
      _indices[index + 5] = vertex + 3 - 3 * diagonal;
      drawn++;
    }
    return drawn;
  }

  void _flushPacked(Canvas canvas, ui.Image image, BlendMode blend, int drawn) {
    if (drawn == 0) return;
    final mesh = ui.Vertices.raw(
      ui.VertexMode.triangles,
      Float32List.sublistView(_xy, 0, drawn * 8),
      textureCoordinates: Float32List.sublistView(_uv, 0, drawn * 8),
      colors: Int32List.sublistView(_colors, 0, drawn * 4),
      indices: Uint16List.sublistView(_indices, 0, drawn * 6),
    );
    canvas.drawVertices(
      mesh,
      BlendMode.modulate,
      paint
        ..shader = shaderFor(image)
        ..blendMode = blend,
    );
    mesh.dispose();
  }

  ui.ImageShader shaderFor(ui.Image image) {
    if (!identical(_shaderImage, image)) {
      final next = ui.ImageShader(
        image,
        TileMode.clamp,
        TileMode.clamp,
        PluginSpritePainter._identity,
        filterQuality: FilterQuality.low,
      );
      _shader?.dispose();
      _shaderImage = image;
      _shader = next;
    }
    return _shader!;
  }

  void clearGeometry() {
    positions.clear();
    uv.clear();
    colors.clear();
    indices.clear();
  }

  void dispose() {
    paint.shader = null;
    _shader?.dispose();
    _shader = null;
    _shaderImage = null;
    clearGeometry();
  }
}

/// Keep the transferred float buffer intact for direct vertex upload. Only
/// legacy painters that need individual quads materialize the list form.
class _PackedSpriteQuads extends ListBase<List<Object>> {
  _PackedSpriteQuads(this.fields);
  static const stride = 20;
  final Float32List fields;

  @override
  int get length => fields.length ~/ stride;
  @override
  set length(int value) => throw UnsupportedError('Fixed sprite buffer');
  @override
  void operator []=(int index, List<Object> value) =>
      throw UnsupportedError('Fixed sprite buffer');
  @override
  List<Object> operator [](int index) {
    final start = index * stride;
    return [
      for (var i = 0; i < 12; i++) fields[start + i],
      Float32List.sublistView(fields, start + 12, start + 16),
      for (var i = 16; i < stride; i++) fields[start + i],
    ];
  }
}

/// Pixel-space atlas coordinates, clockwise screen vertices starting at the
/// upper left. Two triangles use the same diagonal throughout the draw list.
class PluginSpritePainter extends PluginSamplePainter {
  static const maxQuads = 2048;
  PluginSpritePainter(
    this.image,
    this.quads,
    this.blend, [
    this.grid = 0,
    this.planeHeight,
    this.program,
    this.tiles,
    this.coverageScale = 0,
    this.sampleQuads = false,
    this.topLeftDiagonal = false,
    this.buffer,
    this.frameToken,
  ]) : _quadsSignature = frameToken == null ? _spriteQuadsSignature(quads) : 0;
  final ui.Image image;
  final List quads;
  final BlendMode blend;
  final double grid;
  final int? planeHeight;
  final ui.FragmentProgram? program;
  final PluginSpriteTileLayout? tiles;
  final double coverageScale;
  final bool sampleQuads;
  final bool topLeftDiagonal;
  PluginSpritePaintBuffer? buffer;
  final int? frameToken;
  final int _quadsSignature;
  static final _identity = Matrix4.identity().storage;

  // Packed sprite v1 carries an atlas rect, four XY pairs, RGBA and four
  // projection weights per quad. Use the same validation as JSON geometry.
  static List? decodeQuads(Object? data) {
    if (data is List) return data;
    const prefix = 'f32x20:';
    const stride = _PackedSpriteQuads.stride;
    const maxBytes = maxQuads * stride * Float32List.bytesPerElement;
    if (data is! String ||
        !data.startsWith(prefix) ||
        data.length > prefix.length + ((maxBytes + 2) ~/ 3) * 4 ||
        Endian.host != Endian.little) {
      return null;
    }
    final Uint8List bytes;
    try {
      bytes = base64.decoder.convert(data, prefix.length);
    } on FormatException {
      return null;
    }
    if (bytes.isEmpty || bytes.length % (stride * 4) != 0) return null;
    return _PackedSpriteQuads(Float32List.sublistView(bytes));
  }

  bool get isSampled => sampleQuads && coverageScale > 0 && program != null;

  @override
  Rect? deviceBounds(Size size) {
    Rect? bounds;
    for (final q in quads.take(maxQuads).whereType<List>()) {
      if (q.length < 12 ||
          !q
              .skip(4)
              .take(8)
              .every((v) => v is num && v.isFinite && v.abs() <= 65536)) {
        continue;
      }
      if (q.length == 17 && q.skip(13).any((w) => w is num && w <= 0)) {
        return Rect.fromLTWH(
          0,
          0,
          size.width * coverageScale,
          size.height * coverageScale,
        );
      }
      double coord(int i) => (q[i] as num).toDouble() * coverageScale;
      final rect = Rect.fromLTRB(
        math.min(math.min(coord(4), coord(6)), math.min(coord(8), coord(10))),
        math.min(math.min(coord(5), coord(7)), math.min(coord(9), coord(11))),
        math.max(math.max(coord(4), coord(6)), math.max(coord(8), coord(10))),
        math.max(math.max(coord(5), coord(7)), math.max(coord(9), coord(11))),
      );
      if (!rect.isEmpty) bounds = bounds?.expandToInclude(rect) ?? rect;
    }
    return bounds;
  }

  bool get _directPacked =>
      quads is _PackedSpriteQuads &&
      program == null &&
      !sampleQuads &&
      PluginCanvasPixels.useGpuFastPath;

  @override
  void paintSamples(Canvas canvas, Size size, {required bool interleaved}) {
    beginDraw();
    final scratch = buffer ??= PluginSpritePaintBuffer();
    if (_directPacked) {
      scratch._reservePacked(quads.length);
      final count = scratch._appendPacked(canvas, this, 0);
      scratch._flushPacked(canvas, image, blend, count);
      return;
    }
    scratch.clearGeometry();
    final positions = scratch.positions,
        uv = scratch.uv,
        colors = scratch.colors,
        indices = scratch.indices;
    final width = (tiles?.width ?? image.width).toDouble();
    final height = (tiles?.height ?? planeHeight ?? image.height).toDouble();
    const white = (1.0, 1.0, 1.0, 1.0);
    var tint = white;
    final variants = <(double, double, double, double), ui.FragmentShader>{};
    ui.FragmentShader configureShader(
      (double, double, double, double) color, [
      List<double> geometry = const [0.0],
    ]) => _spriteShader(program!, image, width, height, tiles, color, geometry);

    ui.FragmentShader? packedShader() {
      if (program == null) return null;
      return variants.putIfAbsent(tint, () => configureShader(tint));
    }

    ui.ImageShader? shader;
    void flush() {
      if (indices.isEmpty) return;
      final geometry = ui.Vertices.raw(
        ui.VertexMode.triangles,
        Float32List.fromList(positions),
        textureCoordinates: Float32List.fromList(uv),
        colors: Int32List.fromList(colors),
        indices: Uint16List.fromList(indices),
      );
      final atlas = packedShader() ?? (shader ??= scratch.shaderFor(image));
      canvas.drawVertices(
        geometry,
        BlendMode.modulate,
        scratch.paint
          ..shader = atlas
          ..blendMode = blend,
      );
      geometry.dispose();
      indices.clear();
      positions.clear();
      uv.clear();
      colors.clear();
    }

    for (final q in quads.take(maxQuads)) {
      if (q is! List ||
          (q.length != 12 &&
              q.length != 13 &&
              q.length != 17 &&
              !(q.length == 18 && (q[13] == 'crop' || q[13] == 'trim'))) ||
          !q
              .take(12)
              .every((n) => n is num && n.isFinite && n.abs() <= 65536)) {
        continue;
      }
      final u = q[0].toDouble() as double, v = q[1].toDouble() as double;
      final r = u + q[2], b = v + q[3];
      if (u < 0 ||
          v < 0 ||
          r < 0 ||
          b < 0 ||
          u > width ||
          r > width ||
          v > height ||
          b > height) {
        continue;
      }
      var nextTint = white;
      int? packedTint;
      if (q.length >= 13 && q[12] is List) {
        final rgba = q[12] as List;
        if (rgba.length != 4 ||
            !rgba.every((c) => c is num && c.isFinite && c >= 0 && c <= 1)) {
          continue;
        }
        // GPU vertices can carry a distinct color per quad. Updating shader
        // uniforms for each particle would split a run into hundreds of draws.
        if (program == null ||
            (PluginCanvasPixels.useGpuFastPath && q.length == 17)) {
          if (!PluginCanvasPixels.useGpuFastPath) continue;
          packedTint =
              ((rgba[3] * 255).round() << 24) |
              ((rgba[0] * 255).round() << 16) |
              ((rgba[1] * 255).round() << 8) |
              (rgba[2] * 255).round();
        } else {
          nextTint = (
            rgba[0].toDouble() as double,
            rgba[1].toDouble() as double,
            rgba[2].toDouble() as double,
            rgba[3].toDouble() as double,
          );
        }
      }
      if (tint != nextTint || colors.length > 65536 - 36) {
        flush();
        tint = nextTint;
      }
      final first = colors.length;
      final color = q.length >= 13 && q[12] is int
          ? q[12] as int
          : packedTint ?? 0xffffffff;
      if (q.length == 17) {
        if (!q
                .skip(13)
                .every(
                  (n) =>
                      n is num &&
                      n.isFinite &&
                      n.abs() >= 0.00001 &&
                      n.abs() <= 10000,
                ) ||
            q[2] <= 0 ||
            q[3] <= 0) {
          continue;
        }
      }
      if (q.length == 17 &&
          (!sampleQuads || coverageScale <= 0 || program == null) &&
          (!PluginCanvasPixels.useGpuFastPath ||
              q.skip(13).any((w) => w < 0))) {
        if (q.skip(13).every((w) => w < 0)) continue;
        flush();
        _drawProjectedSprite(
          canvas,
          image,
          Rect.fromLTRB(u, v, r, b),
          q,
          color,
          blend,
          packedShader(),
        );
        continue;
      }
      final clipToViewport =
          sampleQuads &&
          grid > 0 &&
          coverageScale > 0 &&
          q.length != 18 &&
          (q.length != 17 || q.skip(13).every((w) => w > 0)) &&
          [4, 6, 8, 10].any(
            (i) =>
                q[i] < 0 ||
                q[i] > size.width ||
                q[i + 1] < 0 ||
                q[i + 1] > size.height,
          );
      double point(int i) {
        final value = (q[i] as num).toDouble();
        if (grid <= 0 || clipToViewport || q.length == 17 && sampleQuads) {
          return value;
        }
        if (sampleQuads && coverageScale > 0) {
          // The viewport produces float32 device coordinates before the
          // rasterizer snaps shared edges to the physical subpixel grid.
          final device = _f32(value * coverageScale);
          return _snapCoordinate(device, grid / coverageScale) / coverageScale;
        }
        return (value * grid).round() / grid;
      }

      final trim =
          q.length == 18 &&
          q[13] == 'trim' &&
          (sampleQuads || PluginCanvasPixels.useMobileGpuFastPath);
      if (q.length == 18 &&
          (!q
                  .skip(14)
                  .every(
                    (v) => v is num && v.isFinite && (trim || v >= 0 && v <= 1),
                  ) ||
              q[14] >= q[16] ||
              q[15] >= q[17])) {
        continue;
      }
      if (sampleQuads && coverageScale > 0 && program != null) {
        flush();
        final tl = Offset(point(4), point(5)), tr = Offset(point(6), point(7));
        final br = Offset(point(8), point(9)),
            bl = Offset(point(10), point(11));
        final List<Offset> corners;
        if (q.length == 18 && !trim) {
          Offset at(double x, double y) => x >= y
              ? tl + (tr - tl) * x + (br - tr) * y
              : tl + (br - bl) * x + (bl - tl) * y;
          final l = q[14].toDouble() as double, t = q[15].toDouble() as double;
          final r = q[16].toDouble() as double, b = q[17].toDouble() as double;
          corners = [at(l, t), at(r, t), at(r, b), at(l, b)];
        } else {
          corners = [tl, tr, br, bl];
        }
        final viewport = Offset.zero & size;
        if (q.length == 17 && q.skip(13).every((w) => w < 0)) continue;
        final crossesCamera = q.length == 17 && q.skip(13).any((w) => w < 0);
        final bounds = crossesCamera
            ? viewport
            : Rect.fromLTRB(
                corners.map((v) => v.dx).reduce(math.min),
                corners.map((v) => v.dy).reduce(math.min),
                corners.map((v) => v.dx).reduce(math.max),
                corners.map((v) => v.dy).reduce(math.max),
              ).inflate(1 / coverageScale).intersect(viewport);
        if (bounds.isEmpty) continue;
        final rgba = Color(color);
        final spanU = trim ? (r - u) / (q[16] - q[14]) : r - u;
        final spanV = trim ? (b - v) / (q[17] - q[15]) : b - v;
        final channels = [
          _f32(tint.$1 * rgba.r),
          _f32(tint.$2 * rgba.g),
          _f32(tint.$3 * rgba.b),
          _f32(tint.$4 * rgba.a),
        ];
        final startU = _f32(trim ? u - q[14] * spanU : u);
        final startV = _f32(trim ? v - q[15] * spanV : v);
        final uv = [
          for (final corner in const [
            Offset.zero,
            Offset(1, 0),
            Offset(1, 1),
            Offset(0, 1),
          ])
            trim
                ? corner
                : Offset(
                    _f32(_f32(startU + corner.dx * _f32(spanU)) / width),
                    _f32(_f32(startV + corner.dy * _f32(spanV)) / height),
                  ),
        ];
        final weights = q.length == 17
            ? [for (final w in q.skip(13)) _f32((w as num).toDouble())]
            : const [1.0, 1.0, 1.0, 1.0];
        final viewportSize = Size(
          _f32(size.width * coverageScale),
          _f32(size.height * coverageScale),
        );
        final cameraQuad = crossesCamera && grid > 0
            ? [
                for (var i = 0; i < corners.length; i++)
                  _clipPoint(corners[i], weights[i], size),
              ]
            : null;
        final clipGrid = clipToViewport || cameraQuad != null
            ? _f32(grid / coverageScale)
            : 0.0;
        final vertices = [
          for (int i = 0; i < corners.length; i++)
            if (q.length == 17)
              _nearestEven(
                _projectToViewport(
                  cameraQuad?[i] ?? _clipPoint(corners[i], weights[i], size),
                  viewportSize,
                ),
                clipGrid > 0 ? 0 : grid / coverageScale,
              )
            else
              _point32(corners[i] * coverageScale),
        ];
        final screenRectangle =
            topLeftDiagonal &&
            q.length != 17 &&
            vertices[0].dx < vertices[2].dx &&
            vertices[0].dy < vertices[2].dy &&
            vertices[0].dx == vertices[3].dx &&
            vertices[0].dy == vertices[1].dy &&
            vertices[2].dx == vertices[1].dx &&
            vertices[2].dy == vertices[3].dy;
        final geometry = <double>[
          interleaved ? -coverageScale : coverageScale,
          startU,
          startV,
          spanU,
          spanV,
          if (trim) ...[u, v, r, b] else ...const [0.0, 0.0, 0.0, 0.0],
        ];
        for (final indices
            in topLeftDiagonal
                ? const [
                    [0, 1, 2],
                    [0, 2, 3],
                  ]
                : const [
                    [1, 2, 3],
                    [1, 3, 0],
                  ]) {
          _spriteTriangle(
            geometry,
            indices,
            vertices,
            uv,
            weights,
            channels,
            viewportSize,
            clipGrid,
            screenRectangle: screenRectangle,
            cameraQuad: cameraQuad,
          );
        }
        final sampled = configureShader((
          channels[0],
          channels[1],
          channels[2],
          channels[3],
        ), geometry);
        canvas.drawRect(
          bounds,
          Paint()
            ..shader = sampled
            ..blendMode = blend
            ..isAntiAlias = false,
        );
        finishDraw(sampled);
        continue;
      }
      if (coverageScale > 0 &&
          q[4] == q[10] &&
          q[6] == q[8] &&
          q[5] == q[7] &&
          q[9] == q[11] &&
          q[6] > q[4] &&
          q[9] > q[5]) {
        final full = Rect.fromLTRB(point(4), point(5), point(6), point(9));
        final cropped = q.length == 18
            ? Rect.fromLTRB(
                full.left + full.width * q[14],
                full.top + full.height * q[15],
                full.left + full.width * q[16],
                full.top + full.height * q[17],
              )
            : full;
        final target = Rect.fromLTRB(
          cropped.left * coverageScale,
          cropped.top * coverageScale,
          cropped.right * coverageScale,
          cropped.bottom * coverageScale,
        );
        if (target.isEmpty) continue;
        // Only the first and last physical pixels on each axis can have
        // partial coverage. Keep the centre and all eight edge bands batched.
        List<int> bands(double a, double b) =>
            {a.floor(), a.ceil(), b.floor(), b.ceil()}.toList()..sort();
        final xs = bands(target.left, target.right),
            ys = bands(target.top, target.bottom);
        for (var j = 1; j < ys.length; j++) {
          for (var i = 1; i < xs.length; i++) {
            final l = xs[i - 1], t = ys[j - 1], right = xs[i], bottom = ys[j];
            var hits = 0;
            for (final (sx, sy) in const [
              (0.375, 0.875),
              (0.875, 0.625),
              (0.125, 0.375),
              (0.625, 0.125),
            ]) {
              if (l + sx >= target.left &&
                  l + sx < target.right &&
                  t + sy > target.top &&
                  t + sy <= target.bottom) {
                hits++;
              }
            }
            if (hits == 0) continue;
            final tint =
                color & 0xffffff | (((color >>> 24) * hits / 4).round() << 24);
            final k = colors.length;
            for (final (px, py) in [
              (l, t),
              (right, t),
              (right, bottom),
              (l, bottom),
            ]) {
              positions.addAll([px / coverageScale, py / coverageScale]);
              uv.addAll([
                u + (px - target.left) * (r - u) / target.width,
                v + (py - target.top) * (b - v) / target.height,
              ]);
              colors.add(tint);
            }
            indices.addAll([k + 1, k + 2, k + 3, k + 1, k + 3, k]);
          }
        }
        continue;
      }
      // XY is already projected into the stage viewport. Reciprocal W is
      // for perspective interpolation only, never a second projection.
      if (q.length == 18) {
        final left = (q[14] as num).clamp(0.0, 1.0).toDouble();
        final top = (q[15] as num).clamp(0.0, 1.0).toDouble();
        final right = (q[16] as num).clamp(0.0, 1.0).toDouble();
        final bottom = (q[17] as num).clamp(0.0, 1.0).toDouble();
        if (left >= right || top >= bottom) continue;
        final tl = Offset(point(4), point(5)),
            tr = Offset(point(6), point(7)),
            br = Offset(point(8), point(9)),
            bl = Offset(point(10), point(11));
        void corner(double x, double y) {
          final p = x >= y
              ? tl + (tr - tl) * x + (br - tr) * y
              : tl + (br - bl) * x + (bl - tl) * y;
          positions.addAll([p.dx, p.dy]);
          uv.addAll([
            u + (x - q[14]) * (r - u) / (q[16] - q[14]),
            v + (y - q[15]) * (b - v) / (q[17] - q[15]),
          ]);
        }

        corner(left, top);
        corner(right, top);
        corner(right, bottom);
        corner(left, bottom);
      } else {
        for (var i = 4; i < 12; i++) {
          positions.add(point(i));
        }
        uv.addAll([u, v, r, v, r, b, u, b]);
      }
      colors.addAll([color, color, color, color]);
      if (topLeftDiagonal && PluginCanvasPixels.useGpuFastPath) {
        indices.addAll([
          first,
          first + 1,
          first + 2,
          first,
          first + 2,
          first + 3,
        ]);
      } else {
        indices.addAll([
          first + 1,
          first + 2,
          first + 3,
          first + 1,
          first + 3,
          first,
        ]);
      }
    }
    flush();
    variants.values.forEach(finishDraw);
  }

  @override
  bool shouldRepaint(PluginSpritePainter old) =>
      old.frameToken != frameToken ||
      old.image != image ||
      old._quadsSignature != _quadsSignature ||
      old.blend != blend ||
      old.grid != grid ||
      old.planeHeight != planeHeight ||
      old.coverageScale != coverageScale ||
      old.sampleQuads != sampleQuads ||
      old.topLeftDiagonal != topLeftDiagonal ||
      old.tiles?.width != tiles?.width ||
      old.tiles?.height != tiles?.height ||
      old.tiles?.edge != tiles?.edge ||
      old.tiles?.indexRows != tiles?.indexRows ||
      old.program != program;
}

class PluginSpriteBatchPainter extends PluginSamplePainter {
  PluginSpriteBatchPainter(Iterable<PluginSpritePainter> source)
    : painters = _coalesce(source);

  final List<PluginSpritePainter> painters;

  static List<PluginSpritePainter> _coalesce(
    Iterable<PluginSpritePainter> source,
  ) {
    final result = <PluginSpritePainter>[];
    for (final painter in source) {
      final previous = result.isEmpty ? null : result.last;
      if (previous != null &&
          previous._canMerge(painter) &&
          previous.quads.length + painter.quads.length <=
              PluginSpritePainter.maxQuads) {
        result[result.length - 1] = previous._withQuads([
          ...previous.quads,
          ...painter.quads,
        ]);
      } else {
        result.add(painter);
      }
    }
    return result;
  }

  bool get isSampled =>
      painters.isNotEmpty && painters.every((painter) => painter.isSampled);

  @override
  Rect? deviceBounds(Size size) {
    Rect? bounds;
    for (final painter in painters) {
      if (painter.deviceBounds(size) case final next?) {
        bounds = bounds?.expandToInclude(next) ?? next;
      }
    }
    return bounds;
  }

  @override
  void paintSamples(Canvas canvas, Size size, {required bool interleaved}) {
    beginDraw();
    var index = 0;
    while (index < painters.length) {
      final painter = painters[index];
      if (!painter._directPacked) {
        painter.paintSamples(canvas, size, interleaved: interleaved);
        index++;
        continue;
      }
      // Different diagonals only affect indices. Keep adjacent runs in their
      // original order and submit once per texture and blend mode.
      var end = index + 1;
      var count = painter.quads.length;
      while (end < painters.length) {
        final next = painters[end];
        if (!next._directPacked ||
            painter.image != next.image ||
            painter.blend != next.blend ||
            count + next.quads.length > PluginSpritePainter.maxQuads) {
          break;
        }
        count += next.quads.length;
        end++;
      }
      final scratch = painter.buffer ??= PluginSpritePaintBuffer();
      scratch._reservePacked(count);
      var drawn = 0;
      while (index < end) {
        drawn = scratch._appendPacked(canvas, painters[index++], drawn);
      }
      scratch._flushPacked(canvas, painter.image, painter.blend, drawn);
    }
  }

  @override
  void dispose() {
    for (final painter in painters) {
      painter.dispose();
    }
    super.dispose();
  }

  @override
  bool shouldRepaint(PluginSpriteBatchPainter old) =>
      painters.length != old.painters.length ||
      painters.asMap().entries.any(
        (entry) => entry.value.shouldRepaint(old.painters[entry.key]),
      );
}

extension on PluginSpritePainter {
  bool _canMerge(PluginSpritePainter other) =>
      quads is! _PackedSpriteQuads &&
      other.quads is! _PackedSpriteQuads &&
      image == other.image &&
      blend == other.blend &&
      grid == other.grid &&
      planeHeight == other.planeHeight &&
      program == other.program &&
      coverageScale == other.coverageScale &&
      sampleQuads == other.sampleQuads &&
      topLeftDiagonal == other.topLeftDiagonal &&
      tiles?.width == other.tiles?.width &&
      tiles?.height == other.tiles?.height &&
      tiles?.edge == other.tiles?.edge &&
      tiles?.indexRows == other.tiles?.indexRows;

  PluginSpritePainter _withQuads(List next) => PluginSpritePainter(
    image,
    next,
    blend,
    grid,
    planeHeight,
    program,
    tiles,
    coverageScale,
    sampleQuads,
    topLeftDiagonal,
    buffer,
    frameToken,
  );
}

int _spriteSignatureMix(int hash, int value) =>
    ((hash ^ value) * 0x01000193) & 0x7fffffff;

int _spriteValueSignature(int hash, Object? value, int depth) {
  if (depth > 2) return _spriteSignatureMix(hash, value.hashCode);
  if (value is List) {
    var next = _spriteSignatureMix(hash, 0x51);
    next = _spriteSignatureMix(next, value.length);
    final limit = value.length < 2048 ? value.length : 2048;
    for (var index = 0; index < limit; index++) {
      next = _spriteValueSignature(next, value[index], depth + 1);
    }
    return next;
  }
  return _spriteSignatureMix(hash, value?.hashCode ?? 0);
}

int _spriteQuadsSignature(List quads) {
  var hash = _spriteSignatureMix(0x811c9dc5, quads.length);
  final limit = quads.length < 2048 ? quads.length : 2048;
  for (var index = 0; index < limit; index++) {
    hash = _spriteValueSignature(hash, quads[index], 0);
  }
  return hash;
}
