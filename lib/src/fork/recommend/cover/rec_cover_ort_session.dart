import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

// ignore: implementation_imports
import 'package:onnxruntime_v2/src/bindings/bindings.dart';
// ignore: implementation_imports
import 'package:onnxruntime_v2/src/bindings/onnxruntime_bindings_generated.dart' as bg;

/// Creates a session on [runtime] for the model in [bytes] or in the file at [path].
///
/// Written with the bindings of the package because its own options can't fix [openDimensions]. XNNPACK and NNAPI only take over nodes whose
/// sizes are known in advance: without that, everything would silently stay on the CPU. Core ML is slower without.
///
/// The CPU provider isn't appended, it is always the last one. Throws a [RecCoverBackendUnavailableException] if the backend can't be
/// appended, and any other error if the model can't be loaded.
OrtSession openOrtSession({ByteData? bytes, String? path, required RecCoverRuntime runtime, Map<String, int> openDimensions = const {}}) {
  bg.OrtApi api = OrtEnv.instance.ortApiPtr.ref;
  return using((Arena arena) {
    ffi.Pointer<ffi.Pointer<bg.OrtSessionOptions>> optionsOut = arena();
    _check(api.CreateSessionOptions.asFunction<bg.OrtStatusPtr Function(ffi.Pointer<ffi.Pointer<bg.OrtSessionOptions>>)>()(optionsOut));
    ffi.Pointer<bg.OrtSessionOptions> options = optionsOut.value;
    try {
      /// XNNPACK has threads of its own, those of ONNX Runtime would only compete with them
      _check(_setInt(api.SetIntraOpNumThreads)(options, runtime.backend == RecCoverBackend.xnnpack ? 1 : runtime.threads));
      _check(_setInt(api.SetInterOpNumThreads)(options, 1));
      _check(
        api.SetSessionGraphOptimizationLevel.asFunction<bg.OrtStatusPtr Function(ffi.Pointer<bg.OrtSessionOptions>, int)>()(
          options,
          GraphOptimizationLevel.ortEnableAll.value,
        ),
      );
      for (MapEntry<String, int> dimension in openDimensions.entries) {
        _check(
          api.AddFreeDimensionOverrideByName.asFunction<bg.OrtStatusPtr Function(ffi.Pointer<bg.OrtSessionOptions>, ffi.Pointer<ffi.Char>, int)>()(
            options,
            _toNative(dimension.key, arena),
            dimension.value,
          ),
        );
      }
      try {
        _appendBackend(api, options, runtime, arena);
      } catch (e) {
        /// Also if the library doesn't have the function
        throw RecCoverBackendUnavailableException(runtime.backend, '$e');
      }
      return OrtSession.fromAddress(_createSession(api, options, bytes, path, arena).address);
    } finally {
      api.ReleaseSessionOptions.asFunction<void Function(ffi.Pointer<bg.OrtSessionOptions>)>()(options);
    }
  });
}

void _appendBackend(bg.OrtApi api, ffi.Pointer<bg.OrtSessionOptions> options, RecCoverRuntime runtime, Arena arena) {
  OrtProvider? provider = ortProviderOf(runtime);
  if (provider == null) {
    return;
  }
  if (runtime.backend == RecCoverBackend.nnapi) {
    /// Without its own implementation for the CPU, which is slower than the one of ONNX Runtime
    _check(onnxRuntimeBinding.OrtSessionOptionsAppendExecutionProvider_Nnapi(options, NnapiFlags.cpuDisabled.value));
  } else {
    _appendProvider(api, options, provider.name, provider.options, arena);
  }
}

typedef OrtProvider = ({String name, Map<String, String> options});

/// The names ONNX Runtime knows for a backend and its options. Null for the CPU, which is always there. NNAPI has no options but flags, and a
/// function of its own that takes them.
@visibleForTesting
OrtProvider? ortProviderOf(RecCoverRuntime runtime) {
  return switch (runtime.backend) {
    RecCoverBackend.cpu => null,
    RecCoverBackend.xnnpack => (name: 'XNNPACK', options: {'intra_op_num_threads': '${runtime.threads}'}),
    RecCoverBackend.nnapi => (name: 'NNAPI', options: const {}),
    RecCoverBackend.coreMlProgram => (name: 'CoreML', options: const {'ModelFormat': 'MLProgram', 'MLComputeUnits': 'ALL'}),
    RecCoverBackend.coreMlNeuralNetwork => (name: 'CoreML', options: const {'ModelFormat': 'NeuralNetwork', 'MLComputeUnits': 'ALL'}),
  };
}

/// By a function of the API, not by an exported symbol of the provider: those can't be relied on where the library is linked statically
void _appendProvider(
  bg.OrtApi api,
  ffi.Pointer<bg.OrtSessionOptions> options,
  String name,
  Map<String, String> providerOptions,
  Arena arena,
) {
  ffi.Pointer<ffi.Pointer<ffi.Char>> keys = arena(providerOptions.length);
  ffi.Pointer<ffi.Pointer<ffi.Char>> values = arena(providerOptions.length);
  int count = 0;
  for (MapEntry<String, String> option in providerOptions.entries) {
    keys[count] = _toNative(option.key, arena);
    values[count] = _toNative(option.value, arena);
    count++;
  }
  _check(
    api.SessionOptionsAppendExecutionProvider.asFunction<
        bg.OrtStatusPtr Function(
          ffi.Pointer<bg.OrtSessionOptions>,
          ffi.Pointer<ffi.Char>,
          ffi.Pointer<ffi.Pointer<ffi.Char>>,
          ffi.Pointer<ffi.Pointer<ffi.Char>>,
          int,
        )>()(options, _toNative(name, arena), keys, values, count),
  );
}

ffi.Pointer<bg.OrtSession> _createSession(
  bg.OrtApi api,
  ffi.Pointer<bg.OrtSessionOptions> options,
  ByteData? bytes,
  String? path,
  Arena arena,
) {
  ffi.Pointer<ffi.Pointer<bg.OrtSession>> session = arena();
  if (bytes == null && Platform.isWindows) {
    /// Paths have another encoding there
    bytes = ByteData.sublistView(File(path!).readAsBytesSync());
  }
  if (bytes == null) {
    _check(
      api.CreateSession.asFunction<
          bg.OrtStatusPtr Function(
            ffi.Pointer<bg.OrtEnv>,
            ffi.Pointer<ffi.Char>,
            ffi.Pointer<bg.OrtSessionOptions>,
            ffi.Pointer<ffi.Pointer<bg.OrtSession>>,
          )>()(OrtEnv.instance.ptr, _toNative(path!, arena), options, session),
    );
  } else {
    int length = bytes.lengthInBytes;
    ffi.Pointer<ffi.Uint8> model = arena(length);
    model.asTypedList(length).setAll(0, Uint8List.sublistView(bytes));
    _check(
      api.CreateSessionFromArray.asFunction<
          bg.OrtStatusPtr Function(
            ffi.Pointer<bg.OrtEnv>,
            ffi.Pointer<ffi.Void>,
            int,
            ffi.Pointer<bg.OrtSessionOptions>,
            ffi.Pointer<ffi.Pointer<bg.OrtSession>>,
          )>()(OrtEnv.instance.ptr, model.cast(), length, options, session),
    );
  }
  return session.value;
}

typedef _SetInt = bg.OrtStatusPtr Function(ffi.Pointer<bg.OrtSessionOptions>, int);

_SetInt _setInt(ffi.Pointer<ffi.NativeFunction<bg.OrtStatusPtr Function(ffi.Pointer<bg.OrtSessionOptions>, ffi.Int)>> function) =>
    function.asFunction<_SetInt>();

ffi.Pointer<ffi.Char> _toNative(String text, Arena arena) => text.toNativeUtf8(allocator: arena).cast();

/// Throws the error of ONNX Runtime, if it is one
void _check(bg.OrtStatusPtr status) => OrtStatus.checkOrtStatus(status);
