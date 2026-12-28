import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:path/path.dart';

/// Next to the database of the recommender
Directory coverModelDirectory() => Directory(join(recDatabaseFile().parent.path, 'fork_cover_model'));

/// Why a file can't be used as the cover model
class RecCoverImportException implements Exception {
  /// What the self-test gave, null if the file isn't one of the known models
  final double? cosine;

  const RecCoverImportException.unknownFile() : cosine = null;

  const RecCoverImportException.selfTestFailed(double this.cosine);

  bool get isUnknownFile => cosine == null;

  @override
  String toString() => isUnknownFile ? 'Not a known model file' : 'The self-test of the model failed, cosine $cosine';
}

/// Knows the models and which of them is in use: an imported one if its file is there, otherwise the built-in one. The file is the setting,
/// so it can't point to a model that is gone.
class RecCoverModelStore {
  /// The built-in one first
  final List<RecCoverModelSpec> models;
  final Directory Function() _directory;

  RecCoverModelStore({this.models = recCoverModels, Directory Function()? directory}) : _directory = directory ?? coverModelDirectory;

  RecCoverModelSpec get active {
    return models.firstWhere((model) => model.isImported && fileOf(model)!.existsSync(), orElse: () => models.first);
  }

  /// Null for the built-in model, which is an asset
  File? fileOf(RecCoverModelSpec model) => model.isImported ? File(join(_directory().path, '${model.id}.onnx')) : null;

  /// Null if [file] isn't exactly one of the models that can be imported
  Future<RecCoverModelSpec?> identify(File file) async {
    String path = file.path;
    String hash = await Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString());
    return models.where((model) => model.isImported && model.importSha256 == hash).firstOrNull;
  }

  /// Copies [source] to where it doesn't count as imported yet. Then either call [activate] or delete the copy.
  Future<File> stage(File source, RecCoverModelSpec model) async {
    await _directory().create(recursive: true);
    File staged = File('${fileOf(model)!.path}.part');
    try {
      return await source.copy(staged.path);
    } catch (_) {
      /// Usually the disk is full
      if (await staged.exists()) {
        await staged.delete();
      }
      rethrow;
    }
  }

  Future<void> activate(File staged, RecCoverModelSpec model) async {
    await staged.rename(fileOf(model)!.path);
    for (RecCoverModelSpec other in models) {
      File? file = other.id == model.id ? null : fileOf(other);
      if (file != null && await file.exists()) {
        await file.delete();
      }
    }
  }

  /// Back to the built-in model
  Future<void> deleteImported() async {
    if (await _directory().exists()) {
      await _directory().delete(recursive: true);
    }
  }
}
