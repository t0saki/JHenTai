import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_image.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';

/// 4 x 4, with another mean and std for each channel
const RecCoverModelSpec _spec = RecCoverModelSpec(
  id: 'test',
  description: '',
  fileSize: 0,
  asset: '',
  inputSize: 4,
  mean: [0.5, 0, 0.25],
  std: [0.5, 1, 0.5],
  dimension: 2,
  inputName: '',
  outputName: '',
  openDimensions: {},
  int8Scale: 254,
  selfTestImageAsset: '',
  selfTestVectorAsset: '',
);

RecCoverPixels _filled(int width, int height, List<int> rgba) =>
    (rgba: Uint8List.fromList([for (int i = 0; i < width * height; i++) ...rgba]), width: width, height: height);

Future<Uint8List> _png(int width, int height, void Function(ui.Canvas canvas) draw) async {
  ui.PictureRecorder recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  ui.Image image = await recorder.endRecording().toImage(width, height);
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

void main() {
  group('coverToNchw', () {
    /// White after normalization
    const List<double> white = [1, 1, 1.5];

    double at(Float32List nchw, int channel, int x, int y) => nchw[channel * 16 + y * 4 + x];

    test('normalizes channel by channel', () {
      Float32List nchw = coverToNchw(_filled(4, 4, [0, 51, 255, 255]), _spec);
      expect(nchw, hasLength(48));
      expect(nchw.sublist(0, 16), everyElement(closeTo(-1, 1e-6)));
      expect(nchw.sublist(16, 32), everyElement(closeTo(0.2, 1e-6)));
      expect(nchw.sublist(32, 48), everyElement(closeTo(1.5, 1e-6)));
    });

    test('a portrait is centred between white columns, an odd rest goes to the right', () {
      Float32List nchw = coverToNchw(_filled(1, 4, [0, 0, 0, 255]), _spec);
      for (int channel = 0; channel < 3; channel++) {
        double black = [-1.0, 0.0, -0.5][channel];
        for (int y = 0; y < 4; y++) {
          expect([for (int x = 0; x < 4; x++) at(nchw, channel, x, y)], [white[channel], black, white[channel], white[channel]]);
        }
      }
    });

    test('a landscape is centred between white rows, pixels keep their place', () {
      RecCoverPixels pixels = (
        rgba: Uint8List.fromList([
          for (int i = 0; i < 8; i++) ...[i * 10, 0, 0, 255],
        ]),
        width: 4,
        height: 2,
      );
      Float32List nchw = coverToNchw(pixels, _spec);
      for (int x = 0; x < 4; x++) {
        expect([at(nchw, 0, x, 0), at(nchw, 0, x, 3)], [1, 1]);
        expect(at(nchw, 0, x, 1), closeTo((x * 10 / 255 - 0.5) / 0.5, 1e-6));
        expect(at(nchw, 0, x, 2), closeTo(((x + 4) * 10 / 255 - 0.5) / 0.5, 1e-6));
      }
    });

    test('transparent pixels show white', () {
      expect(coverToNchw(_filled(4, 4, [0, 0, 0, 0]), _spec), coverToNchw(_filled(4, 4, [255, 255, 255, 255]), _spec));
      double value = (0.4 * 100 + 0.6 * 255) / 255;
      expect(at(coverToNchw(_filled(4, 4, [0, 100, 0, 102]), _spec), 1, 2, 2), closeTo(value, 1e-6));
    });

    test('a model that takes blue first gets it first, with the mean and std of that channel', () {
      const RecCoverModelSpec bgr = RecCoverModelSpec(
        id: 'bgr',
        description: '',
        fileSize: 0,
        asset: '',
        inputSize: 4,
        isBgr: true,
        mean: [0.5, 0, 0.25],
        std: [0.5, 1, 0.5],
        dimension: 2,
        inputName: '',
        outputName: '',
        openDimensions: {},
        int8Scale: 254,
        selfTestImageAsset: '',
        selfTestVectorAsset: '',
      );
      Float32List nchw = coverToNchw(_filled(4, 4, [0, 51, 255, 255]), bgr);
      expect([at(nchw, 0, 1, 1), at(nchw, 1, 1, 1), at(nchw, 2, 1, 1)], [closeTo(1, 1e-6), closeTo(0.2, 1e-6), closeTo(-0.5, 1e-6)]);
      expect(nchw, coverToNchw(_filled(4, 4, [255, 51, 0, 255]), _spec));
      expect(at(coverToNchw(_filled(4, 4, [255, 0, 0, 51]), bgr), 0, 1, 1), closeTo((0.8 - 0.5) / 0.5, 1e-6));
    });

    test('refuses other sizes', () {
      for (RecCoverPixels pixels in [
        _filled(3, 3, [0, 0, 0, 0]),
        _filled(5, 4, [0, 0, 0, 0]),
        (rgba: Uint8List(8), width: 4, height: 4),
      ]) {
        expect(() => coverToNchw(pixels, _spec), throwsArgumentError);
      }
    });
  });

  test('fitLongSide', () {
    expect(fitLongSide(250, 353, 384), (width: 272, height: 384));
    expect(fitLongSide(1000, 500, 384), (width: 384, height: 192));
    expect(fitLongSide(384, 384, 384), (width: 384, height: 384));
    expect(fitLongSide(1, 5000, 384), (width: 1, height: 384));
  });

  group('decodeCover', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    test('enlarges and shrinks to the long side', () async {
      for ((int, int, int, int) size in [(50, 100, 192, 384), (800, 400, 384, 192), (384, 384, 384, 384)]) {
        Uint8List png = await _png(size.$1, size.$2, (canvas) => canvas.drawColor(const ui.Color(0xFF336699), ui.BlendMode.src));
        RecCoverPixels pixels = await decodeCover(png, 384);
        expect([pixels.width, pixels.height], [size.$3, size.$4]);
        expect(pixels.rgba.sublist(0, 4), [0x33, 0x66, 0x99, 0xFF]);
        expect(coverToNchw(pixels, builtInCoverModel), hasLength(3 * 384 * 384));
      }
    });

    test('the alpha is straight', () async {
      Uint8List png = await _png(4, 4, (canvas) => canvas.drawColor(const ui.Color(0x80FF0000), ui.BlendMode.src));
      List<int> pixel = (await decodeCover(png, 4)).rgba.sublist(0, 4);
      expect([pixel[0], pixel[3]], [255, 128]);
    });

    test('something else than a picture is an error', () async {
      await expectLater(decodeCover(Uint8List.fromList('<html>'.codeUnits), 384), throwsA(anything));
    });
  });
}
