import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart' show ArchiveFile, InputFileStream, ZipFileEncoder, getCrc32;
import 'package:drift/drift.dart' show CouldNotRollBackException, QueryExecutor;
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:drift/native.dart' show SqliteException;
import 'package:intl/intl.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_download.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_config.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_data_check.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer_limits.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_zip_reader.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart';

enum RecTransferError {
  notLoggedIn,

  /// Another export or import is under way
  busy,

  /// The file isn't an export of the recommender
  unknownFile,

  /// Made by a newer version of the app
  newerVersion,
  damaged,

  /// The data in the file belongs to another account than the one that is logged in
  otherAccount,

  /// A cover model isn't the expected file or doesn't work on this device
  modelFailed,

  /// There is no room for the temporary files, or they can't be written
  storage,
  other,
}

/// Why nothing was exported or imported. Contains no paths, and nothing of an imported file but the id of a known model.
class RecTransferException implements Exception {
  final RecTransferError reason;

  /// Technical text
  final String? detail;

  /// Only with [RecTransferError.modelFailed]
  final String? model;

  const RecTransferException(this.reason, {this.detail, this.model});

  @override
  String toString() => 'RecTransferException(${[reason.name, if (model != null) model, if (detail != null) detail].join(', ')})';
}

/// What the user is told before an import
class RecImportSummary {
  /// Unix seconds
  final int createdAt;
  final String app;
  final String platform;
  final int favorites;

  /// Embeddings by cover model. Those of a model that is neither installed nor in the file are useless here.
  final List<({String model, int count, bool isUsable})> covers;

  /// The models in the file that aren't installed yet
  final List<RecCoverModelSpec> newModels;

  /// The model that will be in use
  final RecCoverModelSpec activeModel;

  const RecImportSummary({
    required this.createdAt,
    required this.app,
    required this.platform,
    required this.favorites,
    required this.covers,
    required this.newModels,
    required this.activeModel,
  });
}

/// The checked content of a file, unpacked. Ends in [RecTransfer.discard], whatever becomes of it.
class RecImport {
  final RecImportSummary summary;

  /// Everything unpacked but the models
  final Directory _directory;

  /// Not the one of the file, but a new one with its rows
  final File _database;

  /// As [RecommendSetting.toConfigString] writes it
  final String _setting;
  final SearchConfig _feed;
  final Map<RecCoverModelSpec, File> _models;

  /// The one that was in use, null if this version doesn't know it
  final RecCoverModelSpec? _activeModel;

  const RecImport._(this.summary, this._directory, this._database, this._setting, this._feed, this._models, this._activeModel);
}

typedef _Head = ({String manifest, String setting, String feed, Set<String> models});

typedef _Manifest = ({int createdAt, String app, String platform, String? activeModel});

/// Moves the state of the recommender between devices: its database, its settings, its feed and optionally the files of the installed cover
/// models, in one zip file.
///
/// Knows nothing about runs, [RecommendService] sees to it that nothing else uses the data meanwhile.
class RecTransfer {
  static const String format = 'jhentai-fork-recommend';
  static const int version = 1;

  static const String manifestEntry = 'manifest.json';
  static const String settingEntry = 'setting.json';
  static const String feedEntry = 'feed.json';
  static const String databaseEntry = 'fork_recommend.sqlite';

  static String modelEntry(RecCoverModelSpec model) => 'models/${model.id}.onnx';

  final RecDao _dao;
  final RecCoverBranch _coverBranch;
  final Directory Function() _tempDirectory;
  final QueryExecutor Function(File file, {required bool isReadOnly}) _openDatabase;
  final Future<String> Function() _appVersion;

  final Directory? Function() _documentsDirectory;
  final Directory Function() _systemTempDirectory;
  final String _operatingSystem;
  final RecTransferLimits limits;

  /// Whether the settings of the record under [RecKvKeys.pendingImport] are already those in use, but not stored yet
  bool _areSettingsApplied = false;

  RecTransfer({
    required RecDao dao,
    required RecCoverBranch coverBranch,
    Directory Function()? tempDirectory,
    QueryExecutor Function(File file, {required bool isReadOnly})? openDatabase,
    Future<String> Function()? appVersion,
    Directory? Function()? documentsDirectory,
    Directory Function()? systemTempDirectory,
    String? operatingSystem,
    this.limits = const RecTransferLimits(),
  })  : _dao = dao,
        _coverBranch = coverBranch,
        _tempDirectory = tempDirectory ?? (() => pathService.tempDir),
        _openDatabase = openDatabase ?? openForeignRecDatabase,
        _appVersion = appVersion ?? _readAppVersion,
        _documentsDirectory = documentsDirectory ?? (() => pathService.appDocDir),
        _systemTempDirectory = systemTempDirectory ?? (() => Directory.systemTemp),
        _operatingSystem = operatingSystem ?? Platform.operatingSystem;

  RecCoverModelStore get _store => _coverBranch.models;

  /// How the names of the directories begin. The rest is random: the directory for temporary files may be one for all users, and what another
  /// one has left there must not be in the way.
  static const String _exportPrefix = 'fork_recommend_export';
  static const String _importPrefix = 'fork_recommend_import';

  static Future<String> _readAppVersion() async {
    PackageInfo info = await PackageInfo.fromPlatform();
    return '${info.version}+${info.buildNumber}';
  }

  /// Also the exported files: who they were shared with may read them for a while, so nobody else deletes them. Never throws. Only for the start
  /// of the app, later the copies of the file picker may be in use.
  Future<void> deleteLeftovers() async {
    await _deleteOldExports();
    await _deleteOldImports();
    await _deletePickedCopies();
  }

  /// The file picker of a phone makes a copy, which is deleted after the import unless the app ends before. Not if the user has renamed the file:
  /// then nothing says that it is an export.
  Future<void> _deletePickedCopies() async {
    bool isExport(FileSystemEntity entity) => entity is File && isExportName(basename(entity.path));

    if (_operatingSystem == 'android') {
      /// Each one in a directory of its own
      await _forEach(() => Directory(join(_tempDirectory().path, 'file_picker')), (entity) async {
        if (entity is Directory) {
          await _deleteEach(() => entity, isExport);
        }
      });
    } else if (_operatingSystem == 'ios') {
      /// The same directory by two ways, see [RecPickedFiles.directories]
      await _deleteEach(_systemTempDirectory, isExport);
      Directory? documents = _documentsDirectory();
      if (documents != null) {
        await _deleteEach(() => Directory(join(documents.parent.path, 'tmp')), isExport);
      }
    }
  }

  Future<void> _deleteOldImports() async {
    await _deleteEach(_tempDirectory, (entity) => entity is Directory && basename(entity.path).startsWith(_importPrefix));
    try {
      await _store.deletePartialFiles(onlyTransfers: true);
    } catch (e) {
      log.warning('Delete the models of an old import failed', describeSafely(e));
    }
  }

  Future<void> _deleteOldExports() async {
    await _deleteEach(_tempDirectory, (entity) => entity is Directory && basename(entity.path).startsWith(_exportPrefix));

    /// On Android the plugin that shares a file makes a copy, and deletes it when something else is shared
    await _deleteEach(() => Directory(join(_tempDirectory().path, 'share_plus')), (entity) => entity is File && isExportName(basename(entity.path)));
  }

  /// What can't be deleted doesn't matter to the others, nor to who wants to start something new: it may belong to another user
  Future<void> _deleteEach(Directory Function() parent, bool Function(FileSystemEntity entity) isOld) {
    return _forEach(parent, (entity) async {
      if (isOld(entity)) {
        try {
          await entity.delete(recursive: true);
        } catch (e) {
          log.debug('Delete an old temporary file failed: ${describeSafely(e)}');
        }
      }
    });
  }

  /// Nothing if [parent] is a link: it may lead to files the user keeps. Only the directory for temporary files itself may be one, this app puts
  /// its files there as well.
  Future<void> _forEach(Directory Function() parent, Future<void> Function(FileSystemEntity entity) action) async {
    try {
      Directory directory = parent();
      if (!await directory.exists() || (directory.path != _tempDirectory().path && await FileSystemEntity.isLink(directory.path))) {
        return;
      }
      for (FileSystemEntity entity in await directory.list(followLinks: false).toList()) {
        await action(entity);
      }
    } catch (e) {
      log.warning('Look for old temporary files failed', describeSafely(e));
    }
  }

  static bool isExportName(String name) => _exportName.hasMatch(name);

  static final RegExp _exportName = RegExp('^${RegExp.escape(format)}-\\d{8}-\\d{6}\\.zip\$');

  // ---------------------------------------------------------------- saved copies

  /// Call this before the file picker of iOS saves the exported file [name]: it writes it into the documents of the app first, and leaves it
  /// there. If the app ends meanwhile, [deleteSavedCopy] finds it.
  Future<void> noteSavedCopy(String name) => _dao.setKv(RecKvKeys.savedCopy, name);

  /// The copy was taken care of
  Future<void> forgetSavedCopy() => _dao.deleteKv(RecKvKeys.savedCopy);

  /// Deletes the copy the app couldn't take care of, because it ended
  Future<void> deleteSavedCopy() async {
    String? name = await _dao.getKv(RecKvKeys.savedCopy);
    if (name == null) {
      return;
    }
    Directory? documents = _documentsDirectory();
    if (documents != null && isExportName(name)) {
      File copy = File(join(documents.path, name));
      if (await copy.exists()) {
        await copy.delete();
      }
    }
    await forgetSavedCopy();
  }

  // ---------------------------------------------------------------- export

  /// The models whose files can be exported
  List<RecCoverModelSpec> get installedModels => _store.models.where((model) => !model.isBuiltIn && _store.isInstalled(model)).toList();

  /// Deletes the previous exports. The result lies in a directory for temporary files.
  Future<File> export({required bool withModels, required DateTime now}) async {
    await _deleteOldExports();
    Directory directory = await _createPrivate(_exportPrefix);
    Directory work = await Directory(join(directory.path, 'work')).create(recursive: true);
    try {
      List<RecCoverModelSpec> models = withModels ? installedModels : const [];
      for (RecCoverModelSpec model in models) {
        await _checkInstalled(model);
      }

      String database = join(work.path, databaseEntry);
      await _dao.copyTo(File(database));
      String manifest = jsonEncode({
        'format': format,
        'version': version,
        'createdAt': now.millisecondsSinceEpoch ~/ 1000,
        'app': await _appVersion(),
        'platform': Platform.operatingSystem,
        'schemaVersion': RecDatabase.currentVersion,
        'models': [
          for (RecCoverModelSpec model in models) {'id': model.id, 'sha256': model.origin!.sha256, 'size': model.fileSize},
        ],

        /// The setting may name none, or one whose file is gone
        'activeModel': _store.active.id,
      });

      String archive = join(work.path, '$format-${DateFormat('yyyyMMdd-HHmmss', 'en_US').format(now)}.zip');
      await _writeArchive(
        archive,
        texts: {
          manifestEntry: manifest,
          settingEntry: recommendSetting.toConfigString(),
          feedEntry: jsonEncode(await RecFeedConfig.load()),
        },
        database: database,
        models: {for (RecCoverModelSpec model in models) modelEntry(model): _store.fileOf(model)!.path},
      );
      return await File(archive).rename(join(directory.path, basename(archive)));
    } finally {
      await _deleteDirectory(work);
    }
  }

  /// The import would refuse the whole file because of a damaged one
  Future<void> _checkInstalled(RecCoverModelSpec model) async {
    RecCoverModelSpec? found;
    try {
      found = await _store.identify(_store.fileOf(model)!);
    } on FileSystemException catch (e) {
      /// It is only read
      throw RecTransferException(RecTransferError.other, detail: describeSafely(e));
    }
    if (found?.id != model.id) {
      throw RecTransferException(RecTransferError.modelFailed, model: model.id, detail: 'the installed file is damaged');
    }
  }

  /// Nothing large is ever held in memory. The archive package copies in pieces what is stored or already compressed, but it would compress a
  /// file as a whole, so that is done here.
  static Future<void> _writeArchive(
    String archive, {
    required Map<String, String> texts,
    required String database,
    required Map<String, String> models,
  }) {
    return Isolate.run(() async {
      ZipFileEncoder encoder = ZipFileEncoder()..create(archive);
      try {
        for (MapEntry<String, String> text in texts.entries) {
          Uint8List bytes = utf8.encode(text.value);
          encoder.addArchiveFile(ArchiveFile(text.key, bytes.length, bytes));
        }

        int size = 0;
        int crc32 = 0;
        Stream<List<int>> content = File(database).openRead().map((bytes) {
          size += bytes.length;
          crc32 = getCrc32(bytes, crc32);
          return bytes;
        });
        File compressed = File('$database.deflated');
        await content.transform(ZLibEncoder(raw: true)).pipe(compressed.openWrite());

        /// Closes the stream as well
        encoder.addArchiveFile(ArchiveFile(databaseEntry, size, InputFileStream(compressed.path), ArchiveFile.DEFLATE)..crc32 = crc32);

        for (MapEntry<String, String> model in models.entries) {
          await encoder.addFile(File(model.value), model.key, ZipFileEncoder.STORE);
        }
      } finally {
        encoder.closeSync();
      }
    });
  }

  // ---------------------------------------------------------------- import

  /// Unpacks and checks everything in [archive], which may come from anywhere. Changes nothing but temporary files. Throws a
  /// [RecTransferException] if any of it can't be used for [member], the account that is logged in. Starts cover models.
  Future<RecImport> check(File archive, {required int member}) async {
    Map<RecCoverModelSpec, File> models = {};
    Directory? directory;
    await _deleteOldImports();
    try {
      directory = await _createPrivate(_importPrefix);

      Map<String, RecCoverModelSpec> knownModels = {
        for (RecCoverModelSpec model in _store.models)
          if (!model.isBuiltIn) modelEntry(model): model,
      };
      _Head head = await _readHead(archive.path, knownModels.keys.toSet());
      _Manifest manifest = _parseManifest(head.manifest);
      RecommendSetting setting = _parseSetting(head.setting);
      SearchConfig feed = _parseFeed(head.feed);

      File foreign = File(join(directory.path, databaseEntry));
      await _extract(archive.path, databaseEntry, foreign.path, maxSize: limits.databaseSize);
      File database = File(join(directory.path, 'staging.sqlite'));
      ({int favorites, List<({String model, int count})> covers}) content = await _checkDatabase(foreign, database, member: member);

      for (String entry in head.models) {
        RecCoverModelSpec model = knownModels[entry]!;
        if (!_store.isInstalled(model)) {
          File file = models[model] = await _store.createPartialFile(model, isDownload: false, isTransfer: true);
          await _checkModel(archive, model, file);
        }
      }

      bool isUsable(RecCoverModelSpec? model) => model != null && (_store.isInstalled(model) || models.containsKey(model));
      RecCoverModelSpec? archivedModel = _store.find(manifest.activeModel ?? setting.coverModel.value ?? '');
      return RecImport._(
        RecImportSummary(
          createdAt: manifest.createdAt,
          app: manifest.app,
          platform: manifest.platform,
          favorites: content.favorites,
          covers: [
            for (({String model, int count}) row in content.covers)
              (model: _shorten(row.model), count: row.count, isUsable: isUsable(_store.find(row.model))),
          ],
          newModels: models.keys.toList(),
          activeModel: isUsable(archivedModel) ? archivedModel! : _store.active,
        ),
        directory,
        database,
        setting.toConfigString(),
        feed,
        models,
        archivedModel,
      );
    } catch (e) {
      await _discard(models.values, directory);
      if (e is RecZipException) {
        throw RecTransferException(RecTransferError.damaged, detail: e.message);
      }
      rethrow;
    }
  }

  /// Entries with other names are ignored
  static Future<_Head> _readHead(String archive, Set<String> modelEntries) {
    return Isolate.run(() {
      RecZipReader reader;
      try {
        reader = RecZipReader(archive);
      } on RecZipException catch (e) {
        throw RecTransferException(RecTransferError.unknownFile, detail: e.message);
      }
      try {
        String readText(String name) {
          BytesBuilder bytes = BytesBuilder();
          reader.extract(_findEntry(reader, name), bytes.add, maxSize: RecConstants.transferMaxTextSize);
          return utf8.decode(bytes.takeBytes(), allowMalformed: true);
        }

        if (!reader.entries.any((entry) => entry.name == manifestEntry)) {
          throw const RecTransferException(RecTransferError.unknownFile, detail: 'no manifest');
        }
        return (
          manifest: readText(manifestEntry),
          setting: readText(settingEntry),
          feed: readText(feedEntry),
          models: {
            for (RecZipEntry entry in reader.entries)
              if (modelEntries.contains(entry.name)) entry.name,
          },
        );
      } finally {
        reader.close();
      }
    });
  }

  static RecZipEntry _findEntry(RecZipReader reader, String name) {
    List<RecZipEntry> entries = reader.entries.where((entry) => entry.name == name).toList();
    return entries.length == 1 ? entries.single : throw const RecZipException('an entry is missing or there twice');
  }

  /// [target] is where this app wants it, whatever the file says
  static Future<void> _extract(String archive, String entry, String target, {required int maxSize}) {
    return Isolate.run(() {
      RecZipReader reader = RecZipReader(archive);
      try {
        RandomAccessFile file = File(target).openSync(mode: FileMode.write);
        try {
          reader.extract(_findEntry(reader, entry), file.writeFromSync, maxSize: maxSize);
        } finally {
          file.closeSync();
        }
      } finally {
        reader.close();
      }
    });
  }

  static _Manifest _parseManifest(String text) {
    dynamic json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      json = null;
    }
    if (json is! Map || json['format'] != format) {
      throw const RecTransferException(RecTransferError.unknownFile, detail: 'another format');
    }

    /// The rest may mean something else in a newer version
    dynamic fileVersion = json['version'];
    if (fileVersion is int && fileVersion > version) {
      throw RecTransferException(RecTransferError.newerVersion, detail: 'format $fileVersion');
    }
    dynamic schemaVersion = json['schemaVersion'];
    if (schemaVersion is int && schemaVersion > RecDatabase.currentVersion) {
      throw RecTransferException(RecTransferError.newerVersion, detail: 'schema $schemaVersion');
    }
    dynamic createdAt = json['createdAt'];
    dynamic activeModel = json['activeModel'];
    if (fileVersion != version || schemaVersion is! int || createdAt is! int || createdAt < 0 || createdAt > maxRecTime) {
      throw const RecTransferException(RecTransferError.damaged, detail: 'manifest');
    }
    return (
      createdAt: createdAt,
      app: _shorten(json['app']),
      platform: _shorten(json['platform']),
      activeModel: activeModel is String ? activeModel : null,
    );
  }

  /// Of what comes from a file, only names in plain ASCII are shown
  static String _shorten(dynamic name) => name is String && RegExp(r'^[\w.+-]{1,40}$').hasMatch(name) ? name : '?';

  /// On top of the default values, so that nothing depends on the settings of this device
  static RecommendSetting _parseSetting(String text) {
    try {
      return RecommendSetting()..applyBeanConfig(text);
    } catch (_) {
      /// Other types than expected are no [Exception]s
      throw const RecTransferException(RecTransferError.damaged, detail: 'settings');
    }
  }

  static SearchConfig _parseFeed(String text) {
    try {
      SearchConfig feed = RecFeedConfig.parse(text);

      /// What the crawl does with it
      RecFeedCrawl.signatureOf(feed);
      return feed;
    } catch (_) {
      throw const RecTransferException(RecTransferError.damaged, detail: 'feed');
    }
  }

  /// Copies the rows of [foreign] into the new database [staging] and checks them there, then only that one is used. In the tables of the file the
  /// same query could find other rows than a copy takes, by another collation or a manipulated index. [foreign] is deleted.
  Future<({int favorites, List<({String model, int count})> covers})> _checkDatabase(File foreign, File staging, {required int member}) async {
    int? schemaVersion = await _readSchemaVersion(foreign);
    if (schemaVersion == null) {
      throw const RecTransferException(RecTransferError.damaged, detail: 'not a database of the recommender');
    }
    if (schemaVersion > RecDatabase.currentVersion) {
      throw RecTransferException(RecTransferError.newerVersion, detail: 'schema $schemaVersion');
    }

    /// No older version could export, 2 is the first one. Once there is a version 3, files of version 2 have to be accepted here: never bring the
    /// file itself up to date, which would work with its values before they are checked, but copy its tables and do it in [staging].
    if (schemaVersion < RecDatabase.currentVersion) {
      throw const RecTransferException(RecTransferError.damaged, detail: 'schema version');
    }

    void require(bool condition, String what) => condition ? null : throw RecDataException(what);
    try {
      /// The first query checks the schema
      int fileSize = await foreign.length();
      await _useDatabase(foreign, isReadOnly: true, (dao) async {
        require(await dao.hasColumnsOf(_dao), 'columns');

        /// Before anything that loads values
        require(await dao.isWithin(limits, fileSize: fileSize), 'size');
        require(await dao.isIntact(), 'structure of the database');
      });
      return await _useDatabase(staging, isReadOnly: false, (dao) async {
        await dao.replaceBy(foreign);
        await foreign.delete();
        await checkRecData(dao, models: _store.models);

        /// Missing if nothing was ever stored
        int? owner = await dao.getKvInt(RecKvKeys.memberId);
        if (owner != null && owner != member) {
          throw const RecTransferException(RecTransferError.otherAccount);
        }
        return (favorites: await dao.countFavorites(), covers: await dao.countEmbeddingsByModel());
      });
    } on RecTransferException {
      rethrow;
    } catch (e) {
      throw RecTransferException(
        isStorageError(e) ? RecTransferError.storage : RecTransferError.damaged,
        detail: e is RecDataException ? e.message : describeSafely(e),
      );
    }
  }

  /// Whether [e] says that there is no room for something, or that it can't be written. What is only read has errors of its own, see
  /// [RecZipReadException] and [_checkInstalled].
  static bool isStorageError(Object e) {
    Object cause = _causeOf(e);
    const int ioError = 10;
    const int full = 13;
    return cause is FileSystemException || (cause is SqliteException && (cause.resultCode == ioError || cause.resultCode == full));
  }

  Future<T> _useDatabase<T>(File file, Future<T> Function(RecDao dao) action, {required bool isReadOnly}) async {
    RecDao dao = RecDao(RecDatabase(_openDatabase(file, isReadOnly: isReadOnly)));
    try {
      return await action(dao);
    } finally {
      await dao.close();
    }
  }

  /// What `PRAGMA user_version` returns, read from the header: nothing is known about the file yet. Null if it isn't a database of this app.
  static Future<int?> _readSchemaVersion(File file) async {
    const int versionPosition = 60;

    /// Type of the first page, which holds the list of tables. If that isn't all of it, the page leads to others, and those may lead to each other:
    /// SQLite reads the list when it opens the file and would never come to an end. The real one is less than half a page long.
    const int pageTypePosition = 100;
    const int leaf = 0x0d;

    BytesBuilder header = BytesBuilder();
    await for (List<int> bytes in file.openRead(0, pageTypePosition + 1)) {
      header.add(bytes);
    }
    Uint8List bytes = header.takeBytes();
    bool isDatabase = bytes.length == pageTypePosition + 1 &&
        latin1.decode(bytes.sublist(0, 16)) == 'SQLite format 3\x00' &&
        bytes[pageTypePosition] == leaf;
    return isDatabase ? ByteData.sublistView(bytes).getInt32(versionPosition) : null;
  }

  Future<void> _checkModel(File archive, RecCoverModelSpec model, File target) async {
    try {
      await _extract(archive.path, modelEntry(model), target.path, maxSize: model.fileSize);
      await _coverBranch.verifyModel(model, target);
    } catch (e) {
      throw RecTransferException(
        isStorageError(e) ? RecTransferError.storage : RecTransferError.modelFailed,
        model: model.id,
        detail: e is RecCoverInstallException || e is RecZipException ? '$e' : describeSafely(e),
      );
    }
  }

  /// Replaces the data and the settings of this device. If anything fails, all of it is as before. What depends on the device stays: the
  /// [RecKvKeys.deviceLocal], the backend and the number of threads. The records of crashes only if the cover model stays the same.
  ///
  /// The settings and the feed are in another database, which can't be a part of the same transaction. So that transaction only stores what has to
  /// become of them, for [finishImport]. If that fails, the import has succeeded nevertheless.
  Future<void> apply(RecImport import, {required int member}) async {
    if (import._models.isNotEmpty) {
      /// Otherwise a new file could change which model is in use, even if the import fails
      await _store.fixActive();
    }
    RecCoverModelSpec previouslyActive = _store.active;
    List<File> installed = [];
    try {
      await _dao.replaceBy(import._database, beforeCommit: () async {
        await _dao.setKvInt(RecKvKeys.memberId, member);
        for (MapEntry<RecCoverModelSpec, File> entry in import._models.entries) {
          if (!_store.isInstalled(entry.key)) {
            await _store.putFile(entry.value, entry.key);
            installed.add(_store.fileOf(entry.key)!);
          }
        }

        RecCoverModelSpec? model = import._activeModel;
        RecCoverModelSpec active = model != null && _store.isInstalled(model) ? model : previouslyActive;
        RecommendSetting setting = RecommendSetting()..applyBeanConfig(import._setting);
        setting.coverModel.value = active.id;
        await _dao.setKvJson(RecKvKeys.pendingImport, {'setting': setting.toConfigString(), 'feed': jsonEncode(import._feed)});

        if (active.id != previouslyActive.id) {
          /// They were about the other model, see [RecCoverBranch.useModel]
          await _coverBranch.forgetCrashes();
          await _dao.deleteKv(RecKvKeys.coverLastError);
        }
      });
    } catch (_) {
      await _discard(installed, null);
      rethrow;
    }

    _areSettingsApplied = false;
    try {
      await finishImport();
    } catch (e, s) {
      log.error('Apply the settings of an import failed, try again later', describeSafely(e), s);
    }
  }

  /// Applies the settings and the feed of an import whose data is already here, if that wasn't done yet because the app ended or it failed.
  /// Returns whether there was one. The data must not be used before that: with another feed, a crawl would delete the candidates.
  ///
  /// The settings are applied only once, however often this has to be repeated: the user may have changed them meanwhile.
  Future<bool> finishImport() async {
    if (await _dao.getKv(RecKvKeys.pendingImport) == null) {
      return false;
    }

    /// Null if they are already stored
    RecommendSetting? setting;
    SearchConfig feed;
    String feedText;
    try {
      Map<String, dynamic> record = (await _dao.getKvJson(RecKvKeys.pendingImport))!;
      feedText = record['feed'] as String;
      feed = RecFeedConfig.parse(feedText);
      String? settingText = record['setting'] as String?;
      setting = settingText == null ? null : (RecommendSetting()..applyBeanConfig(settingText));
    } catch (e, s) {
      /// It won't get better
      log.error('The record of an import is damaged', describeSafely(e), s);
      await _dao.deleteKv(RecKvKeys.pendingImport);
      _areSettingsApplied = false;
      return false;
    }

    if (setting != null) {
      if (!_areSettingsApplied) {
        /// Those of now, the user or a crash may have changed them since the import
        setting.coverBackend.value = recommendSetting.coverBackend.value;
        setting.coverThreads.value = recommendSetting.coverThreads.value;
        recommendSetting.applyBeanConfig(setting.toConfigString());
        _areSettingsApplied = true;
      }
      await recommendSetting.saveBeanConfig();
      await _dao.setKvJson(RecKvKeys.pendingImport, {'feed': feedText});
      _areSettingsApplied = false;
    }

    /// Not a change of the feed: the data that is here belongs to it
    await RecFeedConfig.write(feed);
    await _dao.deleteKv(RecKvKeys.pendingImport);
    return true;
  }

  /// Deletes what [check] unpacked
  Future<void> discard(RecImport import) => _discard(import._models.values, import._directory);

  /// Never throws
  static Future<void> _discard(Iterable<File> files, Directory? directory) async {
    for (FileSystemEntity entity in [...files, if (directory != null) directory]) {
      try {
        if (await entity.exists()) {
          await entity.delete(recursive: true);
        }
      } catch (e) {
        log.warning('Delete the files of an import failed', describeSafely(e));
      }
    }
  }

  /// A new directory that only this user can look into. On Linux the directory for temporary files may be one for all users, and
  /// [Directory.createTemp] makes one that everybody can read. The other systems have a directory for each user or app.
  Future<Directory> _createPrivate(String prefix) async {
    Directory directory = await (await _tempDirectory().create(recursive: true)).createTemp('${prefix}_');
    if (Platform.isLinux && (await Process.run('chmod', ['700', directory.path])).exitCode != 0) {
      throw const FileSystemException('Could not make the directory private');
    }
    return directory;
  }

  static Future<void> _deleteDirectory(Directory directory) async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  }

  /// The error itself, without what drift wraps it in: that of its isolate, and that a transaction was already rolled back, eg: by a full disk
  static Object _causeOf(Object e) => switch (e) {
        DriftRemoteException(:Object remoteCause) => _causeOf(remoteCause),
        CouldNotRollBackException(:Object cause) => _causeOf(cause),
        _ => e,
      };

  /// Without paths, and without the text of SQLite, which may quote the file
  static String describeSafely(Object e) {
    Object cause = e is RecZipReadException ? e.cause : _causeOf(e);
    return cause is SqliteException ? 'SQLite ${cause.extendedResultCode}' : RecCoverDownloader.describeSafely(cause);
  }
}
