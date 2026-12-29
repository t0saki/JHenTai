import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_image.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_vector.dart';

/// REC_COVER_ORT=1 runs the real models. The library must be found under the name the package opens, on Linux libonnxruntime.so.1.22.0 in
/// a directory of LD_LIBRARY_PATH.
final bool _hasRuntime = Platform.environment['REC_COVER_ORT'] == '1';

/// A directory with the files of the models that aren't built in, as '<id>.onnx'
final String? _models = Platform.environment['REC_COVER_MODELS'];

const RecCoverRuntime _cpu = (backend: RecCoverBackend.cpu, threads: 2);

Future<ByteData> _readFile(String path) async => ByteData.sublistView(await File(path).readAsBytes());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a missing model is reported as such, every time', () async {
    for (RecOrtCoverEncoder encoder in [
      RecOrtCoverEncoder(builtInCoverModel, null, _cpu, loadAsset: (_) => throw FlutterError('Unable to load asset')),
      RecOrtCoverEncoder(mobileNetV4CoverModel, File('/nowhere/model.onnx'), _cpu),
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
    RecOrtCoverEncoder encoder = RecOrtCoverEncoder(builtInCoverModel, null, _cpu, loadAsset: (_) async {
      loads++;
      return ByteData(100);
    });
    for (int i = 0; i < 2; i++) {
      await expectLater(encoder.load(), throwsA(isA<StateError>()));
    }
    expect(loads, 2);
  });

  group('the real model', () {
    for (RecCoverModelSpec spec in recCoverModels) {
      RecOrtCoverEncoder build(RecCoverRuntime runtime, {bool? fixDimensions}) => RecOrtCoverEncoder(
            spec,
            spec.isBuiltIn ? null : File('$_models/${spec.id}.onnx'),
            runtime,
            fixDimensions: fixDimensions,
            loadAsset: _readFile,
          );

      test('${spec.id} gives the embedding of the offline reference', () async {
        RecCoverPixels pixels = await decodeCover(await File(spec.selfTestImageAsset).readAsBytes(), spec.inputSize);
        Float32List input = coverToNchw(pixels, spec);
        Float32List expected = Float32List.sublistView(await _readFile(spec.selfTestVectorAsset));

        RecOrtCoverEncoder encoder = build(_cpu);

        /// Both are answered, one after the other
        List<Float32List> outputs = await Future.wait([encoder.embed(input), encoder.embed(input)]);
        double cosine = cosineSimilarity(outputs.last, expected);
        // ignore: avoid_print
        print('${spec.id} on this host: cosine $cosine');
        expect(outputs.first, outputs.last);
        expect(cosine, greaterThan(0.9999));

        /// The self-test would notice the wrong order of the colors
        if (spec.isBgr) {
          int plane = spec.inputSize * spec.inputSize;
          Float32List swapped = Float32List.fromList([...input.sublist(2 * plane), ...input.sublist(plane, 2 * plane), ...input.sublist(0, plane)]);
          expect(cosineSimilarity(await encoder.embed(swapped), expected), lessThan(0.99));
        }

        /// An input of the wrong size is answered with an error, the model stays usable
        await expectLater(encoder.embed(Float32List(10)), throwsA(isA<StateError>()));
        expect(await encoder.embed(input), outputs.first);

        /// Loaded again when needed
        await encoder.release();
        expect(await encoder.embed(input), outputs.first);
        await encoder.release();

        encoder = build((backend: RecCoverBackend.cpu, threads: 4));
        expect(cosineSimilarity(await encoder.embed(input), expected), greaterThan(0.9999));
        await encoder.release();

        /// The way other backends get it. Known dimensions allow other optimizations, which the int8 model rounds differently with: 0.9993.
        encoder = build(_cpu, fixDimensions: true);
        expect(cosineSimilarity(await encoder.embed(input), expected), greaterThan(0.999));
        await encoder.release();

        /// Works or is reported as unavailable, depending on the library
        for (RecCoverBackend backend in RecCoverBackend.values.where((backend) => backend != RecCoverBackend.cpu)) {
          encoder = build((backend: backend, threads: 2));
          try {
            double cosine = cosineSimilarity(await encoder.embed(input), expected);

            /// Only Apple devices have it
            expect(backend, isNot(anyOf(RecCoverBackend.coreMlProgram, RecCoverBackend.coreMlNeuralNetwork)));
            // ignore: avoid_print
            print('${spec.id} with ${backend.label}: cosine $cosine');
            expect(cosine, greaterThan(0.99));
          } on RecCoverBackendUnavailableException catch (e) {
            // ignore: avoid_print
            print('${spec.id}: $e');
            expect(e.backend, backend);
          }
          await encoder.release();
        }
      }, skip: _hasRuntime && (spec.isBuiltIn || _models != null) ? false : 'needs REC_COVER_ORT=1, libonnxruntime and REC_COVER_MODELS');
    }
  });
}
