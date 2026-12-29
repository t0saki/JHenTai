/// What computes the cover model. ONNX Runtime does on the CPU whatever the others can't.
enum RecCoverBackend {
  cpu('CPU'),

  /// Other kernels for the CPU
  xnnpack('XNNPACK'),

  /// The GPU, NPU or DSP of an Android device, by its drivers
  nnapi('NNAPI');

  final String label;

  const RecCoverBackend(this.label);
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
