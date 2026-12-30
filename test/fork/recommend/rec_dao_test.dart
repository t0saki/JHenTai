import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:path/path.dart' as p;

import 'rec_test_util.dart';

const int day = RecConstants.secondsPerDay;

RecFavorite favorite(int gid, int seq, {int? favcat, int? favedAt}) =>
    RecFavorite(gid: gid, token: 'token$gid', favcat: favcat, favedAt: favedAt, seq: seq);

void main() {
  late RecDao dao;

  setUp(() => dao = openMemoryDao());
  tearDown(() => dao.close());

  Future<List<int>> favoriteOrder() async => (await dao.listFavorites(limit: 1000)).map((f) => f.gid).toList();

  Future<int> feed(List<int> gids, {int now = 0, int fetchedAt = 100}) =>
      dao.insertCandidates(gids.map((gid) => buildRecGallery(gid, fetchedAt: fetchedAt)).toList(), source: RecCandidate.feedSource, now: now);

  Future<List<int>> missing({int now = 0, int limit = 100}) async => (await dao.listMissingMetadata(now: now, limit: limit)).map((g) => g.gid).toList();

  test('schema', () async {
    Future<List<String>> names(String type) async => (await dao.db.customSelect(
          "SELECT name FROM sqlite_master WHERE type = ? AND name LIKE 'rec%' ORDER BY name",
          variables: [Variable(type)],
        ).get())
            .map((row) => row.read<String>('name'))
            .toList();
    expect(await names('table'), ['rec_candidate', 'rec_cover', 'rec_favorite', 'rec_gallery', 'rec_hh', 'rec_kv', 'rec_weight']);
    expect(await names('index'), ['rec_candidate_state_score', 'rec_gallery_posted']);
  });

  group('rec_gallery', () {
    test('round trip', () async {
      RecGallery full = RecGallery(
        item: buildItem(1,
            title: "it's", titleJpn: '日本', category: 'Manga', uploader: 'up', posted: 5, pages: 6, tags: ['female:a b', 'bare'], rootGid: 9),
        rating: 4.5,
        thumb: 'http://thumb',
        fetchedAt: 7,
      );
      await dao.upsertGalleries([full, buildRecGallery(2)]);

      RecGallery read = (await dao.getGallery(1))!;
      expect(read.item.tags, ['female:a b', 'temp:bare']);
      expect(read.toRow(), full.toRow());
      expect((await dao.getGallery(2))!.toRow(), buildRecGallery(2).toRow());
      expect((await dao.getGallery(2))!.item.tags, isEmpty);
      expect(await dao.getGallery(3), isNull);
    });

    test('upsert replaces everything but keeps a known cover', () async {
      await dao.upsertGalleries([buildRecGallery(1, thumb: 'old', fetchedAt: 0)]);
      await dao.upsertGalleries([buildRecGallery(1, tags: ['female:a'])]);
      RecGallery read = (await dao.getGallery(1))!;
      expect([read.thumb, read.fetchedAt, read.item.tags], ['old', 100, ['female:a']]);

      await dao.upsertGalleries([buildRecGallery(1, thumb: 'new')]);
      expect((await dao.getGallery(1))!.thumb, 'new');
    });

    test('getGalleries keeps the order and handles more gids than a statement takes', () async {
      List<int> gids = List.generate(1200, (i) => i + 1);
      await dao.upsertGalleries(gids.map(buildRecGallery).toList());
      List<int> asked = [9999, ...gids.reversed];
      expect((await dao.getGalleries(asked)).map((g) => g.gid), gids.reversed);
      await dao.deleteGalleries([1, 2]);
      expect((await dao.getGalleries([1, 2, 3])).map((g) => g.gid), [3]);
    });
  });

  group('missing metadata', () {
    test('candidates first, then favorites, newest first', () async {
      await dao.upsertFavorites([favorite(50, 1), favorite(40, 0), favorite(30, 2)]);
      await dao.upsertGalleries([buildRecGallery(30)]);
      await feed([60, 70, 50], fetchedAt: RecGallery.provisional);
      await feed([80]);

      expect(await missing(), [70, 60, 40, 50]);
      expect(await missing(limit: 1), [70]);
      expect((await dao.listMissingMetadata(now: 0, limit: 1)).single.token, 'token70');
      expect(await dao.countMissingMetadata(now: 0), 4);
    });

    test('unavailable galleries are retried after 6 hours, then after 30 days', () async {
      await dao.upsertFavorites([favorite(1, 0), favorite(2, 1)]);
      await feed([3], fetchedAt: RecGallery.provisional);
      await dao.upsertGalleries([buildRecGallery(2, tags: ['female:a'])]);

      await dao.markMetadataUnavailable([for (int gid in [1, 2, 3]) (gid: gid, token: 'token$gid')], now: 100 * day);
      expect((await dao.getGallery(1))!.hasMetadata, isFalse);
      expect((await dao.getGallery(3))!.hasMetadata, isFalse);
      expect((await dao.getGallery(2))!.item.tags, ['female:a']);
      const int firstRetry = 100 * day + 6 * 3600;
      expect(await missing(now: firstRetry), isEmpty);
      expect(await missing(now: firstRetry + 1), [3, 1]);

      await dao.markMetadataUnavailable([(gid: 1, token: 'token1')], now: firstRetry + 1);
      expect(await missing(now: 130 * day), [3]);
      expect(await missing(now: firstRetry + 1 + 30 * day), [3]);
      expect(await missing(now: firstRetry + 2 + 30 * day), [3, 1]);

      await dao.markMetadataUnavailable([(gid: 1, token: 'token1')], now: 140 * day);
      expect(await missing(now: 170 * day), [3]);
    });
  });

  group('rec_favorite', () {
    test('round trip, a null does not erase known values', () async {
      await dao.upsertFavorites([favorite(1, 5, favcat: 3, favedAt: 77)]);
      await dao.upsertFavorites([favorite(1, 6)]);
      RecFavorite read = (await dao.getFavorite(1))!;
      expect([read.gid, read.token, read.favcat, read.favedAt, read.seq], [1, 'token1', 3, 77, 6]);
      expect(await dao.getFavorite(2), isNull);
    });

    test('order, paging, lookup and deletion', () async {
      await dao.upsertFavorites([favorite(1, 2), favorite(2, 0), favorite(3, 1)]);
      expect(await favoriteOrder(), [2, 3, 1]);
      expect((await dao.listFavorites(limit: 1, offset: 1)).single.gid, 3);
      expect(await dao.countFavorites(), 3);
      expect(await dao.allFavoriteGids(), {1, 2, 3});
      expect(await dao.knownFavoriteGids([...List.generate(1000, (i) => 5000 + i), 3, 1]), {1, 3});

      expect(await dao.deleteFavoritesNotIn({1, 3, 99}), 1);
      expect(await favoriteOrder(), [3, 1]);
      await dao.deleteFavorites([3]);
      expect(await favoriteOrder(), [1]);
    });

    test('prepend', () async {
      await dao.prependFavorites([favorite(1, 0), favorite(2, 0)]);
      await dao.prependFavorites([favorite(3, 0), favorite(4, 0)]);
      expect(await favoriteOrder(), [3, 4, 1, 2]);
    });

    test('a full walk detects removed favorites across restarts', () async {
      await dao.prependFavorites([favorite(1, 0), favorite(2, 0), favorite(3, 0), favorite(4, 0)]);

      /// given up after one row
      await dao.beginFavoriteWalk();
      await dao.upsertFavorites([favorite(1, 0)]);

      await dao.beginFavoriteWalk();
      expect(await favoriteOrder(), [1, 2, 3, 4]);
      await dao.upsertFavorites([favorite(5, 0), favorite(2, 1)]);
      expect(await favoriteOrder(), [5, 2, 1, 3, 4]);

      /// favorited in the details page meanwhile
      await dao.prependFavorites([favorite(6, 0)]);
      await dao.upsertFavorites([favorite(4, 2)]);

      expect(await dao.finishFavoriteWalk(), 2);
      expect(await favoriteOrder(), [6, 5, 2, 4]);
      expect(await dao.finishFavoriteWalk(), 0);
    });

    test('a walk into an empty table', () async {
      await dao.beginFavoriteWalk();
      await dao.upsertFavorites([favorite(1, 0)]);
      expect(await dao.finishFavoriteWalk(), 0);
      expect(await favoriteOrder(), [1]);
    });
  });

  group('rec_candidate', () {
    test('insert skips favorites and known candidates', () async {
      await dao.upsertFavorites([favorite(1, 0)]);
      expect(await feed([1, 2, 3], now: 10), 2);
      await dao.setCandidateState(2, RecCandidateState.dismissed);
      await dao.upsertGalleries([buildRecGallery(2, thumb: 'x', fetchedAt: 55)]);
      expect(await dao.insertCandidates([buildRecGallery(2, fetchedAt: 0), buildRecGallery(4)], source: RecCandidate.creatorSource('artist:a'), now: 20), 1);

      RecCandidate known = (await dao.getCandidate(2))!;
      expect([known.source, known.firstSeen, known.state, known.score, known.scoredModel], ['feed', 10, RecCandidateState.dismissed, null, null]);
      expect((await dao.getGallery(2))!.fetchedAt, 55);
      expect((await dao.getCandidate(4))!.source, 'creator:artist:a');
      expect(await dao.getCandidate(1), isNull);
    });

    test('state changes', () async {
      await feed([1, 2, 3]);
      const Set<RecCandidateState> fresh = {RecCandidateState.fresh};
      expect(await dao.setCandidateState(1, RecCandidateState.dismissed), isTrue);
      expect(await dao.setCandidateState(1, RecCandidateState.opened, onlyFrom: fresh), isFalse);
      expect(await dao.setCandidateState(2, RecCandidateState.opened, onlyFrom: fresh), isTrue);
      expect(await dao.setCandidateState(99, RecCandidateState.opened), isFalse);
      expect((await dao.getCandidate(1))!.state, RecCandidateState.dismissed);

      await dao.upsertFavorites([favorite(2, 0), favorite(50, 1)]);
      expect(await dao.markFavoritedCandidates(), 1);
      expect(await dao.markFavoritedCandidates(), 0);
      expect((await dao.getCandidate(2))!.state, RecCandidateState.favorited);
      expect(await dao.countCandidates(), 3);
      expect(await dao.countCandidates({RecCandidateState.fresh, RecCandidateState.favorited}), 2);
    });

    test('scoring and ranking', () async {
      await feed([1, 2, 3, 4, 5]);
      await feed([6], fetchedAt: RecGallery.provisional);
      await dao.insertCandidates([buildRecGallery(7, category: '')], source: 'feed', now: 0);
      await dao.setCandidateState(4, RecCandidateState.dismissed);
      await dao.setCandidateState(3, RecCandidateState.opened);

      Future<List<int>> due(int version) async => (await dao.listCandidatesToScore(modelVersion: version, limit: 10)).map((i) => i.gid).toList();
      expect(await due(1), [5, 3, 2, 1]);
      expect(await dao.listCandidatesToScore(modelVersion: 1, limit: 2), hasLength(2));

      await dao.updateScores({1: 0.5, 2: -1, 3: 2, 5: 0.5}, modelVersion: 1);
      expect(await due(1), isEmpty);
      expect(await due(2), [5, 3, 2, 1]);

      var ranked = await dao.listRanked(limit: 10);
      expect(ranked.map((r) => r.gallery.gid), [3, 5, 1, 2]);
      expect([ranked.first.candidate.score, ranked.first.candidate.scoredModel, ranked.first.candidate.state], [2.0, 1, RecCandidateState.opened]);
      expect((await dao.listRanked(limit: 2, offset: 1)).map((r) => r.gallery.gid), [5, 1]);
      expect(await dao.listRankedKeys(), [
        (gid: 3, score: 2.0, posted: 0, firstSeen: 0, source: 'feed'),
        (gid: 5, score: 0.5, posted: 0, firstSeen: 0, source: 'feed'),
        (gid: 1, score: 0.5, posted: 0, firstSeen: 0, source: 'feed'),
        (gid: 2, score: -1.0, posted: 0, firstSeen: 0, source: 'feed'),
      ]);
    });

    test('the keys of the ranking tell where and when a candidate was found', () async {
      await dao.insertCandidates([buildRecGallery(1, posted: 7)], source: RecCandidate.creatorSource('group:a b'), now: 20);
      await dao.updateScores({1: 0.5}, modelVersion: 1);
      expect(await dao.listRankedKeys(), [(gid: 1, score: 0.5, posted: 7, firstSeen: 20, source: 'creator:group:a b')]);
    });

    test('pruning keeps galleries that are still referenced', () async {
      await feed([1, 2], now: 10);
      await feed([3], now: 20);
      await dao.upsertFavorites([favorite(2, 0)]);
      expect(await dao.pruneCandidates(firstSeenBefore: 20), 2);
      expect((await dao.getGalleries([1, 2, 3])).map((g) => g.gid), [2, 3]);

      await feed([4]);
      await dao.setCandidateState(3, RecCandidateState.opened);
      expect(await dao.deleteCandidatesInState(RecCandidateState.fresh), 1);
      expect((await dao.getGalleries([3, 4])).map((g) => g.gid), [3]);
    });
  });

  test('a dismissed candidate outlives the retention: it stays dismissed and a negative', () async {
    await feed([1, 2], now: 10);
    await dao.setCandidateState(1, RecCandidateState.dismissed);
    expect(await dao.pruneCandidates(firstSeenBefore: 20), 1);

    expect(await feed([1, 2], now: 30), 1);
    expect((await dao.getCandidate(1))!.state, RecCandidateState.dismissed);
    expect((await dao.loadTrainingInput(backgroundGz: Uint8List(0), now: 40)).dismissed.map((i) => i.gid), [1]);
  });

  test('the rank of a favorite is dense whatever its position', () async {
    await dao.upsertFavorites([favorite(1, 1000000007), favorite(2, -5), favorite(3, 40), favorite(4, 1000000000)]);
    await dao.upsertGalleries([for (int gid in [1, 2, 3, 4]) buildRecGallery(gid)]);
    TrainingInput input = await dao.loadTrainingInput(backgroundGz: Uint8List(0), now: 0);
    expect({for (var f in input.favorites) f.item.gid: f.rank}, {2: 0, 3: 1, 4: 2, 1: 3});
  });

  test('training input', () async {
    const int now = 100 * day;
    await dao.beginFavoriteWalk();
    await dao.upsertFavorites([favorite(1, 0, favedAt: 5), favorite(2, 1), favorite(3, 2), favorite(4, 3)]);
    await dao.upsertGalleries([buildRecGallery(1, tags: ['female:a']), buildRecGallery(4), buildRecGallery(3, category: '')]);
    await feed([10, 11, 12, 13], now: now - 14 * day - 1);
    await feed([14], now: now - 14 * day - 1, fetchedAt: RecGallery.provisional);
    await feed([15, 16], now: now - 14 * day);
    await dao.setCandidateState(11, RecCandidateState.opened);
    await dao.setCandidateState(12, RecCandidateState.favorited);
    await dao.setCandidateState(13, RecCandidateState.dismissed);
    await dao.setCandidateState(16, RecCandidateState.dismissed);

    TrainingInput input = await dao.loadTrainingInput(backgroundGz: Uint8List(3), now: now);
    expect({for (var f in input.favorites) (f.item.gid, f.favedAt, f.rank)}, {(1, 5, 0), (4, null, 3)});
    expect(input.favorites.firstWhere((f) => f.item.gid == 1).item.tags, ['female:a']);
    expect(input.favoriteGids.toSet(), {1, 2, 3, 4});
    expect(input.observedNegatives.map((i) => i.gid).toSet(), {10, 11});
    expect(input.dismissed.map((i) => i.gid).toSet(), {13, 16});
    expect([input.now, input.backgroundGz.length], [now, 3]);
    expect(await dao.countTrainableFavorites(), 2);
  });

  group('old works', () {
    const int now = 1000 * day;
    const int firstSeen = now - 20 * day;

    Future<TrainingInput> load() => dao.loadTrainingInput(backgroundGz: Uint8List(0), now: now);

    test('are no observed negatives, but dismissed ones still are negatives', () async {
      Future<void> insert(List<int> gids, String source, int posted) =>
          dao.insertCandidates([for (int gid in gids) buildRecGallery(gid, posted: posted)], source: source, now: firstSeen);

      await insert([1, 2, 3], 'creator:artist:a', firstSeen - 400 * day);
      await insert([4], 'creator:artist:a', firstSeen - 5 * day);
      await insert([5], 'feed', firstSeen - 400 * day);
      await dao.setCandidateState(2, RecCandidateState.dismissed);
      await dao.setCandidateState(3, RecCandidateState.opened);

      TrainingInput input = await load();
      expect(input.observedNegatives.map((i) => i.gid).toSet(), {4, 5});
      expect(input.dismissed.map((i) => i.gid), [2]);
    });

    test('are the same ones in SQL and in Dart', () async {
      const int limit = firstSeen - RecConstants.oldWorkAgeSeconds;
      int gid = 0;
      Set<int> expected = {};
      for (String source in ['feed', 'creator:artist:a', 'creator:group:g', 'creator:', 'creator', 'Creator:artist:a', 'xcreator:artist:a']) {
        for (int posted in [0, limit - 1, limit, limit + 1, firstSeen, now]) {
          gid++;
          await dao.insertCandidates([buildRecGallery(gid, posted: posted)], source: source, now: firstSeen);
          if (RecCandidate.isOldWork(source: source, posted: posted, firstSeen: firstSeen)) {
            expected.add(gid);
          }
        }
      }
      expect(expected, hasLength(3 * 2));

      Set<int> others = (await load()).observedNegatives.map((i) => i.gid).toSet();
      expect({for (int i = 1; i <= gid; i++) i}.difference(others), expected);
    });
  });

  test('model is replaced as a whole and versioned', () async {
    expect(await dao.loadModel(), isNull);
    expect(await dao.modelVersion(), 0);

    TrainingOutput output(Map<String, double> weights, double bias) =>
        TrainingOutput(weights: weights, bias: bias, nPos: 1, nNeg: 2, durationMs: 3);
    await dao.saveModel(output({'t:a': 0.1, 't:b': -2.5}, 0.7), trainedAt: 50);
    RecModel saved = await dao.saveModel(output({'t:b': 1.5, 'u:x': 1}, -0.7), trainedAt: 60);

    RecModel loaded = (await dao.loadModel())!;
    for (RecModel model in [saved, loaded]) {
      expect(model.weights, {'t:b': 1.5, 'u:x': 1.0});
      expect(model.bias, -0.7);
      expect(model.meta.toJson(), {'version': 2, 'trainedAt': 60, 'nPos': 1, 'nNeg': 2, 'nFeatures': 2, 'durationMs': 3});
    }
    expect(await dao.modelVersion(), 2);
  });

  test('a failed transaction leaves nothing behind', () async {
    await expectLater(
      dao.transaction(() async {
        await dao.upsertFavorites([favorite(1, 0)]);
        await dao.setKv('cursor', 'x');
        throw StateError('parse');
      }),
      throwsStateError,
    );
    expect(await dao.countFavorites(), 0);
    expect(await dao.getKv('cursor'), isNull);
  });

  test('rec_kv', () async {
    await dao.setKv('a', '1');
    await dao.setKv('a', '2');
    await dao.setKvJson('j', {'x': [1, null]});
    await dao.setKv('broken', '{');
    await dao.setKv('list', '[]');
    expect(await dao.getKv('a'), '2');
    expect(await dao.getKvInt('a'), 2);
    expect(await dao.getKvInt('j'), isNull);
    expect(await dao.getKvJson('j'), {'x': [1, null]});
    expect(await dao.getKvJson('broken'), isNull);
    expect(await dao.getKvJson('list'), isNull);
    expect(await dao.getKvJson('none'), isNull);
    await dao.deleteKv('a');
    expect(await dao.getKv('a'), isNull);
  });

  test('rec_hh', () async {
    await dao.putHHDownload((gid: 1, ts: 5, resolution: '1280x'));
    await dao.putHHDownload((gid: 1, ts: 6, resolution: 'Original'));
    expect(await dao.getHHDownload(1), (gid: 1, ts: 6, resolution: 'Original'));
    expect(await dao.getHHDownload(2), isNull);
  });

  test('clearAll keeps a running cooldown only', () async {
    await dao.upsertFavorites([favorite(1, 0)]);
    await feed([2]);
    await dao.putHHDownload((gid: 1, ts: 5, resolution: '1280x'));
    await dao.setKvInt(RecKvKeys.cooldownUntil, 9);
    await dao.setKvInt(RecKvKeys.feedHighWater, 9);
    await dao.clearAll();
    expect([await dao.countFavorites(), await dao.countCandidates(), await dao.getGallery(2), await dao.getHHDownload(1)], [0, 0, null, null]);
    expect(await dao.getKvInt(RecKvKeys.feedHighWater), isNull);
    expect(await dao.getKvInt(RecKvKeys.cooldownUntil), 9);
  });

  group('file', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('jhentai_rec_test_');
      pathService.appSupportDir = dir;
      pathService.appDocDir = dir;
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('lies next to the main database', () {
      expect(recDatabaseFile().path, p.join(dir.path, 'fork_recommend.sqlite'));
    });

    test('data survives reopening', () async {
      RecDao first = RecDao(RecDatabase(NativeDatabase(recDatabaseFile())));
      await first.upsertFavorites([favorite(1, 0)]);
      await first.close();

      RecDao second = RecDao(RecDatabase(NativeDatabase(recDatabaseFile())));
      expect(await second.countFavorites(), 1);
      await second.close();
    });

    test('a creation interrupted before the version was written is completed', () async {
      RecDao first = RecDao(RecDatabase(NativeDatabase(recDatabaseFile())));
      await first.setKv('a', '1');
      await first.db.customStatement('DROP TABLE rec_hh');
      await first.db.customStatement('PRAGMA user_version = 0');
      await first.close();

      RecDao second = RecDao(RecDatabase(NativeDatabase(recDatabaseFile())));
      expect(await second.getKv('a'), '1');
      expect(await second.getHHDownload(1), isNull);
      await second.close();
    });
  });
}
