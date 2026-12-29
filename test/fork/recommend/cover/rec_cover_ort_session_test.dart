import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_ort_session.dart';

void main() {
  /// See onnxruntime/core/session/provider_registration.cc and coreml_provider_factory.h of ONNX Runtime. It only complains at runtime, on a
  /// device that has the backend.
  test('the names and options are those ONNX Runtime knows', () {
    Map<RecCoverBackend, (String, Map<String, String>)?> providers = {
      for (RecCoverBackend backend in RecCoverBackend.values)
        backend: switch (ortProviderOf((backend: backend, threads: 4))) {
          null => null,
          OrtProvider provider => (provider.name, provider.options),
        },
    };
    expect(providers.keys, RecCoverBackend.values);
    expect(providers[RecCoverBackend.cpu], isNull);
    void expectProvider(RecCoverBackend backend, String name, Map<String, String> options) {
      expect(providers[backend]!.$1, name);
      expect(providers[backend]!.$2, options);
    }

    expectProvider(RecCoverBackend.xnnpack, 'XNNPACK', {'intra_op_num_threads': '4'});
    expectProvider(RecCoverBackend.nnapi, 'NNAPI', {});
    expectProvider(RecCoverBackend.coreMlProgram, 'CoreML', {'ModelFormat': 'MLProgram', 'MLComputeUnits': 'ALL'});
    expectProvider(RecCoverBackend.coreMlNeuralNetwork, 'CoreML', {'ModelFormat': 'NeuralNetwork', 'MLComputeUnits': 'ALL'});
  });
}
