import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';

/// The compressed bytes only. Call it when training, never at app start, and decode in the training isolate.
Future<Uint8List> loadBackgroundGz() async {
  ByteData data = await rootBundle.load(RecConstants.backgroundAsset);
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

/// Decodes line by line, so the ~28 MB of JSON never exist as one string
List<RecItem> decodeBackground(Uint8List gz) {
  _RecItemSink sink = _RecItemSink();
  ByteConversionSink input = gzip.decoder.startChunkedConversion(utf8.decoder.startChunkedConversion(const LineSplitter().startChunkedConversion(sink)));
  input.add(gz);
  input.close();
  return sink.items;
}

class _RecItemSink implements Sink<String> {
  final List<RecItem> items = [];

  @override
  void add(String line) {
    if (line.isNotEmpty) {
      items.add(RecItem.fromBackgroundJson(jsonDecode(line) as Map<String, dynamic>));
    }
  }

  @override
  void close() {}
}
