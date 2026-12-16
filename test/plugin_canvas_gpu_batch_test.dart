import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_pixels.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_scene.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_sprites.dart';

const _mobile = TargetPlatformVariant({
  TargetPlatform.android,
  TargetPlatform.iOS,
});

void _simulateProfile() {
  PluginCanvasPixels.debugSimulateProfileMode = true;
  addTearDown(() => PluginCanvasPixels.debugSimulateProfileMode = false);
}

String _pack(List<List<double>> records) {
  final fields = Float32List.fromList([
    for (final record in records) ...record,
  ]);
  return 'f32x20:${base64Encode(fields.buffer.asUint8List())}';
}

List<double> _particle(double left, double right, List<double> color) => [
  0,
  0,
  1,
  1,
  left,
  0,
  right,
  0,
  right,
  4,
  left,
  4,
  ...color,
  .5,
  .5,
  2,
  2,
];

ui.Image _rows(int width, List<int> colors) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  for (var row = 0; row < colors.length; row++) {
    canvas.drawRect(
      Rect.fromLTWH(0, row.toDouble(), width.toDouble(), 1),
      Paint()..color = Color(colors[row]),
    );
  }
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, colors.length);
  picture.dispose();
  return image;
}

Future<Uint8List> _capture(
  WidgetTester tester,
  List layers,
  Map<String, ui.Image> textures, {
  Map<String, ui.Image> spriteTextures = const {},
  GlobalKey? boundaryKey,
}) async {
  await tester.runAsync(() => PluginCanvasPixels.prepare(layers));
  final key = boundaryKey ?? GlobalKey();
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: RepaintBoundary(
          key: key,
          child: SizedBox(
            width: 12,
            height: 4,
            child: PluginCanvasScene(
              layers: layers,
              textures: textures,
              spriteTextures: spriteTextures,
              assets: const {},
              coverUrl: null,
              mesh: const SizedBox.shrink(),
              onAction: (_) {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return (await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage();
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return Uint8List.sublistView(data!);
    } finally {
      image.dispose();
    }
  }))!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('packed sprites require an optimized native target', (
    tester,
  ) async {
    expect(PluginCanvasPixels.useGpuFastPath, isFalse);
    _simulateProfile();
    final target = defaultTargetPlatform;
    final mobile =
        target == TargetPlatform.android || target == TargetPlatform.iOS;
    expect(PluginCanvasPixels.useMobileGpuFastPath, !kIsWeb && mobile);
    expect(
      PluginCanvasPixels.useGpuFastPath,
      !kIsWeb && (mobile || target == TargetPlatform.windows),
    );
  }, variant: TargetPlatformVariant.all());

  test('packed quads preserve UV, tint and depth across record boundaries', () {
    final fields = Float32List.fromList(List.generate(40, (i) => i / 64));
    final packed = 'f32x20:${base64Encode(fields.buffer.asUint8List())}';
    final quads = PluginSpritePainter.decodeQuads(packed)!;
    expect(quads, hasLength(2));
    expect(quads.first.take(12), fields.take(12));
    expect(quads.first[12], fields.sublist(12, 16));
    expect(quads.first.sublist(13), fields.sublist(16, 20));
    expect(quads.last.first, fields[20]);
    expect(quads.last.last, fields.last);
    expect(PluginSpritePainter.decodeQuads('f32x20:AA=='), isNull);
    expect(PluginSpritePainter.decodeQuads('f32x20:!'), isNull);
    expect(PluginSpritePainter.decodeQuads(quads), same(quads));
  });

  testWidgets(
    'mobile binds a shared atlas with premultiplied coverage',
    (tester) async {
      _simulateProfile();
      final textures = PluginCanvasTextures();
      addTearDown(textures.dispose);
      final planes = _rows(1, [0xffff0000, 0xff00ff00, 0xff0000ff, 0xffff8000]);
      textures.images.addAll({'a': planes, 'b': planes});
      List layer(String name) => ['sprites', name, 'over', [], 3, 'msaa4'];
      final layers = [
        [
          'gpuBatch',
          1,
          [layer('a'), layer('b')],
        ],
      ];
      await tester.runAsync(() async {
        await PluginCanvasPixels.prepare(layers);
        await textures.prepareGlyphs(layers);
      });
      final atlas = textures.spriteTextures['a|3']!;
      expect(textures.spriteTextures['b|3'], same(atlas));
      final bytes = await tester.runAsync(() => atlas.toByteData());
      expect(Uint8List.sublistView(bytes!), [
        255,
        0,
        0,
        255,
        0,
        128,
        0,
        128,
        0,
        0,
        0,
        0,
      ]);
      await textures.prepareGlyphs(layers);
      expect(textures.spriteTextures['a|3'], same(atlas));
      await textures.load({});
      expect(textures.spriteTextures, isEmpty);
      expect(atlas.debugDisposed, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(atlas.debugDisposed, isTrue);
      await tester.runAsync(() => textures.prepareGlyphs(layers));
      expect(textures.spriteTextures['a|3']!, isNot(same(atlas)));
    },
    variant: _mobile,
    skip: kIsWeb,
  );

  testWidgets(
    'mobile preserves packed, tiled HUD and additive draw order',
    (tester) async {
      _simulateProfile();
      final textures = PluginCanvasTextures();
      addTearDown(textures.dispose);
      textures.images['particles'] = _rows(1, [0xffffffff, 0xffffffff]);
      textures.images['hud'] = _rows(2, [
        0xff000000,
        0xffffffff,
        0xffffffff,
        0xffffffff,
      ]);
      List sprites(String blend, List<double> quad) => [
        'sprites',
        'particles',
        blend,
        _pack([quad]),
        1,
        'msaa4',
      ];
      final red = _particle(0, 12, [1, 0, 0, 1]);
      final green = _particle(0, 8, [0, 1, 0, 1]);
      final hud = [
        'sprites',
        'hud',
        'over',
        [
          [
            0,
            0,
            1,
            1,
            4,
            0,
            8,
            0,
            8,
            4,
            4,
            4,
            0xff0000ff,
            'trim',
            -.25,
            0,
            1,
            1,
          ],
        ],
        [1, 1, 1],
        'msaa4',
        'tl-br',
      ];
      final children = [
        sprites('over', red),
        sprites('add', green),
        hud,
        sprites('add', _particle(4, 8, [1, 0, 0, 1])),
      ];
      final layers = [
        ['gpuBatch', 1, children],
      ];
      await tester.runAsync(() async {
        await PluginCanvasPixels.prepare(layers);
        await textures.prepareGlyphs(layers);
      });
      expect(textures.spriteTextures.keys, ['particles|1', 'hud|[1,1,1]']);
      final key = GlobalKey();
      Future<Uint8List> capture() => _capture(
        tester,
        layers,
        textures.images,
        spriteTextures: textures.spriteTextures,
        boundaryKey: key,
      );
      PluginSpritePainter firstSprite() => tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((widget) => widget.painter)
          .whereType<PluginSpriteBatchPainter>()
          .first
          .painters
          .first;

      final rgba = await capture();
      final first = firstSprite();
      expect(first.image, same(textures.spriteTextures['particles|1']));
      expect(first.program, isNull);
      expect(find.byType(PluginSampledLayers), findsNothing);
      expect(rgba.sublist(4, 8), [255, 255, 0, 255]);
      expect(rgba.sublist(20, 24), [255, 0, 255, 255]);
      expect(rgba.sublist(36, 40), [255, 0, 0, 255]);
      children[0] = sprites('over', _particle(0, 12, [0, 0, 1, 1]));
      final next = await capture();
      expect(firstSprite().buffer, same(first.buffer));
      expect(next.sublist(36, 40), [0, 0, 255, 255]);
    },
    variant: _mobile,
    skip: kIsWeb,
  );

  testWidgets(
    'mobile skips malformed and hidden records and can draw without an atlas cache',
    (tester) async {
      _simulateProfile();
      final planes = _rows(1, [0xffffffff, 0xffffffff]);
      final direct = _rows(1, [0xffffffff]);
      addTearDown(planes.dispose);
      addTearDown(direct.dispose);
      final red = _particle(0, 12, [1, 0, 0, 1]);
      final green = _particle(4, 8, [0, 1, 0, 1]);
      final invalid = _particle(0, 12, [0, 0, 1, 1]);
      final records = [
        red,
        [...invalid]..[4] = double.nan,
        [...invalid]..[12] = 2,
        [...invalid]..[16] = 0,
        [...invalid]..[2] = 3,
        [...invalid]..fillRange(16, 20, -1),
        green,
      ];
      List layer(List<List<double>> quads) => [
        'sprites',
        'particles',
        'over',
        _pack(quads),
        1,
        'msaa4',
      ];
      final rgba = await _capture(
        tester,
        [layer(records)],
        {'particles': planes},
        spriteTextures: {'particles|1': direct},
      );
      expect(rgba.sublist(4, 8), [255, 0, 0, 255]);
      expect(rgba.sublist(20, 24), [0, 255, 0, 255]);
      final fallback = await _capture(
        tester,
        [
          layer([red, green]),
        ],
        {'particles': planes},
      );
      expect(fallback, rgba);
    },
    variant: _mobile,
    skip: kIsWeb,
  );

  testWidgets(
    'mobile splits packed draws at the quad cap and blend changes',
    (tester) async {
      _simulateProfile();
      final atlas = _rows(1, [0xffffffff]);
      addTearDown(atlas.dispose);
      final quad = _particle(0, 4, [1, 1, 1, 1]);
      String packed(int count) => _pack(List.filled(count, quad));
      expect(PluginSpritePainter.decodeQuads(packed(2049)), isNull);
      final sprites = <PluginSpritePainter>[];
      void append(int count, BlendMode blend, {bool diagonal = false}) {
        final quads = PluginSpritePainter.decodeQuads(packed(count))!;
        final buffer = PluginSpritePaintBuffer();
        addTearDown(buffer.dispose);
        sprites.add(
          PluginSpritePainter(
            atlas,
            quads,
            blend,
            0,
            null,
            null,
            null,
            0,
            false,
            diagonal,
            buffer,
            1,
          ),
        );
      }

      append(2047, BlendMode.srcOver);
      append(1, BlendMode.srcOver, diagonal: true);
      append(1, BlendMode.srcOver);
      append(1, BlendMode.plus);
      append(1, BlendMode.srcOver);
      final canvas = TestRecordingCanvas();
      PluginSpriteBatchPainter(sprites).paint(canvas, const Size(12, 4));
      final draws = canvas.invocations.map((call) => call.invocation);
      expect(
        draws.map((call) => call.memberName),
        List.filled(4, #drawVertices),
      );
      expect(
        draws.map((call) => (call.positionalArguments.last as Paint).blendMode),
        [
          BlendMode.srcOver,
          BlendMode.srcOver,
          BlendMode.plus,
          BlendMode.srcOver,
        ],
      );
    },
    variant: _mobile,
    skip: kIsWeb,
  );

  testWidgets('gpu sprite batches preserve mixed sampling and RGBA order', (
    tester,
  ) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final atlas = picture.toImageSync(1, 2);
    picture.dispose();
    addTearDown(atlas.dispose);

    List quad(
      double left,
      double top,
      double right,
      double bottom,
      int color,
    ) => [
      0,
      0,
      1,
      1,
      left,
      top,
      right,
      top,
      right,
      bottom,
      left,
      bottom,
      color,
    ];
    List sprites(bool sampled) => [
      'sprites',
      'white',
      'over',
      [
        quad(.25, 0, 4.75, 4, 0xffff0000),
        if (!sampled) quad(2.5, 0, 6.5, 4, 0xffffff00),
        if (sampled) quad(4.25, 0, 8.75, 4, 0xff00ff00),
      ],
      1,
      if (sampled) 'msaa4',
    ];
    final oldLayers = [
      ['rect', 0, 0, 12, 4, 0xff000000, 0],
      sprites(true),
      sprites(false),
      sprites(true),
    ];
    final batchLayers = [
      ['rect', 0, 0, 12, 4, 0xff000000, 0],
      [
        'gpuBatch',
        1,
        [sprites(true), sprites(false), sprites(true)],
      ],
    ];

    final oldRgba = await _capture(tester, oldLayers, {'white': atlas});
    final batchRgba = await _capture(tester, batchLayers, {'white': atlas});
    expect(batchRgba.length, 12 * 4 * 4);
    expect(batchRgba, oldRgba);
    expect(batchRgba.any((value) => value != 0), isTrue);
  });
}
