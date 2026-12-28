import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_image.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_vector.dart';

/// REC_COVER_ORT=1 runs the real models. The library must be found under the name the package opens, on Linux libonnxruntime.so.1.22.0 in
/// a directory of LD_LIBRARY_PATH.
final bool _hasRuntime = Platform.environment['REC_COVER_ORT'] == '1';

/// Path of the file of [importableCoverModel]
final String? _importable = Platform.environment['REC_COVER_IMPORT'];

Future<ByteData> _readFile(String path) async => ByteData.sublistView(await File(path).readAsBytes());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a missing model is reported as such, every time', () async {
    for (RecOrtCoverEncoder encoder in [
      RecOrtCoverEncoder(builtInCoverModel, null, loadAsset: (_) => throw FlutterError('Unable to load asset')),
      RecOrtCoverEncoder(importableCoverModel, File('/nowhere/model.onnx')),
    ]) {
      for (int i = 0; i < 2; i++) {
        await expectLater(encoder.load(), throwsA(isA<RecCoverModelMissingException>()));
      }
      await expectLater(encoder.embed(Float32List(3)), throwsA(isA<RecCoverModelMissingException>()));
      await encoder.release();
    }
  });

  test('a file that is no model, or a missing library, is an error and does not hang', () async {
    int loads = 0;
    RecOrtCoverEncoder encoder = RecOrtCoverEncoder(builtInCoverModel, null, loadAsset: (_) async {
      loads++;
      return ByteData(100);
    });
    for (int i = 0; i < 2; i++) {
      await expectLater(encoder.load(), throwsA(isA<StateError>()));
    }
    expect(loads, 2);
  });

  Future<void> checkRealModel(RecCoverModelSpec spec, RecOrtCoverEncoder encoder) async {
    RecCoverPixels pixels = await decodeCover(await File(spec.selfTestImageAsset).readAsBytes(), spec.inputSize);
    Float32List input = coverToNchw(pixels, spec);

    /// Both are answered, one after the other
    List<Float32List> outputs = await Future.wait([encoder.embed(input), encoder.embed(input)]);
    double cosine = cosineSimilarity(outputs.last, Float32List.sublistView(await _readFile(spec.selfTestVectorAsset)));
    // ignore: avoid_print
    print('${spec.id} on this host: cosine $cosine');
    expect(outputs.first, outputs.last);
    expect(cosine, greaterThan(0.9999));

    /// An input of the wrong size is answered with an error, the model stays usable
    await expectLater(encoder.embed(Float32List(10)), throwsA(isA<StateError>()));
    expect(await encoder.embed(input), outputs.first);

    /// Loaded again when needed
    await encoder.release();
    expect(await encoder.embed(input), outputs.first);
    await encoder.release();
  }

  test('the built-in model gives the embedding of the offline reference', () async {
    await checkRealModel(builtInCoverModel, RecOrtCoverEncoder(builtInCoverModel, null, loadAsset: _readFile));
  }, skip: _hasRuntime ? false : 'needs REC_COVER_ORT=1 and libonnxruntime');

  test('and so does the one to import', () async {
    await checkRealModel(importableCoverModel, RecOrtCoverEncoder(importableCoverModel, File(_importable!)));
  }, skip: _hasRuntime && _importable != null ? false : 'needs REC_COVER_ORT=1, libonnxruntime and REC_COVER_IMPORT');
}
