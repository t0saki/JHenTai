import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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

/// The image model
abstract class RecCoverEncoder {
  /// Makes the model ready. Only the first call does anything, unless that failed.
  Future<void> load();

  /// The raw output of the model for the result of [coverToNchw]. Loads the model if necessary.
  Future<Float32List> embed(Float32List nchw);

  /// Frees the model, the next use loads it again. Never throws.
  Future<void> release();
}

/// [file] is null for the built-in model
typedef RecCoverEncoderFactory = RecCoverEncoder Function(RecCoverModelSpec spec, File? file);

/// Runs the model with ONNX Runtime on the CPU.
///
/// All of it happens in one isolate of its own, creating the session included. [OrtSession.runAsync] isn't used: it converts the input in the
/// calling isolate, and never answers after an error of the runtime.
class RecOrtCoverEncoder implements RecCoverEncoder {
  static const int _threads = 2;

  final RecCoverModelSpec spec;

  /// Null if the model is an asset
  final File? file;
  final Future<ByteData> Function(String asset) _loadAsset;

  /// For the session and for each image
  final Duration timeout;

  Future<_OrtWorker>? _worker;

  RecOrtCoverEncoder(this.spec, this.file, {Future<ByteData> Function(String asset)? loadAsset, this.timeout = const Duration(minutes: 1)})
      : _loadAsset = loadAsset ?? rootBundle.load;

  Future<_OrtWorker> _startWorker() async {
    if (file != null) {
      return await file!.exists() ? _OrtWorker.start(spec, path: file!.path, timeout: timeout) : throw RecCoverModelMissingException(file!.path);
    }
    try {
      return await _OrtWorker.start(spec, bytes: await _loadAsset(spec.asset!), timeout: timeout);
    } on FlutterError {
      throw RecCoverModelMissingException(spec.asset!);
    }
  }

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
        worker.stop();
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
      (await current)?.stop();
    } catch (_) {
      /// It couldn't be loaded, who wanted that knows about it
    }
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
typedef _OrtWorkerSetup = ({SendPort replies, TransferableTypedData? bytes, String? path, String inputName, String outputName, int inputSize});

typedef _OrtRequest = ({int id, TransferableTypedData input});

/// Either [output] or [error]
typedef _OrtReply = ({int id, Float32List? output, String? error});

/// The side of the isolate that uses the model
class _OrtWorker {
  final ReceivePort _replies = ReceivePort('cover model');
  final Completer<SendPort> _ready = Completer();
  final Map<int, Completer<Float32List>> _pending = {};
  late final SendPort _requests;
  int _lastId = 0;
  bool _isAlive = true;

  bool get isAlive => _isAlive;

  _OrtWorker._() {
    _replies.listen(_onMessage);
  }

  static Future<_OrtWorker> start(RecCoverModelSpec spec, {ByteData? bytes, String? path, required Duration timeout}) async {
    _OrtWorker worker = _OrtWorker._();
    Isolate? isolate;
    try {
      _OrtWorkerSetup setup = (
        replies: worker._replies.sendPort,
        bytes: bytes == null ? null : TransferableTypedData.fromList([bytes]),
        path: path,
        inputName: spec.inputName,
        outputName: spec.outputName,
        inputSize: spec.inputSize,
      );
      isolate = await Isolate.spawn(
        _runOrtWorker,
        setup,
        onError: worker._replies.sendPort,
        onExit: worker._replies.sendPort,
        debugName: 'cover model',
      );
      worker._requests = await worker._ready.future.timeout(timeout);
      return worker;
    } catch (_) {
      isolate?.kill(priority: Isolate.immediate);
      worker._close('The cover model could not be loaded');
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

  /// After the image it works on, if any
  void stop() {
    if (_isAlive) {
      _requests.send(null);
      _close('The cover model was released');
    }
  }

  void _onMessage(dynamic message) {
    switch (message) {
      case SendPort requests:
        _ready.complete(requests);
      case _OrtReply reply:
        Completer<Float32List>? completer = _pending.remove(reply.id);
        reply.output != null ? completer?.complete(reply.output) : completer?.completeError(StateError(reply.error ?? 'No output'));
      case [Object? error, ...]:
        _close('$error');
      default:

        /// The end of the isolate
        _close('The isolate of the cover model has ended');
    }
  }

  void _close(String reason) {
    if (!_isAlive) {
      return;
    }
    _isAlive = false;
    _replies.close();
    if (!_ready.isCompleted) {
      /// Nobody may be waiting any more
      _ready.future.ignore();
      _ready.completeError(StateError(reason));
    }
    for (Completer<Float32List> completer in _pending.values) {
      completer.future.ignore();
      completer.completeError(StateError(reason));
    }
    _pending.clear();
  }
}

/// The isolate. An error before it is ready ends it and is reported by the error port.
Future<void> _runOrtWorker(_OrtWorkerSetup setup) async {
  OrtEnv.instance.init();
  OrtSessionOptions options = OrtSessionOptions()
    ..setIntraOpNumThreads(RecOrtCoverEncoder._threads)
    ..setInterOpNumThreads(1)
    ..setSessionGraphOptimizationLevel(GraphOptimizationLevel.ortEnableAll);
  OrtSession session;
  try {
    if (setup.bytes != null) {
      session = OrtSession.fromBuffer(setup.bytes!.materialize().asUint8List(), options);
    } else if (Platform.isWindows) {
      /// The package passes paths in the wrong encoding there
      session = OrtSession.fromBuffer(await File(setup.path!).readAsBytes(), options);
    } else {
      session = OrtSession.fromFile(File(setup.path!), options);
    }
  } finally {
    options.release();
  }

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
  await session.release();
  OrtEnv.instance.release();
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
