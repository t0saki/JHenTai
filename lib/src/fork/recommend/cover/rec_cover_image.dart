import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';

/// Straight-alpha RGBA, 4 bytes per pixel, row by row
typedef RecCoverPixels = ({Uint8List rgba, int width, int height});

/// Decodes a cover so that its long side is [size]
typedef RecCoverDecoder = Future<RecCoverPixels> Function(Uint8List bytes, int size);

/// The size that keeps the aspect ratio and makes the long side [size]
({int width, int height}) fitLongSide(int width, int height, int size) {
  int longSide = math.max(width, height);
  return (width: math.max(1, (width * size / longSide).round()), height: math.max(1, (height * size / longSide).round()));
}

/// The first frame only
Future<RecCoverPixels> decodeCover(Uint8List bytes, int size) async {
  ui.Codec codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(bytes),
    getTargetSize: (width, height) {
      ({int width, int height}) target = fitLongSide(width, height, size);
      return ui.TargetImageSize(width: target.width, height: target.height);
    },
  );
  try {
    ui.Image image = (await codec.getNextFrame()).image;
    try {
      /// The engine doesn't resize animated images
      ({int width, int height}) target = fitLongSide(image.width, image.height, size);
      if (target.width == image.width && target.height == image.height) {
        return await _readPixels(image);
      }
      ui.Image resized = await _resize(image, target.width, target.height);
      try {
        return await _readPixels(resized);
      } finally {
        resized.dispose();
      }
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

Future<ui.Image> _resize(ui.Image image, int width, int height) async {
  ui.PictureRecorder recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawImageRect(
    image,
    ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..filterQuality = ui.FilterQuality.medium,
  );
  ui.Picture picture = recorder.endRecording();
  try {
    return await picture.toImage(width, height);
  } finally {
    picture.dispose();
  }
}

Future<RecCoverPixels> _readPixels(ui.Image image) async {
  ByteData? data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  if (data == null) {
    throw StateError('The pixels of the cover can not be read');
  }
  return (rgba: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), width: image.width, height: image.height);
}

/// The input of the model: [pixels] over white, centred on a white square, normalized, channel by channel in the order of the model.
/// Same as the offline reference, which the model's embeddings were evaluated with.
Float32List coverToNchw(RecCoverPixels pixels, RecCoverModelSpec spec) {
  final int size = spec.inputSize;
  final int width = pixels.width;
  final int height = pixels.height;
  final Uint8List rgba = pixels.rgba;
  if (width < 1 || height < 1 || math.max(width, height) != size || rgba.length != width * height * 4) {
    throw ArgumentError('Expected a picture whose long side is $size, got $width x $height with ${rgba.length} bytes');
  }

  final int plane = size * size;
  final int left = (size - width) ~/ 2;
  final int top = (size - height) ~/ 2;
  final Float32List result = Float32List(plane * 3);
  for (int channel = 0; channel < 3; channel++) {
    final double mean = spec.mean[channel];
    final double std = spec.std[channel];
    final int source = spec.isBgr ? 2 - channel : channel;
    final int start = plane * channel;
    result.fillRange(start, start + plane, (1 - mean) / std);

    for (int y = 0; y < height; y++) {
      int from = y * width * 4;
      int to = start + (top + y) * size + left;
      for (int x = 0; x < width; x++, from += 4, to++) {
        final int alpha = rgba[from + 3];
        final double value = alpha == 255 ? rgba[from + source] / 255 : (rgba[from + source] * alpha + 255 * (255 - alpha)) / (255 * 255);
        result[to] = (value - mean) / std;
      }
    }
  }
  return result;
}
