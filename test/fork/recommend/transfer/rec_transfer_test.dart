import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show ArchiveFile, OutputStream, ZipDecoder, ZipEncoder;
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show CouldNotRollBackException, LazyDatabase, QueryExecutor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_favorite_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_metadata_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_config.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_data_check.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_database_header.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer_limits.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' show Database, Row, sqlite3;

import '../../filter_test_util.dart';
import '../cover/rec_cover_test_util.dart';
import '../rec_test_util.dart';

/// Larger than all buffers, and no multiple of them
final Uint8List _bigModelBytes = Uint8List.fromList(List.generate((5 << 19) + 7, (i) => (i * 2654435761 >> 13) & 255));

final RecCoverModelSpec _bigSpec = RecCoverModelSpec(
  id: 'big',
  description: 'description',
  fileSize: _bigModelBytes.length,
  origin: RecCoverModelOrigin(
    url: 'https://models.test/big.onnx',
    sha256: sha256.convert(_bigModelBytes).toString(),
    page: 'https://models.test',
    needsToken: false,
  ),
  inputSize: 2,
  mean: const [0, 0, 0],
  std: const [1, 1, 1],
  dimension: 3,
  inputName: 'in',
  outputName: 'out',
  openDimensions: const {},
  int8Scale: 254,
  selfTestImageAsset: 'image',
  selfTestVectorAsset: 'vector',
);

class _FailingLocalConfigService extends InMemoryLocalConfigService {
  /// How many of the next writes fail
  int failures = 0;
  int _failed = 0;

  /// Null for any
  ConfigEnum? failingKey;

  /// Every write that begins now waits for this
  Future<void>? gate;

  /// How many writes have begun
  int begun = 0;

  @override
  Future<int> write({required ConfigEnum configKey, String subConfigKey = LocalConfigService.defaultSubConfigKey, required String value}) {
    begun++;
    if (failures > 0 && (failingKey ?? configKey) == configKey) {
      failures--;
      throw FileSystemException('No space left ${++_failed}', '/secret/path');
    }
    Future<int> write() => super.write(configKey: configKey, subConfigKey: subConfigKey, value: value);
    return gate == null ? write() : gate!.then((_) => write());
  }
}

class _HookedDao extends RecDao {
  /// Called as the last thing before the live data is committed
  Future<void> Function()? beforeCommit;

  /// Called before anything else can happen after it
  void Function()? afterCommit;

  /// Called when the database was copied for an export, with the directory of the copy
  Future<void> Function(Directory directory)? onCopied;

  /// How often the settings of an import can't be taken out of its record
  int rewriteFailures = 0;

  _HookedDao(super.db);

  @override
  Future<void> setKvJson(String key, Map<String, dynamic> value) async {
    if (rewriteFailures > 0 && key == RecKvKeys.pendingImport && !value.containsKey('setting')) {
      rewriteFailures--;
      throw SqliteException(13, 'full');
    }
    await super.setKvJson(key, value);
  }

  @override
  Future<void> copyTo(File file) async {
    await super.copyTo(file);
    await onCopied?.call(file.parent);
  }

  /// What a full disk is to SQLite, with a real error
  Future<void> fill() async {
    int pages = (await db.customSelect('PRAGMA page_count').getSingle()).data.values.single as int;
    await db.customSelect('PRAGMA max_page_count = $pages').get();
    try {
      await db.customStatement('CREATE TABLE full AS SELECT hex(zeroblob(1000000))');
    } finally {
      await db.customSelect('PRAGMA max_page_count = 1000000').get();
    }
  }

  @override
  Future<void> replaceBy(File file, {Future<void> Function()? beforeCommit}) async {
    await super.replaceBy(file, beforeCommit: () async {
      await beforeCommit?.call();
      await this.beforeCommit?.call();
    });
    afterCommit?.call();
  }
}

/// Everything one installation of the app has. The globals are those of the one that was used last.
class _Device {
  final Directory root;
  final _HookedDao dao;
  final FakeClock clock = FakeClock();
  final _FailingLocalConfigService config = _FailingLocalConfigService();
  RecommendSetting setting;
  late final RecCoverModelStore store = RecCoverModelStore(
    models: [testCoverSpec, importableTestSpec, otherTestSpec, _bigSpec],
    directory: () => Directory(p.join(root.path, 'models')),
  );

  /// Every start of a model, with its file
  final List<String?> tested = [];
  void Function(FakeCoverEncoder encoder) onCreateEncoder = (_) {};
  Future<FavoritePage> Function() fetchFavorites = () async => const FavoritePage(rows: [], nextCursor: null);
  Future<TrainingOutput> Function(TrainingInput input) train = (input) async => trainModel(input);
  int? member = 1;
  late final RecommendService service;
  late final RecCoverBranch branch;

  _Device(this.root, String operatingSystem)
      : dao = _HookedDao(RecDatabase(NativeDatabase.createInBackground(File(p.join(root.path, 'live.sqlite')), isolateSetup: useHostSqlite))),
        setting = RecommendSetting(operatingSystem: operatingSystem) {
    branch = RecCoverBranch(
      dao: dao,
      models: store,
      source: FakeCoverSource(),
      createEncoder: (_, file, __) {
        tested.add(file?.path);
        FakeCoverEncoder encoder = FakeCoverEncoder();
        onCreateEncoder(encoder);
        return encoder;
      },
      decode: fakeDecodeCover,
      loadAsset: loadTestAsset,
    );
    service = buildService();
  }

  RecommendService buildService() {
    RecRequestGate gate = clock.gate(dao);
    return RecommendService(
      dao: dao,
      gate: gate,
      favoriteSync: RecFavoriteSync(dao: dao, gate: gate, fetchPage: (_) => fetchFavorites()),
      metadataSync: RecMetadataSync(dao: dao, gate: gate, fetchMetadata: (_) async => []),
      feedCrawl: RecFeedCrawl(dao: dao, gate: gate, fetchPage: (_, __) async => const FeedPage(rows: [])),
      coverBranch: branch,
      transfer: buildTransfer(),
      memberId: () => member,
      loadBackground: () async => encodeBackground([for (int i = 1; i <= 60; i++) {'g': i, 'c': 'Manga', 't': 'x', 'p': 1, 'x': ['artist:other']}]),
      train: (input) => train(input),
      autoRefreshDelay: const Duration(days: 1),
    );
  }

  /// The next start of the app: nothing is known but what was stored
  Future<RecommendService> restart() async {
    setting = RecommendSetting(operatingSystem: 'ios');
    use();
    await setting.initBean();
    RecommendService next = buildService();
    await next.doInitBean();
    return next;
  }

  RecTransfer buildTransfer({
    RecTransferLimits limits = const RecTransferLimits(),
    String operatingSystem = 'linux',
    QueryExecutor Function(File file, {required bool isReadOnly})? openDatabase,
  }) =>
      RecTransfer(
        dao: dao,
        coverBranch: branch,
        tempDirectory: () => temp,
        openDatabase: openDatabase ??
            (file, {required isReadOnly}) => openForeignRecDatabase(file, isReadOnly: isReadOnly, isolateSetup: useHostSqlite),
        appVersion: () async => '8.0.14+328',
        documentsDirectory: () => documents,
        systemTempDirectory: () => systemTemp,
        operatingSystem: operatingSystem,
        limits: limits,
      );

  String? get feed => config.values[(ConfigEnum.searchConfig, RecFeedConfig.key)];

  Future<void> crawl() => RecFeedCrawl(dao: dao, gate: clock.gate(dao), fetchPage: (_, __) async => const FeedPage(rows: [])).crawl(RecFeedConfig.parse(feed!));

  Directory get documents => Directory(p.join(root.path, 'documents'));

  Directory get systemTemp => Directory(p.join(root.path, 'system'));

  /// With characters that would end a string in SQL
  Directory get temp => Directory(p.join(root.path, "it's temporary"));

  void use() {
    recommendSetting = setting;
    localConfigService = config;
  }

  void install(RecCoverModelSpec model, List<int> bytes) => store.fileOf(model)!
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  /// Everything in the database, by table
  Future<Map<String, List<Map<String, Object?>>>> dump() async => {
        for (String table in RecDatabase.tables)
          table: [for (var row in await dao.db.customSelect('SELECT * FROM $table ORDER BY 1').get()) row.data],
      };

  Map<String, dynamic> get settings => jsonDecode(setting.toConfigString());

  Future<void> putKv(Map<String, String> values) async {
    for (MapEntry<String, String> entry in values.entries) {
      await dao.setKv(entry.key, entry.value);
    }
  }

  /// Names of all files that should not outlive an export or import
  List<String> leftovers() {
    return [
      for (Directory directory in [temp, Directory(p.join(root.path, 'models'))])
        if (directory.existsSync())
          for (FileSystemEntity file in directory.listSync(recursive: true))
            if (file is File && !RegExp(r'^(imported|other|big)\.onnx$').hasMatch(p.basename(file.path))) p.basename(file.path),
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpLog();
  setUpCoverSettings();
  tearDown(Get.reset);

  const Set<String> deviceLocal = {
    'cooldown_until', 'last_auto_refresh_at', 'cover_last_error', 'cover_starting', 'cover_unfinished_starts', 'cover_backend_problem', //
    'pending_import', 'saved_copy',
  };

  late Directory root;
  late _Device source;
  late _Device target;
  late List<RecImportSummary> confirmed;

  _Device build(String name, String operatingSystem) {
    _Device device = _Device(Directory(p.join(root.path, name))..createSync(), operatingSystem);
    device.temp.createSync();
    addTearDown(device.dao.close);
    return device;
  }

  /// A few rows in every table, different on both
  Future<void> fill(_Device device, int seed) async {
    RecDao dao = device.dao;
    await dao.setKvInt(RecKvKeys.memberId, 1);
    await dao.upsertFavorites([
      for (int i = 0; i < 3 + seed; i++) RecFavorite(gid: 10000 * seed + i, token: 't$i', favcat: i.isEven ? null : i, favedAt: i.isEven ? 100 + i : null, seq: -i),
    ]);
    await dao.insertCandidates(
      [for (int i = 0; i < 5; i++) buildRecGallery(20000 * seed + i, title: "It's 中文 \$i", thumb: 'https://ehgt.org/$i.webp', tags: ['artist:x'])],
      source: 'feed',
      now: 1000 + seed,
    );
    await dao.setCandidateState(20000 * seed, RecCandidateState.dismissed);
    await dao.saveModel(TrainingOutput(weights: {'t:artist:$seed': 1.5, 'k:manga': -0.25 * seed}, bias: 0.5, nPos: 1, nNeg: 2, durationMs: 3), trainedAt: 5000);
    await dao.updateScores({20000 * seed + 1: 1.25}, modelVersion: 1);
    await dao.putCover(10000 * seed, model: testModelId, embedding: Int8List.fromList([1, -2, seed]), now: 7);
    await dao.putCoverFailure(10000 * seed + 1, model: testModelId, failedAt: 5, now: 8);
    await dao.putHHDownload((gid: seed, ts: 5, resolution: 'org'));
    await device.putKv({
      RecKvKeys.favFullDoneAt: '100$seed', RecKvKeys.feedSignature: 'feed $seed', RecKvKeys.lastRefreshAt: '200$seed', //
      RecKvKeys.creatorCrawled: '{"artist:x": $seed}', RecKvKeys.feedHighWater: '300$seed', RecKvKeys.favChanges: '$seed',
    });
    Float64List vector(double x) => Float64List.fromList([x, 1, 2]);
    await dao.saveCoverHead(
      RecCoverTrainingOutput(mean: vector(0), inverseStd: vector(1), weights: vector(seed / 2), nPos: 1, nNeg: 2, durationMs: 3),
      model: testModelId,
      trainedAt: 5000,
      embeddedPositives: 1,
      embeddedNegatives: 2,
    );
  }

  setUp(() async {
    useHostSqlite();
    root = Directory.systemTemp.createTempSync('jhentai_rec_transfer_test_');
    addTearDown(() => root.deleteSync(recursive: true));
    LocalConfigService original = localConfigService;
    addTearDown(() => localConfigService = original);
    source = build('source', 'android');
    target = build('target', 'ios');
    confirmed = [];
    await fill(source, 1);
    await fill(target, 2);
    target.use();
  });

  Future<File> export({bool withModels = false}) async {
    source.use();
    File file = await source.service.exportData(withModels: withModels);
    target.use();
    return file;
  }

  Future<bool> import(File file, {bool isConfirmed = true, FutureOr<void> Function()? onConfirm}) {
    return target.service.importData(file.path, confirm: (summary) async {
      confirmed.add(summary);
      await onConfirm?.call();
      return isConfirmed;
    });
  }

  Map<String, Uint8List> unzip(File file) => {
        for (ArchiveFile entry in ZipDecoder().decodeBytes(file.readAsBytesSync(), verify: true)) entry.name: Uint8List.fromList(entry.content as List<int>),
      };

  File zip(Map<String, List<int>> entries, {Map<String, List<int>> more = const {}}) {
    /// Not by an Archive of the package, in which a name can't be there twice
    OutputStream output = OutputStream();
    ZipEncoder encoder = ZipEncoder()..startEncode(output);
    for (Map<String, List<int>> part in [entries, more]) {
      part.forEach((name, bytes) => encoder.addFile(ArchiveFile(name, bytes.length, Uint8List.fromList(bytes))));
    }
    encoder.endEncode();
    return File(p.join(root.path, 'crafted.zip'))..writeAsBytesSync(output.getBytes());
  }

  Future<Map<String, Uint8List>> content({bool withModels = false}) async => unzip(await export(withModels: withModels));

  Map<String, Uint8List> withManifest(Map<String, Uint8List> entries, Map<String, Object?> changes) => {
        ...entries,
        RecTransfer.manifestEntry: utf8.encode(jsonEncode({...jsonDecode(utf8.decode(entries[RecTransfer.manifestEntry]!)) as Map, ...changes})),
      };

  /// The database in [entries] after [change]
  Map<String, Uint8List> withDatabase(Map<String, Uint8List> entries, void Function(void Function(String sql) execute) change) {
    File file = File(p.join(root.path, 'changed.sqlite'))..writeAsBytesSync(entries[RecTransfer.databaseEntry]!);
    Database database = sqlite3.open(file.path);
    change(database.execute);
    database.dispose();
    return {...entries, RecTransfer.databaseEntry: file.readAsBytesSync()};
  }

  Matcher throwsTransfer(RecTransferError reason) => throwsA(isA<RecTransferException>().having((e) => e.reason, 'reason', reason));

  /// [file] is refused before the user is asked, and nothing has changed
  Future<void> expectRefused(File file, RecTransferError reason) async {
    Map<String, Object> before = await target.dump();
    String config = target.setting.toConfigString();
    String? feed = target.feed;
    int count = confirmed.length;
    await expectLater(import(file), throwsTransfer(reason));
    expect(await target.dump(), before);
    expect(target.feed, feed);
    expect([target.setting.toConfigString(), confirmed.length, target.leftovers(), target.service.transferStep], [config, count, isEmpty, null]);
  }

  test('the device-local keys', () => expect(RecKvKeys.deviceLocal, deviceLocal));

  group('export', () {
    test('consists of the manifest, the settings and a copy of the database', () async {
      source.install(importableTestSpec, utf8.encode(importableTestBytes));
      source.setting.retentionDays.value = 60;
      File file = await export();
      expect(p.basename(file.path), matches(RegExp(r'^jhentai-fork-recommend-\d{8}-\d{6}\.zip$')));
      expect(p.isWithin(source.temp.path, file.path), isTrue);
      expect(source.leftovers(), [p.basename(file.path)]);

      Map<String, Uint8List> entries = unzip(file);
      expect(entries.keys, ['manifest.json', 'setting.json', 'feed.json', 'fork_recommend.sqlite']);
      expect(jsonDecode(utf8.decode(entries['manifest.json']!)), {
        'format': 'jhentai-fork-recommend', 'version': 1, 'createdAt': source.clock.seconds, 'app': '8.0.14+328', //
        'platform': Platform.operatingSystem, 'schemaVersion': 2, 'models': [], 'activeModel': testModelId,
      });
      expect(utf8.decode(entries['setting.json']!), source.setting.toConfigString());
      expect(jsonDecode(utf8.decode(entries['feed.json']!)), jsonDecode(jsonEncode(RecFeedConfig.defaultFeed())));
      expect(file.parent.statSync().mode & 0x3f, 0, reason: 'only this user can look into the directory');
    });

    test('contains the installed models if wanted, not compressed', () async {
      source.install(importableTestSpec, utf8.encode(importableTestBytes));
      source.install(_bigSpec, _bigModelBytes);
      expect(source.service.exportableModels, [importableTestSpec, _bigSpec]);
      File file = await export(withModels: true);
      Map<String, Uint8List> entries = unzip(file);
      expect(entries.keys, ['manifest.json', 'setting.json', 'feed.json', 'fork_recommend.sqlite', 'models/imported.onnx', 'models/big.onnx']);
      expect(entries['models/big.onnx'], _bigModelBytes);
      expect(jsonDecode(utf8.decode(entries['manifest.json']!))['models'], [
        {'id': 'imported', 'sha256': importableTestSpec.origin!.sha256, 'size': 14},
        {'id': 'big', 'sha256': _bigSpec.origin!.sha256, 'size': _bigModelBytes.length},
      ]);
      Map<String, int> methods = {for (ArchiveFile entry in ZipDecoder().decodeBytes(file.readAsBytesSync())) entry.name: entry.compressionType!};
      expect([methods['models/big.onnx'], methods['fork_recommend.sqlite']], [ArchiveFile.STORE, ArchiveFile.DEFLATE]);
    });

    test('a damaged model is noticed now, not by the import', () async {
      source.install(importableTestSpec, [1, 2]);
      source.use();
      await expectLater(source.service.exportData(withModels: true), throwsTransfer(RecTransferError.modelFailed));
      expect(source.leftovers(), isEmpty);
      expect(await source.service.exportData(withModels: false), isA<File>());
    });

    test('the previous one is deleted by the next one, and by the app start', () async {
      File first = await export();
      source.clock.now = source.clock.now.add(const Duration(seconds: 1));
      File second = await export();
      expect([first.existsSync(), second.existsSync()], [false, true]);
      source.use();
      await source.service.doAfterBeanReady();
      expect(source.leftovers(), isEmpty);
    });

    test('needs a login, and only one goes on at a time', () async {
      source.use();
      source.member = null;
      await expectLater(source.service.exportData(withModels: false), throwsTransfer(RecTransferError.notLoggedIn));
      source.member = 1;
      Future<File> first = source.service.exportData(withModels: false);
      expect(source.service.transferStep, RecTransferStep.exporting);
      await expectLater(source.service.exportData(withModels: false), throwsTransfer(RecTransferError.busy));
      await expectLater(source.service.importData('x', confirm: (_) async => true), throwsTransfer(RecTransferError.busy));
      await first;
      expect(source.service.transferStep, isNull);
    });
  });

  group('import', () {
    test('replaces all tables and the settings, but nothing that is about the device', () async {
      source.setting
        ..autoRefresh.value = false
        ..retentionDays.value = 60
        ..maxPagesPerRefresh.value = 16
        ..coversPerRefresh.value = 600
        ..coverBackend.value = RecCoverBackend.nnapi
        ..coverThreads.value = 4;
      target.setting.coverBackend.value = RecCoverBackend.coreMlProgram;
      await source.putKv({for (String key in deviceLocal) key: 'source'});
      await source.dao.setKvInt(RecKvKeys.cooldownUntil, source.clock.seconds + 100);
      await target.putKv({RecKvKeys.coverStarting: 'install', RecKvKeys.coverUnfinishedStarts: '2', RecKvKeys.coverBackendProblem: 'failed:xnnpack', RecKvKeys.favFullCursor: 'gone'});
      File file = await export();

      await target.service.reloadState();
      expect(target.service.stats.favorites, 5);
      expect((await target.service.topFeatures()).positive.single.feature, 't:artist:2');
      Set<String> updates = {};
      for (String id in [RecommendService.statsId, RecommendService.rankingId, RecommendService.resetId, RecommendService.coverModelsId]) {
        target.service.addListenerId(id, () => updates.add(id));
      }

      Map<String, List<Map<String, Object?>>> expected = await source.dump();
      Map<String, String> kv(Map<String, List<Map<String, Object?>>> dump) => {for (var row in dump['rec_kv']!) row['k'] as String: row['v'] as String};
      Map<String, String> localKv = kv(await target.dump());
      expect(await import(file), isTrue);
      Map<String, List<Map<String, Object?>>> actual = await target.dump();
      for (String table in RecDatabase.tables.where((table) => table != 'rec_kv')) {
        expect(expected[table], isNotEmpty, reason: table);
        expect(actual[table], expected[table], reason: table);
      }
      expect(kv(actual), {
        for (MapEntry<String, String> entry in kv(expected).entries)
          if (!deviceLocal.contains(entry.key)) entry.key: entry.value,
        for (MapEntry<String, String> entry in localKv.entries)
          if (deviceLocal.contains(entry.key)) entry.key: entry.value,
      });

      expect(target.settings, {...source.settings, 'coverModel': testModelId, 'coverBackend': 'coreMlProgram', 'coverThreads': 2});
      expect(target.config.values[(ConfigEnum.recommendSetting, '')], target.setting.toConfigString());

      /// Nothing in memory is that of before
      expect(updates, hasLength(4));
      expect([target.service.stats.favorites, target.service.stats.favoritesSyncedAt, target.service.cooldownUntil], [4, 1001, null]);
      expect((await target.service.topFeatures()).positive.single.feature, 't:artist:1');
      expect([target.leftovers(), target.service.transferStep], [isEmpty, null]);

      RecImportSummary summary = confirmed.single;
      expect([summary.createdAt, summary.app, summary.platform, summary.favorites], [source.clock.seconds, '8.0.14+328', Platform.operatingSystem, 4]);
      expect(summary.covers, [(model: testModelId, count: 1, isUsable: true)]);
      expect([summary.newModels, summary.activeModel], [isEmpty, testCoverSpec]);

      /// The same again, and the database is still usable
      expect(await import(file), isTrue);
      expect(await target.dump(), actual);
      await target.service.dismiss(20001);
      expect((await target.dao.getCandidate(20001))!.state, RecCandidateState.dismissed);
    });

    test('a refusal changes nothing', () async {
      Map<String, Object> before = await target.dump();
      expect(await import(await export(), isConfirmed: false), isFalse);
      expect([await target.dump(), target.leftovers()], [before, isEmpty]);
    });

    test('a file of an older version is refused before it is opened, none could export', () async {
      Map<String, Uint8List> entries = withDatabase(await content(), (execute) {
        execute('DROP TABLE rec_cover');
        execute('PRAGMA user_version = 1');
      });
      List<String> opened = [];
      RecTransfer transfer = target.buildTransfer(openDatabase: (file, {required isReadOnly}) {
        opened.add(file.path);
        return openForeignRecDatabase(file, isReadOnly: isReadOnly, isolateSetup: useHostSqlite);
      });
      await expectLater(
        transfer.check(zip(withManifest(entries, {'schemaVersion': 1})), member: 1),
        throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.damaged, 'schema version'))),
      );
      expect([opened, target.leftovers()], [isEmpty, isEmpty]);
    });

    test('the order of the columns does not matter', () async {
      Map<String, Uint8List> entries = withDatabase(await content(), (execute) {
        execute('CREATE TABLE x (resolution TEXT NOT NULL, gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL)');
        execute('INSERT INTO x (gid, ts, resolution) SELECT gid, ts, resolution FROM rec_hh');
        execute('DROP TABLE rec_hh');
        execute('ALTER TABLE x RENAME TO rec_hh');
      });
      expect(await import(zip(entries)), isTrue);
      expect(await target.dao.getHHDownload(1), (gid: 1, ts: 5, resolution: 'org'));
    });

    test('other entries are ignored, whatever their names are', () async {
      Map<String, List<int>> evil = {
        for (String name in ['../evil', '/evil', r'..\evil', 'models/../../evil', 'models/unknown.onnx', 'models/$testModelId.onnx', 'x/manifest.json', '../fork_recommend.sqlite'])
          name: utf8.encode('evil'),
      };
      Set<String> files() => {for (FileSystemEntity file in root.listSync(recursive: true)) file.path};
      File file = zip(await content(), more: evil);
      Set<String> before = files();
      List<String> created = [];
      List<int> modes = [];
      expect(await import(file, onConfirm: () {
        created.addAll(files().difference(before));
        modes.addAll([for (String path in created) if (path.endsWith('.sqlite')) File(path).parent.statSync().mode & 0x3f]);
      }), isTrue);
      expect(modes, [0]);

      /// The database of the file is already gone
      expect(created.map(p.basename), unorderedEquals([startsWith('fork_recommend_import_'), 'staging.sqlite']));
      expect(created.every((path) => p.isWithin(target.temp.path, path)), isTrue);
      expect(files().difference(before), isEmpty);
    });

    test('what is no export is refused', () async {
      Map<String, Uint8List> entries = await content();
      await expectRefused(File(p.join(root.path, 'none.zip'))..writeAsStringSync('no zip file' * 100), RecTransferError.unknownFile);
      await expectRefused(zip({'a': [1]}), RecTransferError.unknownFile);
      await expectRefused(zip({...entries, 'manifest.json': utf8.encode('{')}), RecTransferError.unknownFile);
      await expectRefused(zip({...entries, 'manifest.json': utf8.encode('[]')}), RecTransferError.unknownFile);
      await expectRefused(zip(withManifest(entries, {'format': 'other'})), RecTransferError.unknownFile);
      await expectRefused(File(p.join(root.path, 'missing.zip')), RecTransferError.other);
    });

    test('a newer or impossible version is refused', () async {
      Map<String, Uint8List> entries = await content();
      await expectRefused(zip(withManifest(entries, {'version': 2, 'createdAt': 'x'})), RecTransferError.newerVersion);
      await expectRefused(zip(withManifest(entries, {'schemaVersion': 3})), RecTransferError.newerVersion);
      await expectRefused(zip(withDatabase(entries, (execute) => execute('PRAGMA user_version = 3'))), RecTransferError.newerVersion);
      for (Map<String, Object?> changes in [
        {'version': 0}, {'version': '1'}, {'schemaVersion': null}, {'createdAt': 'now'}, {'createdAt': -1}, {'createdAt': 1 << 60}, //
      ]) {
        await expectRefused(zip(withManifest(entries, changes)), RecTransferError.damaged);
      }
      await expectRefused(zip(withDatabase(entries, (execute) => execute('PRAGMA user_version = 0'))), RecTransferError.damaged);
    });

    test('missing, repeated and oversized entries are refused', () async {
      Map<String, Uint8List> entries = await content();
      for (String name in ['setting.json', 'feed.json', 'fork_recommend.sqlite']) {
        await expectRefused(zip({...entries}..remove(name)), RecTransferError.damaged);
        await expectRefused(zip(entries, more: {name: entries[name]!}), RecTransferError.damaged);
      }
      for (String name in ['manifest.json', 'setting.json', 'feed.json']) {
        await expectRefused(zip({...entries, name: [...entries[name]!, ...List.filled(1 << 20, 32)]}), RecTransferError.damaged);
      }
      await expectRefused(zip(entries, more: {'models/imported.onnx': utf8.encode('$importableTestBytes!')}), RecTransferError.modelFailed);
    });

    test('damaged settings are refused', () async {
      Map<String, Uint8List> entries = await content();
      for (String text in ['', '[]', '{"autoRefresh": "yes"}', '{"useCovers": 1}']) {
        await expectRefused(zip({...entries, 'setting.json': utf8.encode(text)}), RecTransferError.damaged);
      }
    });

    test('a damaged or manipulated database is refused', () async {
      Map<String, Uint8List> entries = await content();
      Uint8List database = entries['fork_recommend.sqlite']!;
      await expectRefused(zip({...entries, 'fork_recommend.sqlite': utf8.encode('no database' * 100)}), RecTransferError.damaged);
      await expectRefused(zip({...entries, 'fork_recommend.sqlite': []}), RecTransferError.damaged);
      await expectRefused(zip({...entries, 'fork_recommend.sqlite': database.sublist(0, database.length ~/ 2)}), RecTransferError.damaged);
      Uint8List overwritten = Uint8List.fromList(database)..fillRange(5000, database.length, 0x55);
      await expectRefused(zip({...entries, 'fork_recommend.sqlite': overwritten}), RecTransferError.damaged);

      for (List<String> change in [
        ['DROP TABLE rec_hh'],
        ['ALTER TABLE rec_hh RENAME COLUMN ts TO other'],
        ["UPDATE rec_gallery SET posted = 'yesterday'"],
        ['UPDATE rec_cover SET emb = 5 WHERE emb IS NOT NULL'],
        ['ALTER TABLE rec_hh ADD COLUMN more TEXT'],
        ['UPDATE rec_favorite SET seq = 9223372036854775807'],
        ['UPDATE rec_weight SET weight = 9e999'],
      ]) {
        await expectRefused(zip(withDatabase(entries, (execute) => change.forEach(execute))), RecTransferError.damaged);
      }
    });

    test('the data of another account is refused, it would be deleted at once', () async {
      File file = await export();
      target.member = 2;
      await target.service.reloadState();
      await target.dao.putHHDownload((gid: 7, ts: 1, resolution: 'org'));
      await expectRefused(file, RecTransferError.otherAccount);

      /// Also if the user changes while the dialog is open
      target.member = 1;
      await target.service.reloadState();
      await expectLater(import(file, onConfirm: () => target.member = 2), throwsTransfer(RecTransferError.otherAccount));
      expect([await target.dao.countFavorites(), target.leftovers()], [0, isEmpty]);
      target.member = null;
      await expectLater(import(file), throwsTransfer(RecTransferError.notLoggedIn));
    });

    test('errors contain neither paths nor content', () async {
      List<Object> errors = [];
      Future<void> collect(File file) => import(file).then((_) => fail('imported'), onError: errors.add);
      await collect(File(p.join(root.path, 'missing.zip')));
      Map<String, Uint8List> entries = await content();
      await collect(zip(withDatabase(entries, (execute) {
        execute('CREATE TABLE secret (a)');
        execute('PRAGMA writable_schema = ON');
        execute("UPDATE sqlite_master SET sql = 'CREATE secret nonsense' WHERE name = 'secret'");
      })));
      await target.dao.db.customStatement("CREATE TRIGGER fail BEFORE INSERT ON rec_cover BEGIN SELECT RAISE(ABORT, 'secret'); END");
      await collect(zip(entries));
      expect(errors, everyElement(isA<RecTransferException>()));
      expect(errors.map((error) => '$error'), everyElement(isNot(anyOf(contains('secret'), contains(root.path), contains('zip')))));
    });
  });

  group('models', () {
    test('that are missing here are tested and installed, the one in use is that of the file', () async {
      source.install(importableTestSpec, utf8.encode(importableTestBytes));
      source.install(_bigSpec, _bigModelBytes);
      source.setting.coverModel.value = 'big';
      await source.dao.putCover(1, model: 'big', embedding: Int8List(3), now: 1);
      target.install(importableTestSpec, utf8.encode(importableTestBytes));
      await target.dao.setKv(RecKvKeys.coverLastError, 'about the other model');
      await target.dao.setKvInt(RecKvKeys.coverUnfinishedStarts, 3);
      File file = await export(withModels: true);
      expect(await import(file, onConfirm: () => expect(target.store.isInstalled(_bigSpec), isFalse)), isTrue);

      expect([confirmed.single.newModels, confirmed.single.activeModel], [[_bigSpec], _bigSpec]);
      expect(confirmed.single.covers, [(model: 'big', count: 1, isUsable: true), (model: testModelId, count: 1, isUsable: true)]);
      expect([target.tested, target.store.fileOf(_bigSpec)!.readAsBytesSync()], [[endsWith('big.onnx.transfer.part')], _bigModelBytes]);
      expect([target.store.active, target.service.stats.covers.model, target.service.stats.covers.lastError], [_bigSpec, _bigSpec, null]);

      /// Those were crashes of the other model
      expect([target.service.stats.covers.isPaused, await target.dao.getKv(RecKvKeys.coverUnfinishedStarts)], [false, null]);
      expect(target.leftovers(), isEmpty);
    });

    test('one that was installed while the user was asked is left alone', () async {
      source.install(_bigSpec, _bigModelBytes);
      source.setting.coverModel.value = 'big';
      File file = await export(withModels: true);
      DateTime? installedAt;
      expect(await import(file, onConfirm: () {
        target.install(_bigSpec, _bigModelBytes);
        File installed = target.store.fileOf(_bigSpec)!..setLastModifiedSync(DateTime(2020));
        installedAt = installed.lastModifiedSync();
      }), isTrue);
      expect([target.store.fileOf(_bigSpec)!.lastModifiedSync(), target.store.active, target.leftovers()], [installedAt, _bigSpec, isEmpty]);
    });

    test('a refusal leaves none behind', () async {
      source.install(_bigSpec, _bigModelBytes);
      expect(await import(await export(withModels: true), isConfirmed: false), isFalse);
      expect([target.store.isInstalled(_bigSpec), target.leftovers()], [false, isEmpty]);
    });

    test('one that fails fails the whole import', () async {
      source.install(importableTestSpec, utf8.encode(importableTestBytes));
      source.install(otherTestSpec, utf8.encode(otherTestBytes));
      Map<String, Uint8List> entries = await content(withModels: true);

      /// The right size but other bytes
      await expectRefused(zip({...entries, 'models/other.onnx': utf8.encode('not another model')}), RecTransferError.modelFailed);
      expect(target.tested, hasLength(1));
      await expectRefused(zip({...entries, 'models/other.onnx': utf8.encode('short')}), RecTransferError.modelFailed);

      target.onCreateEncoder = (encoder) => encoder.output = (_) => Float32List.fromList([0, 1, 0]);
      await expectRefused(zip(entries), RecTransferError.modelFailed);
      target.onCreateEncoder = (encoder) => encoder.onLoad = () => throw StateError('no memory');
      await expectRefused(zip(entries), RecTransferError.modelFailed);
      expect([target.store.isInstalled(importableTestSpec), target.store.isInstalled(otherTestSpec)], [false, false]);
      expect(await target.dao.getKv(RecKvKeys.coverStarting), isNull);
    });

    test('that are neither here nor in the file are named, the model here stays in use', () async {
      source.install(importableTestSpec, utf8.encode(importableTestBytes));
      source.setting.coverModel.value = 'imported';
      await source.dao.putCover(1, model: 'imported', embedding: Int8List(3), now: 1);
      await source.dao.putCover(2, model: "x'; DROP", embedding: Int8List(3), now: 1);
      target.install(otherTestSpec, utf8.encode(otherTestBytes));
      target.setting.coverModel.value = 'other';
      expect(await import(await export()), isTrue);
      expect(confirmed.single.covers, unorderedEquals([
        (model: 'imported', count: 1, isUsable: false), (model: testModelId, count: 1, isUsable: true), (model: '?', count: 1, isUsable: false), //
      ]));
      expect([confirmed.single.activeModel, target.store.active, target.setting.coverModel.value], [otherTestSpec, otherTestSpec, 'other']);
    });

    test('the one in use is that of the file even if its setting names none, or one that is gone', () async {
      target.install(otherTestSpec, utf8.encode(otherTestBytes));
      for (String? id in [null, 'imported']) {
        source.setting.coverModel.value = id;
        target.setting.coverModel.value = 'other';
        expect(await import(await export()), isTrue);
        expect([confirmed.last.activeModel, target.store.active], [testCoverSpec, testCoverSpec]);
      }
    });
  });

  group('a failure in the middle', () {
    setUp(() {
      source.install(importableTestSpec, utf8.encode(importableTestBytes));
      source.setting
        ..coverModel.value = 'imported'
        ..retentionDays.value = 60;
    });

    Future<void> expectUnchanged(Future<void> Function(File file) fail) async {
      File file = await export(withModels: true);
      Map<String, Object> before = await target.dump();
      String config = target.setting.toConfigString();
      String? feed = target.feed;
      await fail(file);
      expect(await target.dump(), before);

      /// Which model is in use has a name now, but it is the same one
      expect(target.settings, {...jsonDecode(config), 'coverModel': testModelId});
      expect([target.feed, target.store.isInstalled(importableTestSpec), target.leftovers()], [feed, false, isEmpty]);

      /// It works as soon as the reason is gone
      await target.dao.db.customStatement('DROP TRIGGER IF EXISTS fail');
      expect(await import(file), isTrue);
      expect([await target.dao.countFavorites(), target.store.active, target.setting.retentionDays.value], [4, importableTestSpec, 60]);
    }

    test('of the tables leaves everything as before', () {
      return expectUnchanged((file) async {
        await target.dao.db.customStatement("CREATE TRIGGER fail BEFORE INSERT ON rec_cover BEGIN SELECT RAISE(ABORT, 'full'); END");
        await expectLater(import(file), throwsTransfer(RecTransferError.other));
      });
    });

    test('at the very end leaves everything as before', () {
      return expectUnchanged((file) async {
        target.dao.beforeCommit = () async => throw StateError('x');
        await expectLater(import(file), throwsTransfer(RecTransferError.other));
        target.dao.beforeCommit = null;
      });
    });

    test('if the settings can not be written before, nothing begins', () {
      return expectUnchanged((file) async {
        await expectLater(import(file, onConfirm: () => target.config.failures = 1), throwsTransfer(RecTransferError.storage));

        /// What the next write does
        target.setting.coverModel.value = testModelId;
      });
    });
  });

  group('the feed', () {
    final SearchConfig feed = SearchConfig(keyword: 'mine', includeManga: false, pageAtLeast: 5);

    setUp(() async {
      source.use();
      await RecFeedConfig.write(feed);
      await source.dao.setKv(RecKvKeys.feedSignature, RecFeedCrawl.signatureOf(feed));
      target.use();
      await RecFeedConfig.write(SearchConfig(keyword: 'other'));
      await target.dao.setKv(RecKvKeys.feedSignature, RecFeedCrawl.signatureOf(SearchConfig(keyword: 'other')));
    });

    test('comes along, so the next crawl keeps what belongs to it', () async {
      Map<String, Object?> before = await source.dump();
      expect(await import(await export()), isTrue);
      expect(target.feed, source.feed);
      expect(RecFeedCrawl.signatureOf(await target.service.loadFeed()), RecFeedCrawl.signatureOf(feed));

      await target.crawl();
      Map<String, Object?> after = await target.dump();
      for (String table in ['rec_candidate', 'rec_gallery', 'rec_cover']) {
        expect(after[table], before[table], reason: table);
      }
      expect(await target.dao.countCandidates({RecCandidateState.fresh}), 4);
      expect([await target.dao.getKv(RecKvKeys.feedHighWater), await target.dao.getKv(RecKvKeys.creatorCrawled)], ['3001', '{"artist:x": 1}']);
    });

    test('is refused if it is none', () async {
      Map<String, Uint8List> entries = await content();
      Map valid = jsonDecode(utf8.decode(entries['feed.json']!));
      for (Object? feed in ['x', [], {}, {...valid, 'keyword': 5}, {...valid, 'searchType': 99}, {...valid, 'tags': [1]}, {...valid, 'includeManga': null}]) {
        await expectRefused(zip({...entries, 'feed.json': utf8.encode(jsonEncode(feed))}), RecTransferError.damaged);
      }
      await expectRefused(zip({...entries, 'feed.json': utf8.encode('{')}), RecTransferError.damaged);
    });
  });

  group('the settings and the feed are applied after the data', () {
    final SearchConfig mine = SearchConfig(keyword: 'mine');
    final SearchConfig other = SearchConfig(keyword: 'other');

    setUp(() async {
      source.use();
      source.setting.retentionDays.value = 60;
      await RecFeedConfig.write(mine);
      await source.dao.setKv(RecKvKeys.feedSignature, RecFeedCrawl.signatureOf(mine));
      target.use();
      await target.setting.saveCoverModel(testModelId);
      await RecFeedConfig.write(other);
      await target.dao.setKv(RecKvKeys.feedSignature, RecFeedCrawl.signatureOf(other));
    });

    String? storedKeyword() => target.feed == null ? null : RecFeedConfig.parse(target.feed!).keyword;
    Future<int> fresh(RecDao dao) => dao.countCandidates({RecCandidateState.fresh});

    test('nothing of them is there if the app ends before the commit', () async {
      Directory killed = Directory(p.join(root.path, 'killed'))..createSync();
      Map<(ConfigEnum, String), String>? stored;
      String? inMemory;
      target.dao.beforeCommit = () async {
        /// What a kill would leave behind: the file with its journal
        for (File file in target.root.listSync().whereType<File>()) {
          file.copySync(p.join(killed.path, p.basename(file.path)));
        }
        stored = Map.of(target.config.values);
        inMemory = target.setting.toConfigString();
      };
      Map<(ConfigEnum, String), String> before = Map.of(target.config.values);
      String setting = target.setting.toConfigString();
      expect(await import(await export()), isTrue);
      expect([stored, inMemory], [before, setting]);
      expect([target.setting.retentionDays.value, storedKeyword()], [60, 'mine']);

      RecDao dao = RecDao(RecDatabase(NativeDatabase.createInBackground(File(p.join(killed.path, 'live.sqlite')), isolateSetup: useHostSqlite)));
      addTearDown(dao.close);
      expect([await dao.countFavorites(), await fresh(dao), await dao.getKv(RecKvKeys.pendingImport)], [5, 4, null]);

      /// So the next crawl finds the feed the old data belongs to
      expect(await dao.getKv(RecKvKeys.feedSignature), RecFeedCrawl.signatureOf(RecFeedConfig.parse(stored![(ConfigEnum.searchConfig, RecFeedConfig.key)]!)));
    });

    for (ConfigEnum key in [ConfigEnum.recommendSetting, ConfigEnum.searchConfig]) {
      test('the next start finishes it if writing ${key.name} failed, and the import counts', () async {
        target.config.failingKey = key;
        expect(await import(await export(), onConfirm: () => target.config.failures = 1), isTrue);
        expect(await target.dao.getKv(RecKvKeys.pendingImport), isNotNull);
        expect([await target.dao.countFavorites(), storedKeyword()], [4, 'other']);

        /// What is about the device is that of now
        await target.setting.saveCoverThreads(4);
        RecommendService next = await target.restart();
        expect([target.setting.retentionDays.value, target.setting.coverThreads.value, storedKeyword()], [60, 4, 'mine']);
        expect(jsonDecode(target.config.values[(ConfigEnum.recommendSetting, '')]!)['retentionDays'], 60);
        expect(await target.dao.getKv(RecKvKeys.pendingImport), isNull);

        await next.refresh();
        expect([await fresh(target.dao), await target.dao.getKv(RecKvKeys.feedHighWater)], [4, '3001']);
      });
    }

    for (ConfigEnum key in [ConfigEnum.recommendSetting, ConfigEnum.searchConfig]) {
      test('only once: what the user changes after writing ${key.name} failed stays', () async {
        source.install(importableTestSpec, utf8.encode(importableTestBytes));
        target.install(importableTestSpec, utf8.encode(importableTestBytes));
        target.config.failingKey = key;
        expect(await import(await export(), onConfirm: () => target.config.failures = 1), isTrue);
        expect(await target.dao.getKvJson(RecKvKeys.pendingImport), key == ConfigEnum.searchConfig ? {'feed': isA<String>()} : contains('setting'));
        List<Object> state() => [target.setting.retentionDays.value, target.setting.useCovers.value, target.store.active.id];
        expect(state(), [60, true, testModelId]);

        await target.setting.saveRetentionDays(21);
        await target.service.setUseCovers(false);
        await target.service.useCoverModel(importableTestSpec);
        expect(await target.service.refresh(), RecRunResult.completed);
        expect([...state(), storedKeyword(), await target.dao.getKv(RecKvKeys.pendingImport)], [21, false, 'imported', 'mine', null]);
        await target.restart();
        expect(state(), [21, false, 'imported']);

        /// The next import counts again
        expect(await import(await export()), isTrue);
        expect(state(), [60, true, testModelId]);
      });
    }

    test('in the same process it is stored later as it is then, also if the user changes nothing', () async {
      target.config.failingKey = ConfigEnum.recommendSetting;
      expect(await import(await export(), onConfirm: () => target.config.failures = 1), isTrue);
      target.setting.retentionDays.value = 21;
      await target.service.refresh();
      expect(jsonDecode(target.config.values[(ConfigEnum.recommendSetting, '')]!)['retentionDays'], 21);
    });

    test('only once, even if they could not be taken out of the record', () async {
      expect(await import(await export(), onConfirm: () => target.dao.rewriteFailures = 1), isTrue);
      expect([target.dao.rewriteFailures, await target.dao.getKvJson(RecKvKeys.pendingImport)], [0, contains('setting')]);
      await target.setting.saveRetentionDays(21);
      expect(await target.service.refresh(), RecRunResult.completed);
      expect([target.setting.retentionDays.value, storedKeyword(), await target.dao.getKv(RecKvKeys.pendingImport)], [21, 'mine', null]);
    });

    test('those of another import count, even if the first one was never finished', () async {
      target.config.failingKey = ConfigEnum.recommendSetting;
      expect(await import(await export(), onConfirm: () => target.config.failures = 1), isTrue);

      /// The record is gone with the data
      await target.service.resetAll();
      await target.setting.saveRetentionDays(21);
      expect(await import(await export()), isTrue);
      expect(target.setting.retentionDays.value, 60);
    });

    test('it is there as soon as the data is, whenever the app ends', () async {
      late File copy;
      late String? keyword;
      target.dao.afterCommit = () {
        copy = File(p.join(target.root.path, 'live.sqlite')).copySync(p.join(root.path, 'killed.sqlite'));
        expect(File(p.join(target.root.path, 'live.sqlite-journal')).existsSync(), isFalse);
        keyword = storedKeyword();
      };
      expect(await import(await export()), isTrue);

      RecDao dao = RecDao(RecDatabase(NativeDatabase.createInBackground(copy, isolateSetup: useHostSqlite)));
      addTearDown(dao.close);
      expect([await dao.countFavorites(), keyword], [4, 'other']);
      expect((await dao.getKvJson(RecKvKeys.pendingImport))!.keys, unorderedEquals(['setting', 'feed']));
    });

    test('also at a start without a login', () async {
      target.config.failingKey = ConfigEnum.searchConfig;
      expect(await import(await export(), onConfirm: () => target.config.failures = 1), isTrue);
      target.member = null;
      await target.restart();
      expect([storedKeyword(), await target.dao.getKv(RecKvKeys.pendingImport)], ['mine', null]);
    });

    test('never twice at a time, which could overwrite a newer feed', () async {
      target.config.failingKey = ConfigEnum.searchConfig;
      expect(await import(await export(), onConfirm: () => target.config.failures = 1), isTrue);
      Completer<void> gate = Completer();
      target.config
        ..gate = gate.future
        ..begun = 0;
      Future<RecRunResult> run = target.service.refresh();
      while (target.config.begun == 0) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      target.config.gate = null;
      Future<bool> change = target.service.changeFeed(SearchConfig(keyword: 'edited'));

      /// Time enough to be faster than the first one
      await Future.delayed(const Duration(milliseconds: 300));
      gate.complete();
      await run;
      await change;
      expect(storedKeyword(), 'edited');
    });

    test('changes of the feed come one after the other', () async {
      Completer<void> gate = Completer();
      target.config
        ..gate = gate.future
        ..begun = 0;
      Future<bool> first = target.service.changeFeed(SearchConfig(keyword: 'a'));
      while (target.config.begun == 0) {
        await Future.delayed(const Duration(milliseconds: 5));
      }

      /// Only the first one is slow
      target.config.gate = null;
      Future<bool> second = target.service.changeFeed(SearchConfig(keyword: 'b'));
      await Future.delayed(const Duration(milliseconds: 300));
      gate.complete();
      expect([await first, await second, storedKeyword()], [true, true, 'b']);
      expect(await target.dao.getKv(RecKvKeys.feedSignature), RecFeedCrawl.signatureOf(SearchConfig(keyword: 'b')));
    });

    test('a failure blocks nothing that comes later', () async {
      const Duration limit = Duration(seconds: 10);
      File file = await export();
      await expectLater(import(File(p.join(root.path, 'missing.zip'))), throwsTransfer(RecTransferError.other));
      expect(await target.service.changeFeed(SearchConfig(keyword: 'one')).timeout(limit), isTrue);

      target.config
        ..failingKey = ConfigEnum.searchConfig
        ..failures = 1;
      await expectLater(target.service.changeFeed(SearchConfig(keyword: 'two')), throwsA(isA<FileSystemException>()));
      expect(await target.service.changeFeed(SearchConfig(keyword: 'three')).timeout(limit), isTrue);
      expect(storedKeyword(), 'three');

      target.config.failures = 1;
      await expectLater(target.service.changeFeed(SearchConfig(keyword: 'four')), throwsA(isA<FileSystemException>()));
      expect(await import(file).timeout(limit), isTrue);
      expect(storedKeyword(), 'mine');
    });

    test('a refresh finishes it before it asks the site, and does not go on without', () async {
      target.config.failingKey = ConfigEnum.searchConfig;
      expect(await import(await export(), onConfirm: () => target.config.failures = 2), isTrue);
      List<String?> feeds = [];
      target.fetchFavorites = () async {
        feeds.add(storedKeyword());
        return const FavoritePage(rows: [], nextCursor: null);
      };
      expect(await target.service.refresh(), RecRunResult.failed);
      expect([feeds, await fresh(target.dao)], [isEmpty, 4]);

      Set<String> updates = {};
      target.service.addListenerId(RecommendService.resetId, () => updates.add(RecommendService.resetId));
      expect(await target.service.refresh(), RecRunResult.completed);
      expect([feeds, updates, await fresh(target.dao)], [['mine'], hasLength(1), 4]);
    });

    test('a new feed comes after it, an export as well', () async {
      target.config.failingKey = ConfigEnum.searchConfig;
      File file = await export();
      expect(await import(file, onConfirm: () => target.config.failures = 1), isTrue);
      Map<String, Uint8List> entries = unzip(await target.service.exportData(withModels: false));
      expect(jsonDecode(utf8.decode(entries['feed.json']!))['keyword'], 'mine');

      expect(await import(file, onConfirm: () => target.config.failures = 1), isTrue);
      await target.service.changeFeed(SearchConfig(keyword: 'edited'));
      expect([storedKeyword(), await target.dao.getKv(RecKvKeys.pendingImport)], ['edited', null]);
      expect(await target.dao.getKv(RecKvKeys.feedSignature), RecFeedCrawl.signatureOf(SearchConfig(keyword: 'edited')));
    });

    test('a damaged record, or one of another account, changes nothing', () async {
      Map<(ConfigEnum, String), String> before = Map.of(target.config.values);
      for (String record in ['x', '{}', '{"setting": "{}", "feed": "{}"}', '{"setting": 5}']) {
        await target.dao.setKv(RecKvKeys.pendingImport, record);
        await target.restart();
        expect([target.config.values, await target.dao.getKv(RecKvKeys.pendingImport)], [before, null], reason: record);
      }
      await target.dao.setKvJson(RecKvKeys.pendingImport, {'setting': '{"retentionDays": 60}', 'feed': jsonEncode(mine)});
      target.member = 2;
      await target.restart();
      expect(target.config.values, before);
    });

    /// Both directions, whatever the feed is changed in the middle of
    for (bool isConfirming in [true, false]) {
      test('a new feed waits for the whole import, ${isConfirming ? 'the question included' : 'here while the data is replaced'}', () async {
        final SearchConfig edited = SearchConfig(keyword: 'edited');
        Future<bool>? change;
        List<String> events = [];
        void edit() => change = Zone.root.run(() => target.service.changeFeed(edited).whenComplete(() => events.add('changed')));
        Future<void> settle() => Future.delayed(const Duration(milliseconds: 100));

        if (!isConfirming) {
          target.dao.beforeCommit = () async {
            edit();
            await settle();
            events.add('committed');
          };
        }
        expect(
          await import(await export(), onConfirm: () async {
            if (isConfirming) {
              edit();
              await settle();
              expect([storedKeyword(), events], ['other', isEmpty]);
            }
          }),
          isTrue,
        );
        expect(await change, isTrue);
        expect(events.last, 'changed');

        /// The imported data without what belonged to its feed
        expect([storedKeyword(), await target.dao.countFavorites(), await fresh(target.dao)], ['edited', 4, 0]);
        expect(await target.dao.getKv(RecKvKeys.feedSignature), RecFeedCrawl.signatureOf(edited));
        expect(await target.dao.getCandidate(20000), isNotNull);
      });
    }

    test('a change that began before is not overtaken by an import', () async {
      File file = await export();
      Completer<void> gate = Completer();
      target.config.gate = gate.future;
      Future<bool> change = target.service.changeFeed(SearchConfig(keyword: 'edited'));
      Future<bool> result = import(file);
      await Future.delayed(const Duration(seconds: 1));
      expect(confirmed, isEmpty);
      gate.complete();
      expect(await change, isTrue);
      expect(await result, isTrue);
      expect([storedKeyword(), await fresh(target.dao)], ['mine', 4]);
      expect(await target.dao.getKv(RecKvKeys.feedSignature), RecFeedCrawl.signatureOf(mine));
    });
  });

  group('a full storage is called that', () {
    Matcher isFull = throwsA(isA<RecTransferException>().having((e) => [e.reason, e.detail], 'reason', [RecTransferError.storage, contains('No space left')]));
    Matcher isFullToSqlite = throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.storage, 'SQLite 13')));

    /// Everything written to [path] fails like on a full disk
    void makeFull(String path) => Link(path).createSync('/dev/full');

    /// Calls [action] with the directory of an import, before anything is unpacked into it
    Timer onDirectory(void Function(Directory directory) action) => Timer.periodic(const Duration(milliseconds: 1), (timer) {
          for (Directory directory in target.temp.listSync().whereType<Directory>()) {
            if (p.basename(directory.path).startsWith('fork_recommend_import')) {
              timer.cancel();
              action(directory);
            }
          }
        });

    test('when the database is unpacked', () async {
      File file = await export();
      Timer timer = onDirectory((directory) => makeFull(p.join(directory.path, 'fork_recommend.sqlite')));
      await expectLater(import(file), isFull);
      expect([timer.isActive, confirmed, target.leftovers()], [false, isEmpty, isEmpty]);
      expect(await import(file), isTrue);
    });

    test('when a model is unpacked', () async {
      source.install(_bigSpec, _bigModelBytes);
      File file = await export(withModels: true);
      String partial = '${target.store.fileOf(_bigSpec)!.path}.transfer.part';
      Timer timer = onDirectory((_) {
        File(partial).parent.createSync(recursive: true);
        makeFull(partial);
      });
      await expectLater(import(file), isFull);
      expect([timer.isActive, target.store.isInstalled(_bigSpec)], [false, false]);
    });

    test('when an export copies the database, or writes the file', () async {
      target.dao.onCopied = (_) => target.dao.fill();
      await expectLater(target.service.exportData(withModels: false), isFullToSqlite);
      target.dao.onCopied = (directory) async => makeFull(p.join(directory.path, 'fork_recommend.sqlite.deflated'));
      await expectLater(target.service.exportData(withModels: false), isFull);
      target.dao.onCopied = null;
      expect(target.leftovers(), isEmpty);
      expect(await target.service.exportData(withModels: false), isA<File>());
    });

    test('when the data is replaced', () async {
      File file = await export();
      Map<String, Object> before = await target.dump();
      target.dao.beforeCommit = target.dao.fill;
      await expectLater(import(file), isFullToSqlite);
      expect(await target.dump(), before);
    });

    test('when no file can be created', () async {
      Matcher isCode(String detail) => throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.storage, detail)));
      void setMode(String mode, String path) => expect(Process.runSync('chmod', [mode, path]).exitCode, 0);
      File file = await export();

      /// The new database, in a directory that takes no more
      RecTransfer transfer = target.buildTransfer(openDatabase: (file, {required isReadOnly}) {
        if (!isReadOnly) {
          setMode('500', file.parent.path);
          addTearDown(() => file.parent.existsSync() ? setMode('700', file.parent.path) : null);
        }
        return openForeignRecDatabase(file, isReadOnly: isReadOnly, isolateSetup: useHostSqlite);
      });
      await expectLater(transfer.check(file, member: 1), isCode('SQLite 14'));

      /// The journal of the live one
      Map<String, Object> before = await target.dump();
      addTearDown(() => setMode('755', target.root.path));
      await expectLater(import(file, onConfirm: () => setMode('555', target.root.path)), isCode('SQLite 1544'));
      setMode('755', target.root.path);
      expect(await target.dump(), before);
    });

    test('but not if something can not be read', () async {
      Matcher isOther = throwsA(isA<RecTransferException>().having((e) => [e.reason, e.detail], 'reason', [RecTransferError.other, startsWith('File: ')]));
      File file = await export();
      File locked = file.copySync(p.join(root.path, 'locked.zip'));
      expect(Process.runSync('chmod', ['000', locked.path]).exitCode, 0);
      for (File unreadable in [locked, File(root.path), File(p.join(root.path, 'missing.zip'))]) {
        await expectLater(import(unreadable), isOther, reason: p.basename(unreadable.path));
      }

      /// An installed model
      target.install(_bigSpec, _bigModelBytes);
      expect(Process.runSync('chmod', ['000', target.store.fileOf(_bigSpec)!.path]).exitCode, 0);
      await expectLater(target.service.exportData(withModels: true), isOther);
    });
  }, skip: Platform.isLinux ? null : 'needs /dev/full and chmod');

  test('the pages are told when a transfer begins and when it is over, however it ends', () async {
    List<RecTransferStep?> steps = [];
    target.service.addListenerId(RecommendService.statusId, () => steps.isEmpty || steps.last != target.service.transferStep ? steps.add(target.service.transferStep) : null);
    List<RecTransferStep?> take() => [...steps, if ((steps..clear()).isNotEmpty) null];

    await target.service.exportData(withModels: false);
    expect(take(), [RecTransferStep.exporting, null]);
    File file = await export();
    await import(file, isConfirmed: false);
    expect(take(), [RecTransferStep.importing, null]);
    await expectLater(import(File(p.join(root.path, 'missing.zip'))), throwsTransfer(RecTransferError.other));
    expect(take(), [RecTransferStep.importing, null]);
  });

  group('old files', () {
    File create(Directory directory, String path) => File(p.join(directory.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync('x');

    /// Everything that is there, by its path
    List<String> files() => [for (File file in target.root.listSync(recursive: true).whereType<File>()) if (!p.basename(file.path).startsWith('live.')) p.relative(file.path, from: target.root.path)]..sort();

    /// Of any version, and what must stay
    late List<File> imports;
    late List<File> exports;
    late List<File> others;
    const String name = 'jhentai-fork-recommend-20260102-030405.zip';

    setUp(() {
      Directory models = Directory(p.join(target.root.path, 'models'));
      imports = [create(target.temp, 'fork_recommend_import/x/fork_recommend.sqlite'), create(target.temp, 'fork_recommend_import_AbC/staging.sqlite'), create(models, 'big.onnx.transfer.part')];
      exports = [create(target.temp, 'fork_recommend_export/x/$name'), create(target.temp, 'fork_recommend_export_AbC/$name'), create(target.temp, 'share_plus/$name')];
      others = [
        create(target.temp, 'share_plus/photo.jpg'), create(target.temp, 'share_plus/x$name'), create(target.temp, 'share_plus/${name}x'), create(target.temp, 'share_plus/a/$name'), //
        create(target.temp, 'share_plus/jhentai-fork-recommend-.zip'), create(target.temp, 'cacheimage/a'), create(target.temp, 'a/fork_recommend_export_AbC/a'), create(target.temp, name), create(models, 'big.onnx'),
      ];
    });

    List<String> paths(List<File> files) => files.map((file) => p.relative(file.path, from: target.root.path)).toList()..sort();

    test('are gone after the start of the app', () async {
      File download = create(Directory(p.join(target.root.path, 'models')), 'big.onnx.download.part');
      await target.service.doAfterBeanReady();
      expect(files(), paths(others));
      expect(download.existsSync(), isFalse);
    });

    test('are gone when the next transfer begins, but not the download of a model', () async {
      File download = create(Directory(p.join(target.root.path, 'models')), 'big.onnx.download.part');
      File archive = await export();
      await import(archive, isConfirmed: false);
      expect(files(), paths([...others, ...exports, download]));
      File file = await target.service.exportData(withModels: false);
      expect(files(), paths([...others, download, file]));
    });

    test('that can not be deleted are in nobody\'s way', () async {
      /// Like the ones of another user of the computer
      List<Directory> foreign = [for (String prefix in ['export', 'import', 'export_1', 'import_1']) Directory(p.join(target.temp.path, 'fork_recommend_$prefix'))..createSync(recursive: true)];
      void setMode(String mode, String path) => expect(Process.runSync('chmod', [mode, path]).exitCode, 0);
      for (Directory directory in foreign) {
        create(directory, 'private/x');
        setMode('000', p.join(directory.path, 'private'));
        setMode('555', directory.path);
        addTearDown(() {
          setMode('755', directory.path);
          setMode('755', p.join(directory.path, 'private'));
        });
      }
      File archive = await export();
      expect(await import(archive), isTrue);
      File file = await target.service.exportData(withModels: false);
      expect([file.existsSync(), exports.last.existsSync(), exports[1].existsSync()], [true, false, false]);
      await target.service.doAfterBeanReady();
      expect([file.existsSync(), imports[1].existsSync()], [false, false]);
      expect(foreign.map((directory) => directory.existsSync()), everyElement(isTrue));
      expect(others.map((file) => file.existsSync()), everyElement(isTrue));
    });

    test('the copies of the file picker are gone after the start, not when a transfer begins', () async {
      List<File> android = [create(target.temp, 'file_picker/1/$name'), create(target.temp, 'file_picker/22/$name')];
      List<File> ios = [create(target.systemTemp, name), create(target.root, 'tmp/$name')];
      List<File> never = [
        create(target.temp, 'file_picker/1/renamed.zip'), create(target.temp, 'file_picker/$name'), create(target.temp, 'file_picker/1/a/$name'), //
        create(target.systemTemp, 'other.zip'), create(target.systemTemp, 'a/$name'), create(target.documents, name),
      ];
      List<bool> exist(List<File> files) => files.map((file) => file.existsSync()).toList();

      /// The file that is imported lies there
      File archive = (await export()).copySync(android.last.path);
      for (String operatingSystem in ['android', 'ios']) {
        RecTransfer transfer = target.buildTransfer(operatingSystem: operatingSystem);
        await transfer.discard(await transfer.check(archive, member: 1));
        await transfer.export(withModels: false, now: DateTime(2026));
      }
      expect([...exist(android), ...exist(ios)], everyElement(isTrue));

      /// A desktop has no such copies, there it would be a file of the user
      await target.buildTransfer(operatingSystem: 'linux').deleteLeftovers();
      expect([...exist(android), ...exist(ios)], everyElement(isTrue));
      await target.buildTransfer(operatingSystem: 'android').deleteLeftovers();
      expect([exist(android), exist(ios)], [everyElement(isFalse), everyElement(isTrue)]);
      await target.buildTransfer(operatingSystem: 'ios').deleteLeftovers();
      expect(exist(ios), everyElement(isFalse));
      expect(exist(never), everyElement(isTrue));
    });

    test('are left alone where a link leads to', () async {
      File kept = create(target.root, 'Downloads/$name');
      File keptToo = create(target.root, 'Downloads/a/$name');
      Directory(p.join(target.temp.path, 'share_plus')).deleteSync(recursive: true);
      for (String directory in ['share_plus', 'file_picker', 'fork_recommend_export_link']) {
        Link(p.join(target.temp.path, directory)).createSync(kept.parent.path);
      }
      RecTransfer transfer = target.buildTransfer(operatingSystem: 'android');
      await transfer.deleteLeftovers();
      expect([kept.existsSync(), keptToo.existsSync()], [true, true]);

      /// The directory for temporary files may be one, the files there are those of the app
      File old = create(target.temp, 'fork_recommend_export_AbC/$name');
      Link link = Link(p.join(target.root.path, 'link'))..createSync(target.temp.path);
      await RecTransfer(dao: target.dao, coverBranch: target.branch, tempDirectory: () => Directory(link.path)).deleteLeftovers();
      expect(old.existsSync(), isFalse);
    });

    test('the copy the picker of iOS left in the documents', () async {
      File copy = create(target.documents, name);
      File other = create(target.documents, 'jhentai-fork-recommend-20260102-030406.zip');

      /// Saved and taken care of
      await target.service.noteSavedCopy(name);
      await target.service.forgetSavedCopy();
      await target.service.doAfterBeanReady();
      expect(copy.existsSync(), isTrue);

      /// The app ended before that
      await target.service.noteSavedCopy(name);
      await target.service.doAfterBeanReady();
      expect([copy.existsSync(), other.existsSync(), await target.dao.getKv(RecKvKeys.savedCopy)], [false, true, null]);

      /// Only what is exactly the name of an export
      for (String path in ['../models/big.onnx', 'photo.jpg', '../documents/${p.basename(other.path)}', 'x$name']) {
        File file = create(target.documents, path);
        await target.service.noteSavedCopy(path);
        await target.service.doAfterBeanReady();
        expect([file.existsSync(), await target.dao.getKv(RecKvKeys.savedCopy)], [true, null], reason: path);
      }
    });
  });

  test('the records of crashes stay if the model does', () async {
    await target.dao.setKvInt(RecKvKeys.coverUnfinishedStarts, 3);
    expect(await import(await export()), isTrue);
    expect(target.service.stats.covers.isPaused, isTrue);
  });

  group('the database', () {
    late Map<String, Uint8List> entries;

    setUp(() async => entries = await content());

    Future<void> expectDamaged(List<String> changes) async {
      File file = zip(withDatabase(entries, (execute) => changes.forEach(execute)));
      await expectRefused(file, RecTransferError.damaged);
    }

    test('may contain nothing this app did not create', () async {
      for (List<String> change in [
        ['CREATE TABLE more (a)'],
        ['CREATE INDEX more ON rec_hh (ts)'],
        ['CREATE TRIGGER more AFTER INSERT ON rec_hh BEGIN SELECT 1; END'],
        ['CREATE VIEW more AS SELECT 1'],
        ['ANALYZE'],

        /// The right names, but no table
        ['DROP TABLE rec_hh', "CREATE VIEW rec_hh AS SELECT 1 AS gid, 2 AS ts, 'x' AS resolution"],
        ['DROP TABLE rec_hh', 'CREATE VIRTUAL TABLE rec_hh USING fts5(gid, ts, resolution)'],
        ['DROP TABLE rec_hh', 'CREATE TABLE rec_hh (gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL, resolution TEXT NOT NULL CHECK (length(resolution) > 0))'],
        ['DROP TABLE rec_hh', "CREATE TABLE rec_hh (gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL, resolution TEXT GENERATED ALWAYS AS ('x') STORED)"],
        ['DROP TABLE rec_hh', "CREATE TABLE rec_hh (gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL, resolution TEXT as ('x'))"],
      ]) {
        await expectDamaged(change);
      }
      expect(confirmed, isEmpty);
    });

    test('may be formatted in another way', () async {
      Map<String, Uint8List> changed = withDatabase(entries, (execute) {
        execute('CREATE TABLE x (gid integer primary key,ts integer not null,resolution text not null)'.replaceAll('integer', 'INTEGER').replaceAll('text', 'TEXT'));
        execute('INSERT INTO x SELECT * FROM rec_hh');
        execute('DROP TABLE rec_hh');
        execute('ALTER TABLE x RENAME TO rec_hh');
        execute('DROP INDEX rec_gallery_posted');
        execute('CREATE INDEX "rec_gallery_posted"\n  ON "rec_gallery"("posted" ASC)');

        /// Nothing uses an index of the file, whatever it consists of
        execute('DROP INDEX rec_candidate_state_score');
        execute('CREATE INDEX rec_candidate_state_score ON rec_candidate (hex(zeroblob(gid * 0))) WHERE hex(zeroblob(gid * 0)) > 1');
      });
      expect(await import(zip(changed)), isTrue);
      expect(await target.dao.getHHDownload(1), isNotNull);
    });

    group('is checked as it will be here, not as it seems to be there:', () {
      const String bad = '{"version":"x"}';

      /// Lookups ignore the case and find the first row, a copy takes both
      List<String> withoutCase(String key, String first, String second) => [
            'CREATE TABLE x (k TEXT COLLATE NOCASE, v TEXT NOT NULL)',
            "INSERT INTO x VALUES ('${key.toUpperCase()}', '$first'), ('$key', '$second')",
            "INSERT INTO x SELECT * FROM rec_kv WHERE k <> '$key'",
            'DROP TABLE rec_kv',
            'ALTER TABLE x RENAME TO rec_kv',
          ];

      test('another collation', () async {
        String good = (await source.dao.getKv(RecKvKeys.modelMeta))!;
        await expectDamaged(withoutCase('model_meta', good, bad));
        await expectDamaged(withoutCase('last_refresh_at', '5', '99999999999999'));
        await expectRefused(zip(withDatabase(entries, (execute) => withoutCase('member_id', '1', '4711').forEach(execute))), RecTransferError.otherAccount);

        /// The other way round it is right here
        expect(await import(zip(withDatabase(entries, (execute) => withoutCase('model_meta', bad, good).forEach(execute)))), isTrue);
        expect((await target.dao.loadModelMeta())!.version, 1);
        expect((await target.service.topFeatures()).positive, hasLength(1));
      });

      test('no key at all', () async {
        await expectDamaged([
          'CREATE TABLE x (k TEXT, v TEXT NOT NULL)', 'INSERT INTO x SELECT * FROM rec_kv', "INSERT INTO x VALUES ('model_meta', '$bad')", //
          'DROP TABLE rec_kv', 'ALTER TABLE x RENAME TO rec_kv',
        ]);
      });

      test('an index that hides a row', () async {
        for ((String, String) row in [('model_meta', bad), ('last_refresh_at', '99999999999999'), ('member_id', '4711')]) {
          late int page;
          late int pageSize;
          Map<String, Uint8List> changed = withDatabase(entries, (execute) => execute("UPDATE rec_kv SET v = '${row.$2}' WHERE k = '${row.$1}'"));
          Database database = sqlite3.open(p.join(root.path, 'changed.sqlite'));
          page = database.select("SELECT rootpage FROM sqlite_master WHERE name = 'sqlite_autoindex_rec_kv_1'").single['rootpage'] as int;
          pageSize = database.select('PRAGMA page_size').single['page_size'] as int;
          database.dispose();

          Uint8List bytes = changed['fork_recommend.sqlite']!;
          int start = (page - 1) * pageSize;
          int at = start + latin1.decode(bytes.sublist(start, start + pageSize)).indexOf(row.$1);
          expect(at, greaterThan(start));
          bytes[at + row.$1.length - 1]++;

          /// The premise: a lookup finds nothing, and the quick check is content
          File file = File(p.join(root.path, 'changed.sqlite'))..writeAsBytesSync(bytes);
          database = sqlite3.open(file.path);
          expect(database.select('PRAGMA quick_check').single.values.single, 'ok');
          expect(database.select('SELECT 1 FROM rec_kv WHERE k = ?', [row.$1]), isEmpty);
          database.dispose();

          /// What counts is the row
          await expectRefused(zip(changed), row.$1 == 'member_id' ? RecTransferError.otherAccount : RecTransferError.damaged);
        }

        /// A good one comes along
        late int page;
        Map<String, Uint8List> changed = withDatabase(entries, (_) {});
        Database database = sqlite3.open(p.join(root.path, 'changed.sqlite'));
        page = database.select("SELECT rootpage FROM sqlite_master WHERE name = 'sqlite_autoindex_rec_kv_1'").single['rootpage'] as int;
        database.dispose();
        Uint8List bytes = changed['fork_recommend.sqlite']!;
        bytes[latin1.decode(bytes).indexOf('feed_high_water', (page - 1) * 4096)]++;
        expect(await import(zip(changed)), isTrue);
        expect(await target.dao.getKv(RecKvKeys.feedHighWater), '3001');
      });
    });

    group('may not be larger than the limits:', () {
      /// [atLimit] is just enough for the file, [below] isn't
      Future<void> expectLimit(File file, RecTransferLimits atLimit, RecTransferLimits below) async {
        RecTransfer transfer = target.buildTransfer(limits: atLimit);
        await transfer.discard(await transfer.check(file, member: 1));
        await expectLater(
          target.buildTransfer(limits: below).check(file, member: 1),
          throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.damaged, 'size'))),
        );
        expect(target.leftovers(), isEmpty);
      }

      File change(List<String> changes) => zip(withDatabase(entries, (execute) => changes.forEach(execute)));

      test('the numbers', () {
        const RecTransferLimits limits = RecTransferLimits();
        expect([limits.databaseSize, limits.rows, limits.weights, limits.featureSize, limits.featuresSize], [1 << 30, 2000000, 1000000, 4096, 64 << 20]);
        expect([limits.kvRows, limits.kvSize, limits.valueSize], [1000, 1 << 20, 1 << 16]);
        expect([limits.contentRatio, limits.contentSlack, limits.schemaRows, limits.schemaSize], [4, 1 << 20, 100, 1 << 14]);
      });

      test('rows of every table', () async {
        const String many = 'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 50)';
        for ((String, String) row in [
          ('rec_gallery', "(gid, token, title, category, posted, fetched_at) SELECT 90000 + i, 'abcdefghij', '', '', 0, 1"),
          ('rec_favorite', "(gid, token, seq) SELECT 90000 + i, 't', i"),
          ('rec_candidate', "(gid, source, first_seen) SELECT 90000 + i, 'feed', 1"),
          ('rec_hh', "SELECT 90000 + i, 1, 'org'"),
          ('rec_cover', "(gid, model, at) SELECT 90000 + i, 'x', 1"),
        ]) {
          File file = change(['DELETE FROM ${row.$1}', '$many INSERT INTO ${row.$1} ${row.$2} FROM n']);
          await expectLimit(file, const RecTransferLimits(rows: 50), const RecTransferLimits(rows: 49));
        }
        await expectLimit(change(["$many INSERT INTO rec_weight SELECT 'b:' || i, 1 FROM n"]), const RecTransferLimits(weights: 53), const RecTransferLimits(weights: 52));
        File file = change(["DELETE FROM rec_kv WHERE k <> 'member_id'", "$many INSERT INTO rec_kv SELECT 'x' || i, 1 FROM n"]);
        await expectLimit(file, const RecTransferLimits(kvRows: 51), const RecTransferLimits(kvRows: 50));
      });

      test('sizes of single values, in bytes', () async {
        /// 3 bytes each
        String text(int size) => "replace(hex(zeroblob($size)), '00', '中')";
        for (String change_ in [
          'UPDATE rec_gallery SET title = ${text(1000)}',
          'UPDATE rec_hh SET resolution = ${text(1000)}',
          "INSERT INTO rec_cover (gid, model, emb, at) VALUES (77, 'unknown', zeroblob(3000), 1)",
        ]) {
          await expectLimit(change([change_]), const RecTransferLimits(valueSize: 3000), const RecTransferLimits(valueSize: 2999));
        }
        await expectLimit(change(["INSERT INTO rec_kv VALUES ('x', ${text(1000)})"]), const RecTransferLimits(kvSize: 3000), const RecTransferLimits(kvSize: 2999));
        await expectLimit(
          change(["INSERT INTO rec_weight VALUES ('b:' || ${text(1000)}, 1)"]),
          const RecTransferLimits(featureSize: 3002),
          const RecTransferLimits(featureSize: 3001),
        );
      });

      test('all features together', () async {
        File file = change(['DELETE FROM rec_weight', "INSERT INTO rec_weight VALUES ('', 1), ('b:中', 1), ('b:x', 1)"]);
        await expectLimit(file, const RecTransferLimits(featuresSize: 8), const RecTransferLimits(featuresSize: 7));
      });
    });

    test('must have addresses of covers that can be requested', () async {
      for (String thumb in ['http://[x', 'ftp://ehgt.org/a.webp', 'file:///etc/passwd', '/a.webp', 'https:///a.webp', 'https://', 'x', ' ']) {
        await expectDamaged(["UPDATE rec_gallery SET thumb = '$thumb'"]);
      }
      expect(await import(zip(withDatabase(entries, (execute) {
        execute("UPDATE rec_gallery SET thumb = ''");
        execute("UPDATE rec_gallery SET thumb = 'http://another.host:81/a b.webp?c=1' WHERE gid = 20001");
        execute("UPDATE rec_gallery SET thumb = 'https://s.exhentai.org/w/a_l.jpg' WHERE gid = 20002");
      }))), isTrue);
    });

    test('without an owner belongs to the account that is logged in', () async {
      expect(await import(zip(withDatabase(entries, (execute) => execute("DELETE FROM rec_kv WHERE k = 'member_id'")))), isTrue);
      expect(await target.dao.getKv(RecKvKeys.memberId), '1');
      RecommendService next = await target.restart();
      await next.reloadState();
      expect(next.stats.favorites, 4);
    });

    test('with an expensive constraint is refused at once', () async {
      Map<String, Uint8List> changed = withDatabase(entries, (execute) {
        execute('CREATE TABLE more (a INTEGER, CHECK (a < 0 OR length(hex(zeroblob(a))) > 0))');
        execute('PRAGMA ignore_check_constraints = ON');
        execute('INSERT INTO more WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300) SELECT 200000000 FROM n');
      });
      Stopwatch stopwatch = Stopwatch()..start();
      await expectRefused(zip(changed), RecTransferError.damaged);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('is only read, and only copied after its size is known', () async {
      List<(String, bool)> opened = [];
      RecTransfer build(RecTransferLimits limits) => target.buildTransfer(
            limits: limits,
            openDatabase: (file, {required isReadOnly}) {
              opened.add((p.basename(file.path), isReadOnly));
              return openForeignRecDatabase(file, isReadOnly: isReadOnly, isolateSetup: useHostSqlite);
            },
          );
      RecTransfer transfer = build(const RecTransferLimits());
      await transfer.discard(await transfer.check(zip(entries), member: 1));
      expect(opened, [('fork_recommend.sqlite', true), ('staging.sqlite', false)]);

      opened.clear();
      await expectLater(build(const RecTransferLimits(rows: 4)).check(zip(entries), member: 1), throwsTransfer(RecTransferError.damaged));
      expect(opened, [('fork_recommend.sqlite', true)]);
    });

    group('may have any structure:', () {
      /// A page of a table that leads to [children]
      Uint8List interiorPage(List<int> children, {required int pageSize, int start = 0}) {
        Uint8List page = Uint8List(pageSize);
        ByteData data = ByteData.sublistView(page);
        int content = pageSize;
        for (int i = 0; i < children.length - 1; i++) {
          content -= 5;
          data
            ..setUint32(content, children[i])
            ..setUint8(content + 4, 1)
            ..setUint16(start + 12 + 2 * i, content);
        }
        data
          ..setUint8(start, 5)
          ..setUint16(start + 3, children.length - 1)
          ..setUint16(start + 5, content)
          ..setUint32(start + 8, children.last);
        return page;
      }

      /// [depth] pages, the first one of which gets the number [first]. Each leads to [target] and to the next one.
      List<Uint8List> chain(int depth, {required int target, required int first, required int pageSize, required bool isIndex}) => [
            for (int i = 0; i < depth; i++)
              if (isIndex)
                /// With one row of two small numbers
                Uint8List(pageSize)
                  ..setAll(0, [2, 0, 0, 0, 1])
                  ..setAll(5, _uint16(pageSize - 10))
                  ..setAll(8, _uint32(i + 1 < depth ? first + i + 1 : target))
                  ..setAll(12, _uint16(pageSize - 10))
                  ..setAll(pageSize - 10, [..._uint32(target), 5, 3, 1, 1, 1, 1])
              else
                interiorPage([target, i + 1 < depth ? first + i + 1 : target], pageSize: pageSize),
          ];

      /// [database] with [pages] behind its own
      Uint8List append(Uint8List database, List<Uint8List> pages) {
        Uint8List result = Uint8List.fromList([...database, for (Uint8List page in pages) ...page]);
        int pageSize = pages.first.length;
        ByteData.sublistView(result).setUint32(28, result.length ~/ pageSize);
        return result;
      }

      /// 500^12 ways to the page [target], the first page of which gets the number [first]
      List<Uint8List> levels(int target, {required int first, required int pageSize}) =>
          [for (int i = 0; i < 12; i++) interiorPage(List.filled(500, i == 0 ? target : first + i - 1), pageSize: pageSize)];

      ({int page, int pageSize}) rootOf(String name) {
        Database database = sqlite3.open(p.join(root.path, 'changed.sqlite'));
        int page = database.select('SELECT rootpage FROM sqlite_master WHERE name = ?', [name]).single['rootpage'] as int;
        int pageSize = database.select('PRAGMA page_size').single['page_size'] as int;
        database.dispose();
        return (page: page, pageSize: pageSize);
      }

      Future<void> expectRefusedAtOnce(Uint8List database, Object detail) async {
        File file = zip({...entries, 'fork_recommend.sqlite': database});
        await expectLater(
          target.buildTransfer(limits: const RecTransferLimits(rows: 10000)).check(file, member: 1).timeout(const Duration(seconds: 20)),
          throwsA(isA<RecTransferException>().having((e) => [e.reason, e.detail], 'reason', [RecTransferError.damaged, detail])),
        );
      }

      test('a table', () async {
        Uint8List database = withDatabase(entries, (_) {})['fork_recommend.sqlite']!;
        (int, int) table = (rootOf('rec_hh').page, rootOf('rec_hh').pageSize);
        int pageSize = table.$2;
        int start = (table.$1 - 1) * pageSize;

        /// The rows get another page, the root leads to it
        int rows = database.length ~/ pageSize + 1;
        Uint8List result = append(database, [Uint8List.sublistView(database, start, start + pageSize), ...levels(rows, first: rows + 1, pageSize: pageSize)]);
        result.setAll(start, interiorPage(List.filled(500, rows + 12), pageSize: pageSize));
        await expectRefusedAtOnce(result, 'size');
      });

      test('the list of the tables, which SQLite reads when it opens the file', () async {
        /// A page with a row SQLite accepts any number of times: that of an index it has made itself
        Uint8List withRow = withDatabase(entries, (execute) {
          execute('CREATE TABLE x (type TEXT, name TEXT, tbl_name TEXT, rootpage INTEGER, sql TEXT)');
          execute("INSERT INTO x SELECT * FROM sqlite_master WHERE name = 'sqlite_autoindex_rec_kv_1'");
        })['fork_recommend.sqlite']!;
        ({int page, int pageSize}) x = rootOf('x');
        int pageSize = x.pageSize;
        Uint8List row = withRow.sublist((x.page - 1) * pageSize, x.page * pageSize);

        /// The real list moves to a page of its own, where nothing is in front of it
        Uint8List database = entries['fork_recommend.sqlite']!;
        ByteData first = ByteData.sublistView(database, 0, pageSize);
        int count = first.getUint16(103);
        int content = first.getUint16(105);
        Uint8List list = Uint8List(pageSize)
          ..setAll(0, database.sublist(100, 108 + 2 * count))
          ..setAll(content, database.sublist(content, pageSize));
        int number = database.length ~/ pageSize + 1;
        Uint8List result = append(database, [list, row, ...levels(number + 1, first: number + 2, pageSize: pageSize)]);
        result.setRange(100, pageSize, interiorPage([number, number + 13], pageSize: pageSize, start: 100), 100);
        await expectRefusedAtOnce(result, 'list of tables');
      });

      /// The root of [name] with its content moves behind a chain of pages
      Uint8List deepen(Uint8List database, String name, {required int depth, required bool isIndex}) {
        ({int page, int pageSize}) old = rootOf(name);
        int start = (old.page - 1) * old.pageSize;
        int moved = database.length ~/ old.pageSize + 1;
        List<Uint8List> pages = chain(depth, target: moved, first: moved + 1, pageSize: old.pageSize, isIndex: isIndex);
        Uint8List result = append(database, [Uint8List.sublistView(database, start, start + old.pageSize), ...pages]);
        return result..setAll(start, chain(1, target: moved + 1, first: 0, pageSize: old.pageSize, isIndex: isIndex).single);
      }

      /// Its rows arrive whatever else is wrong with it
      Future<void> expectImported(Uint8List database) async {
        Map<String, List<Map<String, Object?>>> expected = await source.dump();
        expect(await import(zip({...entries, 'fork_recommend.sqlite': database})), isTrue);
        Map<String, List<Map<String, Object?>>> actual = await target.dump();
        for (String table in RecDatabase.tables.where((table) => table != 'rec_kv')) {
          expect(actual[table], expected[table], reason: table);
        }
        expect(await target.dao.getKv(RecKvKeys.feedHighWater), '3001');
      }

      test('a damaged index does not matter', () async {
        Uint8List database = withDatabase(entries, (_) {})['fork_recommend.sqlite']!;
        for (String name in ['rec_gallery_posted', 'rec_candidate_state_score', 'sqlite_autoindex_rec_kv_1', 'sqlite_autoindex_rec_weight_1']) {
          ({int page, int pageSize}) index = rootOf(name);
          database.fillRange((index.page - 1) * index.pageSize, index.page * index.pageSize, 0x55);
        }
        await expectImported(database);
      });

      test('nor does one so deep that a check of it would end the app', () async {
        Uint8List database = withDatabase(entries, (_) {})['fork_recommend.sqlite']!;
        await expectImported(deepen(database, 'rec_gallery_posted', depth: 5000, isIndex: true));
      });

      test('a table as deep is an error', () async {
        Uint8List database = withDatabase(entries, (_) {})['fork_recommend.sqlite']!;

        /// The rows are there once more on every level
        await expectRefusedAtOnce(deepen(database, 'rec_hh', depth: 10, isIndex: false), 'SQLite 1555');

        /// SQLite goes down 20 levels at most
        await expectRefusedAtOnce(deepen(database, 'rec_hh', depth: 5000, isIndex: false), 'SQLite 11');
      });

      test('a table that is an index tree is one like the others', () async {
        Uint8List database = withDatabase(entries, (execute) {
          execute('CREATE TABLE x (gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL, resolution TEXT NOT NULL) WITHOUT ROWID');
          execute('INSERT INTO x SELECT * FROM rec_hh');
          execute('DROP TABLE rec_hh');
          execute('ALTER TABLE x RENAME TO rec_hh');
        })['fork_recommend.sqlite']!;
        await expectImported(database);
        await expectRefusedAtOnce(deepen(database, 'rec_hh', depth: 5000, isIndex: true), 'SQLite 11');
      });

      test('the pages of a table twice, or those of another table', () async {
        Uint8List database = withDatabase(entries, (_) {})['fork_recommend.sqlite']!;
        ({int page, int pageSize}) table = rootOf('rec_hh');
        int start = (table.page - 1) * table.pageSize;
        int moved = database.length ~/ table.pageSize + 1;
        Uint8List twice = append(database, [Uint8List.sublistView(database, start, start + table.pageSize)])
          ..setAll(start, interiorPage([moved, moved], pageSize: table.pageSize));

        /// The primary key of the copy
        await expectRefusedAtOnce(twice, 'SQLite 1555');
        Uint8List other = Uint8List.fromList(database)..setAll(start, interiorPage([rootOf('rec_favorite').page], pageSize: table.pageSize));

        /// A token isn't a time, and the last column has no value
        await expectRefusedAtOnce(other, startsWith('SQLite '));
      });

      test('a long value whose pages lead to each other', () async {
        Uint8List database = withDatabase(entries, (execute) => execute("INSERT INTO rec_kv VALUES ('long', '${'y' * 20000}')"))['fork_recommend.sqlite']!;
        const int pageSize = 4096;
        List<int> pages = [
          for (int page = 1; page * pageSize < database.length; page++)
            if (latin1.decode(database.sublist(page * pageSize + 4, page * pageSize + 12)) == 'yyyyyyyy') page + 1,
        ];
        expect(pages, hasLength(greaterThan(3)));

        /// The first one that isn't the last leads to itself
        int start = (pages.first - 1) * pageSize;
        database.setAll(start, _uint32(pages.first));
        await expectImported(database);

        /// As long as the row says, and no longer
        expect(await target.dao.getKv('long'), hasLength(20000));
      });
    });

    group('is only opened if its list of tables is like a real one:', () {
      Future<void> expectNotOpened(Uint8List database, String detail, {RecTransferLimits limits = const RecTransferLimits()}) async {
        List<String> opened = [];
        RecTransfer transfer = target.buildTransfer(limits: limits, openDatabase: (file, {required isReadOnly}) {
          opened.add(file.path);
          return openForeignRecDatabase(file, isReadOnly: isReadOnly, isolateSetup: useHostSqlite);
        });
        await expectLater(
          transfer.check(zip({...entries, 'fork_recommend.sqlite': database}), member: 1),
          throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.damaged, detail))),
        );
        expect(opened, isEmpty);
      }

      test('no statistics, which SQLite reads at once and as a whole', () async {
        for (String name in ['sqlite_stat1', 'SQLITE_Stat4']) {
          await expectNotOpened(withDatabase(entries, (execute) {
            execute('CREATE TABLE abcdefghijkl (tbl, idx, stat)');
            execute('PRAGMA writable_schema = ON');
            execute("UPDATE sqlite_master SET name = '$name', tbl_name = '$name', sql = 'CREATE TABLE $name (tbl, idx, stat)' WHERE name = 'abcdefghijkl'");
          })['fork_recommend.sqlite']!, 'statistics');
        }
      });

      test('no row that goes on on other pages', () async {
        await expectNotOpened(withDatabase(entries, (execute) => execute("CREATE TABLE more (a DEFAULT '${'x' * 61000}')"))['fork_recommend.sqlite']!, 'list of tables');
      });

      test('nor one that only does because a part of every page is reserved', () async {
        File file = File(p.join(root.path, 'list.sqlite'));
        sqlite3.open(file.path)
          ..execute("CREATE TABLE more (a DEFAULT '${'x' * 3800}')")
          ..dispose();
        expect(await readRecDatabaseHeader(file, const RecTransferLimits()), 0);
        file.writeAsBytesSync(file.readAsBytesSync()..[20] = 255);
        await expectLater(readRecDatabaseHeader(file, const RecTransferLimits()), throwsA(isA<RecDataException>()));
      });

      test('few rows', () async {
        Uint8List database = entries['fork_recommend.sqlite']!;
        Database file = sqlite3.open((File(p.join(root.path, 'list.sqlite'))..writeAsBytesSync(database)).path);
        Row list = file.select('SELECT COUNT(*) AS n, SUM(octet_length(sql)) AS size FROM sqlite_master').single;
        file.dispose();
        expect([list['n'], list['size']], [11, lessThan(2500)]);
        RecTransfer transfer = target.buildTransfer(limits: const RecTransferLimits(schemaRows: 11));
        await transfer.discard(await transfer.check(zip(entries), member: 1));
        await expectNotOpened(database, 'list of tables', limits: const RecTransferLimits(schemaRows: 10));
        await expectNotOpened(database, 'list of tables', limits: const RecTransferLimits(schemaSize: 1000));

        /// Any number of rows may have the same bytes. SQLite accepts them if they are about an index it has made itself.
        ByteData data = ByteData.sublistView(Uint8List.fromList(database));
        int rows = data.getUint16(103);
        int row = [for (int i = 0; i < rows; i++) data.getUint16(108 + 2 * i)]
            .firstWhere((position) => latin1.decode(database.sublist(position, position + 40)).contains('sqlite_autoindex_rec_kv_1'));
        for (int i = rows; i < 101; i++) {
          data.setUint16(108 + 2 * i, row);
        }
        data.setUint16(103, 101);
        await expectNotOpened(data.buffer.asUint8List(), 'list of tables');
      });

      test('nothing that leads out of the page', () async {
        for ((int, List<int>) change in [
          (108, [0xff, 0xff]), (108, [0x0f, 0xff]), (16, [0, 0]), (56, [0, 0, 0, 2]), (103, [255, 255]), //
        ]) {
          await expectNotOpened(Uint8List.fromList(entries['fork_recommend.sqlite']!)..setAll(change.$1, change.$2), 'list of tables');
        }
        for (int length in [0, 99, 100]) {
          await expectNotOpened(entries['fork_recommend.sqlite']!.sublist(0, length), 'not a database');
        }
      });
    });

    test('may not say much more than it holds', () async {
      /// Rows from before a column was added have its default value, which is stored once, here in the list of tables
      File file = zip(withDatabase(entries, (execute) {
        execute('DROP TABLE rec_hh');
        execute('CREATE TABLE rec_hh (gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL)');
        execute('WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO rec_hh SELECT i, 1 FROM n');
        execute("ALTER TABLE rec_hh ADD COLUMN resolution TEXT NOT NULL DEFAULT '${'x' * 1300}'");
      }));
      await expectLater(
        target.buildTransfer().check(file, member: 1),
        throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.damaged, 'size'))),
      );

      Database database = sqlite3.open(p.join(root.path, 'changed.sqlite'));
      int total = 0;
      for (String table in RecDatabase.tables) {
        for (Row column in database.select('PRAGMA table_info($table)')) {
          total += database.select('SELECT COALESCE(SUM(octet_length(${column['name']})), 0) AS n FROM $table').single['n'] as int;
        }
      }
      database.dispose();
      int size = File(p.join(root.path, 'changed.sqlite')).lengthSync();
      expect(total, greaterThan(6000000));
      for ((RecTransferLimits, Object) row in [
        (RecTransferLimits(contentRatio: 0, contentSlack: total), completes),
        (RecTransferLimits(contentRatio: 0, contentSlack: total - 1), throwsTransfer(RecTransferError.damaged)),
        (RecTransferLimits(contentRatio: 1, contentSlack: total - size), completes),
        (RecTransferLimits(contentRatio: 1, contentSlack: total - size - 1), throwsTransfer(RecTransferError.damaged)),
      ]) {
        RecTransfer transfer = target.buildTransfer(limits: row.$1);
        await expectLater(transfer.check(file, member: 1).then(transfer.discard), row.$2);
      }
    });

    group('is not called damaged if the storage is full:', () {
      File file() => zip(withDatabase(entries, (execute) => execute(
          "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO rec_favorite (gid, token, seq) SELECT 90000 + i, 'abcdefghij', i FROM n")));

      /// The staging database is the only one that is written
      RecTransfer build(QueryExecutor Function(File file) openStaging) => target.buildTransfer(
            openDatabase: (file, {required isReadOnly}) =>
                isReadOnly ? openForeignRecDatabase(file, isReadOnly: true, isolateSetup: useHostSqlite) : openStaging(file),
          );

      test('SQLite has no more pages', () async {
        RecTransfer transfer = build((file) => NativeDatabase.createInBackground(file, setup: _limitPages, isolateSetup: useHostSqlite));
        await expectLater(
          transfer.check(file(), member: 1),
          throwsA(isA<RecTransferException>().having((e) => (e.reason, e.detail), 'reason', (RecTransferError.storage, 'SQLite 13'))),
        );
        expect(target.leftovers(), isEmpty);
      });

      test('every error that means it, and no other', () async {
        Object rolledBack(Object cause) => CouldNotRollBackException(cause, StackTrace.current, SqliteException(1, 'no transaction is active'));
        for ((Object, RecTransferError) row in [
          (SqliteException(13, 'x'), RecTransferError.storage),
          (SqliteException(10 | (3 << 8), 'x'), RecTransferError.storage),
          (SqliteException(14, 'x'), RecTransferError.storage),
          (rolledBack(SqliteException(14 | (2 << 8), 'x')), RecTransferError.storage),
          (SqliteException(8 | (6 << 8), 'x'), RecTransferError.storage),
          (SqliteException(8, 'x'), RecTransferError.damaged),
          (SqliteException(8 | (4 << 8), 'x'), RecTransferError.damaged),
          (rolledBack(SqliteException(13, 'x')), RecTransferError.storage),
          (rolledBack(const FileSystemException('x')), RecTransferError.storage),
          (const FileSystemException('x', '/secret'), RecTransferError.storage),
          (rolledBack(SqliteException(11, 'x')), RecTransferError.damaged),
          (SqliteException(19, 'x'), RecTransferError.damaged),
          (StateError('x'), RecTransferError.damaged),
        ]) {
          RecTransfer transfer = build((_) => LazyDatabase(() => throw row.$1));
          await expectLater(transfer.check(zip(entries), member: 1), throwsTransfer(row.$2), reason: '${row.$1.runtimeType}');
        }
      });
    });

    test('is read without keeping the app from doing anything else', () async {
      int rows = 0;
      int? turn;
      await target.dao.readAll('rec_gallery', (_) {
        if (++rows == 1) {
          Timer.run(() => turn = rows);
        }
        Stopwatch slow = Stopwatch()..start();
        while (slow.elapsedMilliseconds < 5) {}
      });
      expect([rows, turn], [5, inInclusiveRange(1, 4)]);
    });

    test('must have values the app can read', () async {
      Future<void> put(String key, String value) => expectDamaged(["INSERT OR REPLACE INTO rec_kv (k, v) VALUES ('$key', '$value')"]);
      const String meta = '"trainedAt": 1, "nPos": 1, "nNeg": 1, "nFeatures": 1, "durationMs": 1';
      const String headMeta = '"nPos": 1, "nNeg": 1, "embeddedPositives": 1, "embeddedNegatives": 1, "durationMs": 1';
      for ((String, String) row in [
        ('model_meta', '{"version":"x"}'), ('model_meta', '{'), ('model_meta', '{}'),
        ('model_meta', '{"version": 1, ${meta.replaceFirst('1', '99999999999999')}}'),
        ('model_version', 'x'), ('fav_full_seq', 'x'), ('fav_changes', ''), ('feed_high_water', '1.5'), ('member_id', 'me'), ('cover_head_version', 'x'),
        ('last_refresh_at', '99999999999999'), ('fav_full_done_at', '-1'),
        ('fav_full_order', 'random'), ('creator_crawled', '[]'), ('creator_crawled', '{"x": [[]]}'), ('creator_crawled', '{"x": "1"}'), ('creator_crawled', '{"x": null}'), ('creator_crawled', '{"x": 1.5}'),
        ('cover_head_meta', '{}'), ('cover_head_meta', '{"model": 5}'), ('cover_head_meta', '{"model": "$testModelId"}'), ('cover_head_meta', '{"model": "unknown"}'),
        ('cover_head_meta', '{"model": "$testModelId", "version": 1, "trainedAt": 99999999999999, $headMeta}'),
        ('cover_head_vectors', '?'), ('cover_head_vectors', 'AAAA'), for (double x in [double.nan, double.infinity])
          for (int part in [0, 1, 2]) ('cover_head_vectors', base64Encode(Uint8List.sublistView(Float64List(9)..fillRange(part * 3 + 1, part * 3 + 2, x)))),
      ]) {
        await put(row.$1, row.$2);
      }
      await expectDamaged(["DELETE FROM rec_kv WHERE k = 'cover_head_vectors'"]);
      await expectDamaged(["DELETE FROM rec_kv WHERE k = 'cover_head_meta'", "UPDATE rec_kv SET v = '?' WHERE k = 'cover_head_vectors'"]);

      /// A key nobody asks for is read as well
      await expectDamaged(["INSERT INTO rec_kv VALUES ('unknown', CAST(X'C328' AS TEXT))"]);
      await expectDamaged(["DELETE FROM rec_weight WHERE feature = ''"]);
      await expectDamaged(["INSERT INTO rec_weight VALUES ('no prefix', 1)"]);
      await expectDamaged(["INSERT INTO rec_weight VALUES ('t:no namespace', 1)"]);
      await expectDamaged(['UPDATE rec_candidate SET state = 7']);
      await expectDamaged(["UPDATE rec_gallery SET tags = 'no namespace'"]);
      await expectDamaged(['UPDATE rec_gallery SET posted = 99999999999999']);
      await expectDamaged(['UPDATE rec_hh SET ts = 99999999999999']);
      expect(confirmed, isEmpty);

      /// The state of a walk that was interrupted is fine, and what is never taken from the file doesn't matter
      expect(
        await import(zip(withDatabase(entries, (execute) => execute(
            "INSERT OR REPLACE INTO rec_kv (k, v) VALUES ('fav_full_order', 'favoritedTime'), ('fav_full_cursor', '1-2'), ('fav_full_seq', '50'), ('cooldown_until', 'x')")))),
        isTrue,
      );
    });

    test('must have embeddings of the right length for the models this version knows', () async {
      await expectDamaged(["UPDATE rec_cover SET emb = X'01' WHERE emb IS NOT NULL"]);
      await expectDamaged(["INSERT INTO rec_cover (gid, model, emb, at) VALUES (77, 'big', X'01020304', 1)"]);
      expect(await import(zip(withDatabase(entries, (execute) => execute("INSERT INTO rec_cover (gid, model, emb, at) VALUES (77, 'unknown', X'01', 1)")))), isTrue);
    });

    test('must have valid UTF-8 in every text of every table', () async {
      const Map<String, List<String>> texts = {
        'rec_gallery': ['token', 'title', 'title_jpn', 'category', 'uploader', 'thumb', 'tags'], 'rec_favorite': ['token'], 'rec_candidate': ['source'], //
        'rec_weight': ['feature'], 'rec_kv': ['k', 'v'], 'rec_hh': ['resolution'], 'rec_cover': ['model'],
      };
      expect(texts.keys, unorderedEquals(RecDatabase.tables));
      for (MapEntry<String, List<String>> table in texts.entries) {
        for (String column in table.value) {
          /// The last row, the first one could be found by accident
          await expectDamaged(["UPDATE ${table.key} SET $column = CAST(X'613AC328' AS TEXT) WHERE rowid = (SELECT MAX(rowid) FROM ${table.key})"]);
        }
      }
      expect(confirmed, isEmpty);
    });

    test('is read to its end, and not with endless texts', () async {
      const String many = 'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 250)';
      String insert(String token) => "$many INSERT INTO rec_favorite (gid, token, seq) SELECT 90000 + i, $token, i FROM n";
      expect(await import(zip(withDatabase(entries, (execute) => execute(insert("'t'"))))), isTrue);
      expect(await target.dao.countFavorites(), 254);
      await expectDamaged([insert("CASE i WHEN 250 THEN CAST(X'C328' AS TEXT) ELSE 't' END")]);
      await expectDamaged(['UPDATE rec_gallery SET title = hex(zeroblob(40000))']);
    });

    test('of another encoding is refused', () async {
      File file = File(p.join(root.path, 'utf16.sqlite'));
      Database database = sqlite3.open(file.path)..execute("PRAGMA encoding = 'UTF-16le'");
      File(p.join(root.path, 'utf8.sqlite')).writeAsBytesSync(entries['fork_recommend.sqlite']!);
      Database original = sqlite3.open(p.join(root.path, 'utf8.sqlite'));
      for (Row row in original.select('SELECT sql FROM sqlite_master WHERE sql IS NOT NULL')) {
        database.execute(row['sql'] as String);
      }
      database
        ..execute('PRAGMA user_version = 2')
        ..dispose();
      original.dispose();
      await expectRefused(zip({...entries, 'fork_recommend.sqlite': file.readAsBytesSync()}), RecTransferError.damaged);
    });

    test('larger than the limit is not unpacked', () async {
      int size = entries['fork_recommend.sqlite']!.length;
      File file = zip(entries);
      RecTransfer transfer = target.buildTransfer(limits: RecTransferLimits(databaseSize: size - 1));
      await expectLater(transfer.check(file, member: 1), throwsA(isA<RecTransferException>().having((e) => e.detail, 'detail', 'too large')));
      expect(target.leftovers(), isEmpty);
      transfer = target.buildTransfer(limits: RecTransferLimits(databaseSize: size));
      await transfer.discard(await transfer.check(file, member: 1));
    });

    test('is opened without trust', () async {
      File file = File(p.join(root.path, 'foreign.sqlite'))..writeAsBytesSync(entries['fork_recommend.sqlite']!);
      for (bool isReadOnly in [true, false]) {
        RecDatabase database = RecDatabase(openForeignRecDatabase(file, isReadOnly: isReadOnly, isolateSetup: useHostSqlite));
        Future<Object?> pragma(String name) async => (await database.customSelect('PRAGMA $name').getSingle()).data.values.single;
        expect([await pragma('trusted_schema'), await pragma('cell_size_check'), await pragma('query_only')], [0, 1, isReadOnly ? 1 : 0]);
        Future<void> write = database.customStatement("UPDATE rec_hh SET resolution = 'x'");
        await (isReadOnly ? expectLater(write, throwsA(anything)) : write);
        await database.close();
      }
    });
  });

  group('and runs', () {
    late Completer<FavoritePage> page;
    late Completer<void> requested;

    setUp(() {
      page = Completer();
      requested = Completer();
      target.fetchFavorites = () {
        requested.complete();
        return page.future;
      };
    });

    test('an import waits for the end of a refresh, before it checks the file', () async {
      File file = await export();
      Future<RecRunResult> run = target.service.refresh();
      await requested.future;
      Future<bool> result = import(file);
      await Future.delayed(const Duration(milliseconds: 200));
      expect([confirmed, await target.dao.countFavorites(), target.service.transferStep], [isEmpty, 5, RecTransferStep.importing]);

      target.service.cancel();
      page.complete(const FavoritePage(rows: [], nextCursor: null));
      expect(await run, RecRunResult.cancelled);
      expect([await result, await target.dao.countFavorites()], [true, 4]);
    });

    test('one that began while the user was asked is cancelled, and a new feed does not wait for it', () async {
      File file = await export();
      late Future<RecRunResult> run;
      Future<bool> result = import(file, onConfirm: () async {
        run = target.service.refresh();
        await requested.future;

        /// The answer to this request is still waited for, but there is no end after it
        target.fetchFavorites = () => Completer<FavoritePage>().future;
        Timer(const Duration(milliseconds: 100), () => page.complete(FavoritePage(
              rows: [for (int gid in [1, 2]) (gid: gid, token: 't', favcat: 0, favedAt: null)],
              nextCursor: '2',
            )));
      });
      while (confirmed.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      await requested.future;
      await Future.delayed(const Duration(milliseconds: 50));
      Future<bool> change = target.service.changeFeed(SearchConfig(keyword: 'edited'));
      const Duration limit = Duration(seconds: 10);
      expect(await run.timeout(limit), RecRunResult.cancelled);
      expect([await result.timeout(limit), await change.timeout(limit)], [true, true]);
      expect([await target.dao.countFavorites(), RecFeedConfig.parse(target.feed!).keyword], [4, 'edited']);
    });

    test('a refresh that waits for another run is dropped as well', () async {
      File file = await export();
      const int count = RecConstants.minPositives;
      await target.dao.upsertFavorites([for (int i = 0; i < count; i++) RecFavorite(gid: 50000 + i, token: 't', seq: i)]);
      await target.dao.upsertGalleries([for (int i = 0; i < count; i++) buildRecGallery(50000 + i, tags: ['artist:x'])]);
      Completer<void> training = Completer();
      Completer<void> end = Completer();
      target.train = (input) async {
        training.complete();
        await end.future;
        return trainModel(input);
      };
      late Future<RecRunResult> retrain;
      late Future<RecRunResult> refresh;
      expect(
        await import(file, onConfirm: () async {
          retrain = target.service.retrain();
          await training.future;
          refresh = target.service.refresh();
          Timer(const Duration(milliseconds: 100), end.complete);
        }),
        isTrue,
      );
      page.complete(const FavoritePage(rows: [], nextCursor: null));
      expect([await retrain, await refresh, requested.isCompleted], [RecRunResult.cancelled, RecRunResult.cancelled, false]);
    });

    test('one that began while the user was asked goes on if the user does not want the import', () async {
      File file = await export();
      late Future<RecRunResult> run;
      expect(
        await import(file, isConfirmed: false, onConfirm: () async {
          run = target.service.refresh();
          await requested.future;
        }),
        isFalse,
      );
      page.complete(const FavoritePage(rows: [], nextCursor: null));
      expect(await run, RecRunResult.completed);
    });

    test('an export does not wait', () async {
      Future<RecRunResult> run = target.service.refresh();
      await requested.future;
      expect(await target.service.exportData(withModels: false), isA<File>());
      target.service.cancel();
      page.complete(const FavoritePage(rows: [], nextCursor: null));
      await run;
    });
  });
}

List<int> _uint16(int value) => [value >> 8 & 255, value & 255];

List<int> _uint32(int value) => [..._uint16(value >> 16), ..._uint16(value & 0xffff)];

void _limitPages(Database database) => database.execute('PRAGMA max_page_count = 60');
