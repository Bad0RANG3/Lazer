import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_pixels.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_scene.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_sprites.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

    Future<Uint8List> capture(List layers) async {
      await tester.runAsync(() => PluginCanvasPixels.prepare(layers));
      final key = GlobalKey();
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
                  textures: {'white': atlas},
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
          final data = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          return Uint8List.sublistView(data!);
        } finally {
          image.dispose();
        }
      }))!;
    }

    final oldRgba = await capture(oldLayers);
    final batchRgba = await capture(batchLayers);
    expect(batchRgba.length, 12 * 4 * 4);
    expect(batchRgba, oldRgba);
    expect(batchRgba.any((value) => value != 0), isTrue);
  });
}
