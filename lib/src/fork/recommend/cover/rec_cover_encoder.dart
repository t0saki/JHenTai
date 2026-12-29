import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_ort_session.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

/// The app was built without the model file
class RecCoverModelMissingException implements Exception {
  /// Of the asset or the file
  final String path;

  const RecCoverModelMissingException(this.path);

  /// How the text of this exception begins
  static const String prefix = 'Model missing';

  @override
  String toString() => '$prefix: $path';
}

/// Nothing can be said about a backend: the app was in the background while it was tested, where the system may stop or refuse anything
class RecCoverInterruptedException implements Exception {
  const RecCoverInterruptedException();

  @override
  String toString() => 'The app left the foreground during the test';
}

/// The image model
abstract class RecCoverEncoder {
  /// Makes the model ready. Only the first call does anything, unless that failed. Throws a [RecCoverModelMissingException] or a
  /// [RecCoverBackendUnavailableException] in these cases.
  Future<void> load();

  /// The raw output of the model for the result of [coverToNchw]. Loads the model if necessary.
  Future<Float32List> embed(Float32List nchw);

  /// Frees the model and waits until that is done, the next use loads it again. Never throws.
  Future<void> release();
}

/// [file] is null for the built-in model
typedef RecCoverEncoderFactory = RecCoverEncoder Function(RecCoverModelSpec spec, File? file, RecCoverRuntime runtime);

/// Runs the model with ONNX Runtime.
///
/// All of it happens in one isolate of its own, creating the session included. [OrtSession.runAsync] isn't used: it converts the input in the
/// calling isolate, and never answers after an error of the runtime.
class RecOrtCoverEncoder implements RecCoverEncoder {
  final RecCoverModelSpec spec;

  /// Null if the model is an asset
  final File? file;
  final RecCoverRuntime runtime;

  /// See [RecCoverModelSpec.openDimensions]. Not for the CPU, which doesn't need it.
  final bool fixDimensions;
  final Future<ByteData> Function(String asset) _loadAsset;

  /// For the session and for each image
  final Duration timeout;

  Future<_OrtWorker>? _worker;

  /// The end of the last one that was given up
  Future<void>? _givenUp;

  RecOrtCoverEncoder(
    this.spec,
    this.file,
    this.runtime, {
    bool? fixDimensions,
    Future<ByteData> Function(String asset)? loadAsset,
    this.timeout = const Duration(minutes: 1),
  })  : fixDimensions = fixDimensions ?? runtime.backend != RecCoverBackend.cpu,
        _loadAsset = loadAsset ?? rootBundle.load;

  Future<_OrtWorker> _startWorker() async {
    await _givenUp;
    if (file != null) {
      return await file!.exists() ? _start(path: file!.path) : throw RecCoverModelMissingException(file!.path);
    }
    ByteData bytes;
    try {
      bytes = await _loadAsset(spec.asset!);
    } on FlutterError {
      throw RecCoverModelMissingException(spec.asset!);
    }
    return _start(bytes: bytes);
  }

  Future<_OrtWorker> _start({ByteData? bytes, String? path}) =>
      _OrtWorker.start(spec, runtime, bytes: bytes, path: path, openDimensions: fixDimensions ? spec.openDimensions : const {}, timeout: timeout);

  @override
  Future<void> load() => _getWorker();

  @override
  Future<Float32List> embed(Float32List nchw) async {
    Future<_OrtWorker> current = _getWorker();
    _OrtWorker worker = await current;
    try {
      return await worker.embed(nchw).timeout(timeout);
    } catch (e) {
      /// It answers errors of single images. If it doesn't answer any more, the next call starts another one.
      if (!worker.isAlive || e is TimeoutException) {
        _givenUp = worker.stop();
        if (identical(_worker, current)) {
          _worker = null;
        }
      }
      rethrow;
    }
  }

  @override
  Future<void> release() async {
    Future<_OrtWorker>? current = _worker;
    _worker = null;
    try {
      await (await current)?.stop();
    } catch (_) {
      /// It couldn't be loaded, who wanted that knows about it
    }
    await _givenUp;
  }

  Future<_OrtWorker> _getWorker() {
    Future<_OrtWorker>? current = _worker;
    if (current != null) {
      return current;
    }

    late Future<_OrtWorker> started;
    started = _startWorker().catchError((Object e, StackTrace s) {
      if (identical(_worker, started)) {
        _worker = null;
      }
      Error.throwWithStackTrace(e, s);
    });
    return _worker = started;
  }
}

/// The model is either [bytes] or the file at [path]
typedef _OrtWorkerSetup = ({
  SendPort replies,
  TransferableTypedData? bytes,
  String? path,
  RecCoverRuntime runtime,
  Map<String, int> openDimensions,
  String inputName,
  String outputName,
  int inputSize,
});

typedef _OrtRequest = ({int id, TransferableTypedData input});

/// Either [output] or [error]
typedef _OrtReply = ({int id, Float32List? output, String? error});

/// The side of the isolate that uses the model
class _OrtWorker {
  /// To free the model
  static const Duration _exitTimeout = Duration(seconds: 10);

  /// Open until the isolate has ended, however long that takes
  final ReceivePort _replies = ReceivePort('cover model');
  final Completer<SendPort> _ready = Completer();
  final Completer<void> _exited = Completer();
  final Map<int, Completer<Float32List>> _pending = {};
  late final SendPort _requests;
  int _lastId = 0;
  bool _isAlive = true;

  bool get isAlive => _isAlive;

  _OrtWorker._() {
    _replies.listen(_onMessage);
  }

  static Future<_OrtWorker> start(
    RecCoverModelSpec spec,
    RecCoverRuntime runtime, {
    ByteData? bytes,
    String? path,
    required Map<String, int> openDimensions,
    required Duration timeout,
  }) async {
    _OrtWorker worker = _OrtWorker._();
    bool isSpawned = false;
    try {
      _OrtWorkerSetup setup = (
        replies: worker._replies.sendPort,
        bytes: bytes == null ? null : TransferableTypedData.fromList([bytes]),
        path: path,
        runtime: runtime,
        openDimensions: openDimensions,
        inputName: spec.inputName,
        outputName: spec.outputName,
        inputSize: spec.inputSize,
      );
      await Isolate.spawn(
        _runOrtWorker,
        setup,
        onError: worker._replies.sendPort,
        onExit: worker._replies.sendPort,
        debugName: 'cover model',
      );
      isSpawned = true;
      worker._requests = await worker._ready.future.timeout(timeout);
      return worker;
    } catch (_) {
      worker._close(StateError('The cover model could not be loaded'));
      if (isSpawned) {
        await worker._waitForExit();
      } else {
        worker._replies.close();
      }
      rethrow;
    }
  }

  Future<Float32List> embed(Float32List nchw) {
    if (!_isAlive) {
      return Future.error(StateError('The isolate of the cover model has ended'));
    }
    int id = ++_lastId;
    Completer<Float32List> completer = _pending[id] = Completer();
    _requests.send((id: id, input: TransferableTypedData.fromList([nchw])));
    return completer.future;
  }

  /// After the image it works on, if any. Completes when the model is freed, or when that takes too long.
  Future<void> stop() {
    if (_isAlive) {
      _requests.send(null);
      _close(StateError('The cover model was released'));
    }
    return _waitForExit();
  }

  Future<void> _waitForExit() => _exited.future.timeout(_exitTimeout, onTimeout: () {});

  void _onMessage(dynamic message) {
    switch (message) {
      case SendPort requests:
        if (_isAlive) {
          _ready.complete(requests);
        } else {
          /// Loaded after it was given up
          requests.send(null);
        }
      case _OrtReply reply:
        Completer<Float32List>? completer = _pending.remove(reply.id);
        reply.output != null ? completer?.complete(reply.output) : completer?.completeError(StateError(reply.error ?? 'No output'));
      case RecCoverBackendUnavailableException error:
        _close(error);
      case [Object? error, ...]:
        _close(StateError('$error'));
      default:

        /// The end of the isolate
        _close(StateError('The isolate of the cover model has ended'));
        _replies.close();
        _exited.complete();
    }
  }

  void _close(Object reason) {
    if (!_isAlive) {
      return;
    }
    _isAlive = false;
    if (!_ready.isCompleted) {
      /// Nobody may be waiting any more
      _ready.future.ignore();
      _ready.completeError(reason);
    }
    for (Completer<Float32List> completer in _pending.values) {
      completer.future.ignore();
      completer.completeError(reason);
    }
    _pending.clear();
  }
}

/// The isolate. An error before it is ready ends it and is reported by the error port.
Future<void> _runOrtWorker(_OrtWorkerSetup setup) async {
  OrtEnv.instance.init();
  try {
    OrtSession session = openOrtSession(
      bytes: setup.bytes?.materialize().asByteData(),
      path: setup.path,
      runtime: setup.runtime,
      openDimensions: setup.openDimensions,
    );
    try {
      await _answerRequests(session, setup);
    } finally {
      await session.release();
    }
  } on RecCoverBackendUnavailableException catch (e) {
    setup.replies.send(e);
  } finally {
    OrtEnv.instance.release();
  }
}

/// Until it gets a null
Future<void> _answerRequests(OrtSession session, _OrtWorkerSetup setup) async {
  ReceivePort requests = ReceivePort('cover images');
  setup.replies.send(requests.sendPort);
  await for (final dynamic message in requests) {
    if (message == null) {
      break;
    }
    _OrtRequest request = message as _OrtRequest;
    try {
      Float32List output = _runOrt(session, setup, request.input.materialize().asFloat32List());
      setup.replies.send((id: request.id, output: output, error: null));
    } catch (e) {
      setup.replies.send((id: request.id, output: null, error: '$e'));
    }
  }
  requests.close();
}

Float32List _runOrt(OrtSession session, _OrtWorkerSetup setup, Float32List nchw) {
  OrtValueTensor input = OrtValueTensor.createTensorWithDataList(nchw, [1, 3, setup.inputSize, setup.inputSize]);
  OrtRunOptions? options;
  List<OrtValue?> outputs = const [];
  try {
    options = OrtRunOptions();
    outputs = session.run(options, {setup.inputName: input}, [setup.outputName]);
    List<double> row = ((outputs.single as OrtValueTensor).value as List).single;
    return Float32List.fromList(row);
  } finally {
    input.release();
    options?.release();
    for (OrtValue? output in outputs) {
      output?.release();
    }
  }
}
