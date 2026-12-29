/// What computes the cover model. ONNX Runtime does on the CPU whatever the others can't.
enum RecCoverBackend {
  cpu('CPU'),

  /// Other kernels for the CPU
  xnnpack('XNNPACK'),

  /// The GPU, NPU or DSP of an Android device, by its drivers
  nnapi('NNAPI'),

  /// The GPU or Neural Engine of an Apple device. The model is converted to an ML Program, the newer one of the two formats of Core ML.
  coreMlProgram('Core ML'),

  /// The same with the older format NeuralNetwork, which other operations can be converted to
  coreMlNeuralNetwork('Core ML (NN)');

  /// Short enough for a list next to a text on a phone
  final String label;

  const RecCoverBackend(this.label);

  /// The ones to choose from on a platform, by its name in `Platform.operatingSystem`. The CPU is always the first one.
  static List<RecCoverBackend> offeredOn(String operatingSystem) {
    return switch (operatingSystem) {
      'android' => const [cpu, xnnpack, nnapi],
      'ios' || 'macos' => const [cpu, xnnpack, coreMlProgram, coreMlNeuralNetwork],
      _ => const [cpu, xnnpack],
    };
  }
}

/// How to compute the cover model. Changes the result only by rounding, so what was computed another way stays valid.
typedef RecCoverRuntime = ({RecCoverBackend backend, int threads});

/// This build of ONNX Runtime, or this platform, doesn't have the backend
class RecCoverBackendUnavailableException implements Exception {
  final RecCoverBackend backend;
  final String message;

  const RecCoverBackendUnavailableException(this.backend, this.message);

  @override
  String toString() => '${backend.label} is not available: $message';
}
