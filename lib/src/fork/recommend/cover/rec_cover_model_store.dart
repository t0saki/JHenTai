import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:path/path.dart';

/// Next to the database of the recommender
Directory coverModelDirectory() => Directory(join(recDatabaseFile().parent.path, 'fork_cover_model'));

enum RecCoverInstallError {
  /// The imported file isn't one of the known models
  unknownFile,

  /// The downloaded file isn't what was expected
  wrongFile,

  /// This device computes something else than the reference
  selfTestFailed,
}

/// Why a file can't be used as a cover model
class RecCoverInstallException implements Exception {
  final RecCoverInstallError reason;

  /// Only with [RecCoverInstallError.selfTestFailed]
  final double? cosine;

  const RecCoverInstallException(this.reason) : cosine = null;

  const RecCoverInstallException.selfTestFailed(double this.cosine) : reason = RecCoverInstallError.selfTestFailed;

  @override
  String toString() => 'The cover model was not installed: ${reason.name}${cosine == null ? '' : ', cosine $cosine'}';
}

/// Knows the models, which ones are installed and which one is in use: the one of the setting if its file is there, otherwise the built-in one.
class RecCoverModelStore {
  /// The built-in one first
  final List<RecCoverModelSpec> models;
  final Directory Function() _directory;

  RecCoverModelStore({this.models = recCoverModels, Directory Function()? directory}) : _directory = directory ?? coverModelDirectory;

  RecCoverModelSpec get builtIn => models.first;

  RecCoverModelSpec get active {
    String? id = recommendSetting.coverModel.value;

    /// Before there was that setting, an imported model was in use as long as its file was there. It could only be this one.
    id ??= mobileNetV4CoverModel.id;
    return models.where((model) => model.id == id && isInstalled(model)).firstOrNull ?? builtIn;
  }

  /// The built-in one always counts as installed, even if the app was built without it
  bool isInstalled(RecCoverModelSpec model) => fileOf(model)?.existsSync() ?? true;

  /// Null for the built-in model, which is an asset
  File? fileOf(RecCoverModelSpec model) => model.isBuiltIn ? null : File(join(_directory().path, '${model.id}.onnx'));

  /// Null if [file] isn't exactly one of the models that aren't built in
  Future<RecCoverModelSpec?> identify(File file) async {
    String path = file.path;
    String hash = await Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString());
    return models.where((model) => model.origin?.sha256 == hash).firstOrNull;
  }

  /// Where to put a file that isn't checked yet. It must end up in [install] or be deleted.
  Future<File> createPartialFile(RecCoverModelSpec model, {required bool isDownload}) async {
    await _directory().create(recursive: true);
    return File('${fileOf(model)!.path}.${isDownload ? 'download' : 'import'}$_partialSuffix');
  }

  static const String _partialSuffix = '.part';

  /// Makes the checked file [partial] the one of [model]. Doesn't change which model is in use.
  Future<void> install(File partial, RecCoverModelSpec model) async {
    /// The setting may name a model whose file is gone, or none at all
    String activeId = active.id;
    if (recommendSetting.coverModel.value != activeId) {
      await recommendSetting.saveCoverModel(activeId);
    }
    await partial.rename(fileOf(model)!.path);
  }

  Future<void> activate(RecCoverModelSpec model) => recommendSetting.saveCoverModel(model.id);

  Future<void> delete(RecCoverModelSpec model) async {
    if (active.id == model.id) {
      await activate(builtIn);
    }
    File? file = fileOf(model);
    if (file != null && await file.exists()) {
      await file.delete();
    }
  }

  /// What an app that ended during a download or an import left behind
  Future<void> deletePartialFiles() async {
    if (!await _directory().exists()) {
      return;
    }
    await for (FileSystemEntity file in _directory().list()) {
      if (file is File && (file.path.endsWith(_partialSuffix))) {
        await file.delete();
      }
    }
  }
}
