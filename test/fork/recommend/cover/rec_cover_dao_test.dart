import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:path/path.dart' as p;

import '../rec_test_util.dart';
import 'rec_cover_test_util.dart';

const int day = RecConstants.secondsPerDay;
const int now = 100 * day;

void main() {
  late RecDao dao;

  setUp(() => dao = openMemoryDao());
  tearDown(() => dao.close());

  /// Newest first
  Future<void> favorites(List<int> gids, {String thumb = 't'}) async {
    await dao.upsertFavorites([for (int i = 0; i < gids.length; i++) RecFavorite(gid: gids[i], token: 't', seq: i)]);
    await dao.upsertGalleries([for (int gid in gids) buildRecGallery(gid, thumb: thumb)]);
  }

  /// By gid, a null isn't scored
  Future<void> candidates(Map<int, double?> scores, {String thumb = 't'}) async {
    await dao.insertCandidates([for (int gid in scores.keys) buildRecGallery(gid, thumb: thumb)], source: 'feed', now: 10);
    await dao.updateScores({
      for (MapEntry<int, double?> entry in scores.entries)
        if (entry.value != null) entry.key: entry.value!,
    }, modelVersion: 1);
  }

  Future<void> embed(Iterable<int> gids, {String model = testModelId, List<int> values = const [1, -2, 127]}) async {
    for (int gid in gids) {
      await dao.putCover(gid, model: model, embedding: Int8List.fromList(values), now: now);
    }
  }

  Future<List<int>> dueFavorites({int at = now, int limit = 100, String model = testModelId}) async =>
      (await dao.listFavoritesToEmbed(model: model, now: at, limit: limit)).map((task) => task.gid).toList();

  Future<List<int>> dueCandidates({int limit = 100, bool shuffled = false, String model = testModelId}) async =>
      (await dao.listCandidatesToEmbed(model: model, now: now, limit: limit, shuffled: shuffled)).map((task) => task.gid).toList();

  group('covers to embed', () {
    test('favorites, newest first', () async {
      await favorites([5, 9, 7, 8]);
      await dao.upsertGalleries([buildRecGallery(8, thumb: 'https://ehgt.org/8.webp')]);
      await dao.upsertFavorites([const RecFavorite(gid: 6, token: 't', seq: -1)]);
      expect(await dueFavorites(), [5, 9, 7, 8]);
      expect((await dao.listFavoritesToEmbed(model: testModelId, now: now, limit: 4)).last.thumb, 'https://ehgt.org/8.webp');
      expect(await dueFavorites(limit: 2), [5, 9]);
      await embed([9]);
      expect(await dueFavorites(), [5, 7, 8]);
    });

    test('candidates that are ranked, by score or shuffled', () async {
      await candidates({for (int gid = 1; gid <= 40; gid++) gid: gid % 7 + gid / 100, 50: null, 51: 9, 52: 9, 53: 9});
      await candidates({60: 9}, thumb: '');
      await dao.setCandidateState(51, RecCandidateState.dismissed);
      await dao.setCandidateState(52, RecCandidateState.favorited);
      await dao.upsertFavorites([const RecFavorite(gid: 53, token: 't', seq: 0)]);

      expect(await dueCandidates(limit: 3), [34, 27, 20]);
      List<int> shuffled = await dueCandidates(shuffled: true);
      expect(shuffled.toSet(), {for (int gid = 1; gid <= 40; gid++) gid});
      expect(shuffled, isNot(shuffled.toList()..sort()));
      expect(shuffled, isNot(await dueCandidates()));

      /// Doesn't change with what is embedded
      await embed(shuffled.take(5));
      expect(await dueCandidates(shuffled: true), shuffled.skip(5));
    });

    test('a failure counts for 7 days, unless its time is in the future', () async {
      await favorites([1]);
      await dao.putCoverFailure(1, model: testModelId, failedAt: now, now: now);
      expect(await dueFavorites(), isEmpty);
      expect(await dueFavorites(at: now + 7 * day - 1), isEmpty);
      expect(await dueFavorites(at: now + 7 * day), [1]);
      expect(await dueFavorites(at: now - 1), [1]);

      expect((await dao.listFavoritesToEmbed(model: testModelId, now: now + 7 * day, limit: 1)).single.hasFailed, isTrue);
      expect((await dao.listFavoritesToEmbed(model: 'other', now: now, limit: 1)).single.hasFailed, isFalse);
      await candidates({2: 1, 3: 1});
      await dao.putCoverFailure(2, model: testModelId, failedAt: now - 8 * day, now: now);
      expect((await dao.listCandidatesToEmbed(model: testModelId, now: now, limit: 9)).map((task) => (task.gid, task.hasFailed)), [(3, false), (2, true)]);
      expect(await dao.countEmbeddedFavorites(model: testModelId), 0);
    });

    test('rows of another model count as missing and are replaced', () async {
      await favorites([1]);
      await candidates({2: 1, 3: 1});
      await embed([1, 2], model: 'old');
      await dao.putCoverFailure(3, model: 'old', failedAt: now, now: now);
      await dao.updateCoverScores({2: 5}, headVersion: 1);
      expect([await dueFavorites(), await dueCandidates()], [[1], [3, 2]]);
      expect(await dao.coverScores(model: testModelId, headVersion: 1), isEmpty);

      await embed([1, 2]);
      expect([await dueFavorites(model: 'old'), await dueCandidates(model: 'old')], [[1], [2]]);
      expect(await dao.countEmbeddedFavorites(model: 'old'), 0);
      expect((await dao.listCoversToScore(model: testModelId, headVersion: 1, limit: 9)).map((cover) => cover.gid), [2]);
    });
  });

  test('only the newest 600 favorites are wanted, older ones keep what they have', () async {
    List<int> gids = [for (int gid = 2000; gid > 1380; gid--) gid];
    await favorites(gids);
    expect(await dueFavorites(limit: 1000), gids.take(600));
    await embed([1381, 1382, 1990]);
    expect(await dao.countEmbeddedNewestFavorites(model: testModelId), 1);
    expect(await dao.countEmbeddedFavorites(model: testModelId), 3);
    expect(await dueFavorites(limit: 1000), hasLength(599));

    /// A new one is wanted, which pushes another one out
    await dao.prependFavorites([const RecFavorite(gid: 3000, token: 't', seq: 0)]);
    await dao.upsertGalleries([buildRecGallery(3000, thumb: 't')]);
    List<int> due = await dueFavorites(limit: 1000);
    expect([due.first, due.last, due.length], [3000, 1402, 599]);
  });

  test('other versions of a favorite are no negatives', () async {
    RecGallery version(int gid, int? rootGid) => RecGallery(item: buildItem(gid, rootGid: rootGid), thumb: 't', fetchedAt: 100);

    /// 1 is the first of its versions, 2 came after 10
    await dao.upsertFavorites([const RecFavorite(gid: 1, token: 't', seq: 0), const RecFavorite(gid: 2, token: 't', seq: 1)]);
    await dao.upsertGalleries([version(1, null), version(2, 10)]);
    await dao.insertCandidates([version(10, null), version(11, 10), version(12, 1), version(13, 99), version(14, null)], source: 'feed', now: 0);
    for (int gid in [1, 2, 10, 11, 12, 13, 14]) {
      await embed([gid], values: [gid, 0, 0]);
    }
    expect(await dao.countEmbeddedNegatives(model: testModelId), 2);
    var data = await dao.loadCoverTrainingInput(model: testModelId, dimension: 3, scale: 254);
    expect([data.input.nPos, data.input.nNeg, data.embeddedNegatives], [2, 2, 2]);
    expect([for (int i = 0; i < 12; i += 3) data.input.embeddings[i]], [1, 2, 13, 14]);

    /// Exactly the ones the tag trainer leaves out
    TrainingInput tagInput = TrainingInput(
      favorites: [TrainingFavorite(item: version(1, null).item, favedAt: null, rank: 0), TrainingFavorite(item: version(2, 10).item, favedAt: null, rank: 1)],
      favoriteGids: const [1, 2],
      observedNegatives: [for (int gid in [10, 11, 12, 13, 14]) (await dao.getGallery(gid))!.item],
      dismissed: const [],
      backgroundGz: Uint8List(0),
      now: 0,
    );
    expect(assembleSamples(tagInput, const []).where((sample) => sample.label == 0).map((sample) => sample.item.gid), [13, 14]);
  });

  test('counts', () async {
    await favorites([1, 2]);
    await candidates({2: 1, 3: 1, 4: 1, 5: 1});
    await dao.setCandidateState(4, RecCandidateState.dismissed);
    await dao.setCandidateState(2, RecCandidateState.favorited);
    await embed([1, 2, 3, 4]);
    expect(await dao.countEmbeddedFavorites(model: testModelId), 2);
    expect(await dao.countEmbeddedCandidates(model: testModelId), 1);
    expect(await dao.countEmbeddedNegatives(model: testModelId), 2);
  });

  test('scores belong to a head', () async {
    await candidates({1: 1, 2: 1, 3: 1});
    await dao.setCandidateState(3, RecCandidateState.dismissed);
    await embed([1, 2, 3], values: [3, -4, 5]);
    var due = await dao.listCoversToScore(model: testModelId, headVersion: 1, limit: 9);
    expect(due.map((cover) => cover.gid), [2, 1]);
    expect(due.first.embedding, [3, -4, 5]);
    expect(await dao.listCoversToScore(model: testModelId, headVersion: 1, limit: 1), hasLength(1));

    await dao.updateCoverScores({1: 0.25, 2: -1}, headVersion: 1);
    expect(await dao.listCoversToScore(model: testModelId, headVersion: 1, limit: 9), isEmpty);
    expect(await dao.coverScores(model: testModelId, headVersion: 1), {1: 0.25, 2: -1.0});
    expect(await dao.coverScores(model: testModelId, headVersion: 2), isEmpty);
    expect(await dao.listCoversToScore(model: testModelId, headVersion: 2, limit: 9), hasLength(2));
  });

  group('training input', () {
    Future<({RecCoverTrainingInput input, int embeddedPositives, int embeddedNegatives})> load({int maxPositives = 800, int maxNegatives = 2400}) =>
        dao.loadCoverTrainingInput(model: testModelId, dimension: 3, scale: 254, maxPositives: maxPositives, maxNegatives: maxNegatives);

    test('newest favorites, then others in any state', () async {
      await favorites([5, 9, 7]);
      await candidates({9: 1, 20: 1, 21: 1, 22: 1});
      await dao.setCandidateState(21, RecCandidateState.dismissed);
      for (int gid in [5, 7, 9, 20, 21]) {
        await embed([gid], values: [gid, 0, -gid]);
      }
      var data = await load(maxPositives: 2);
      expect([data.input.nPos, data.input.nNeg, data.embeddedPositives, data.embeddedNegatives], [2, 2, 3, 2]);
      expect(data.input.embeddings, [5, 0, -5, 9, 0, -9, 20, 0, -20, 21, 0, -21]);
    });

    test('the choice of the others is random, but always the same', () async {
      await candidates({for (int gid = 1; gid <= 100; gid++) gid: 1});
      for (int gid = 1; gid <= 100; gid++) {
        await embed([gid], values: [gid, 0, 0]);
      }
      List<int> gids(RecCoverTrainingInput input) => [for (int i = 0; i < input.embeddings.length; i += 3) input.embeddings[i]];
      var data = await load(maxNegatives: 40);
      List<int> chosen = gids(data.input);
      expect([chosen.length, chosen.toSet().length, data.embeddedNegatives], [40, 40, 100]);
      expect(chosen, chosen.toList()..sort());
      expect([chosen.first < 20, chosen.last > 80], [true, true]);
      expect(gids((await load(maxNegatives: 40)).input), chosen);
    });

    test('an embedding of another length is an error', () async {
      await favorites([1]);
      await embed([1], values: [1]);
      await expectLater(load(), throwsStateError);
    });
  });

  test('the head is replaced and versioned', () async {
    Future<RecCoverHead?> load({String model = testModelId, int dimension = 2}) => dao.loadCoverHead(model: model, dimension: dimension);
    RecCoverTrainingOutput output(double w) => RecCoverTrainingOutput(
          mean: Float64List.fromList([0.1, -0.2]),
          inverseStd: Float64List.fromList([1 / 3, 7]),
          weights: Float64List.fromList([w, 1e-300]),
          nPos: 3,
          nNeg: 4,
          durationMs: 5,
        );
    Future<RecCoverHead> save(double w) =>
        dao.saveCoverHead(output(w), model: testModelId, trainedAt: 50, embeddedPositives: 30, embeddedNegatives: 40);

    expect(await load(), isNull);
    await save(1);
    RecCoverHead saved = await save(2);
    RecCoverHead loaded = (await load())!;
    for (RecCoverHead head in [saved, loaded]) {
      expect(head.meta.toJson(), {
        'version': 2, 'model': testModelId, 'trainedAt': 50, 'nPos': 3, 'nNeg': 4, 'embeddedPositives': 30, 'embeddedNegatives': 40, 'durationMs': 5, //
      });
      expect([head.mean, head.inverseStd, head.weights], [[0.1, -0.2], [1 / 3, 7], [2, 1e-300]]);
    }
    expect(await load(model: 'other'), isNull);
    expect(await dao.loadCoverHeadMeta(model: 'other'), isNull);
    expect(await load(dimension: 3), isNull);
    await dao.setKv(RecKvKeys.coverHeadVectors, '?');
    expect(await load(), isNull);
  });

  test('pruning also deletes covers nothing refers to', () async {
    await favorites([1]);
    await candidates({1: 1, 2: 1, 3: 1, 4: 1});
    await dao.setCandidateState(3, RecCandidateState.dismissed);
    await embed([1, 2, 3, 4, 99]);
    await dao.insertCandidates([buildRecGallery(5, thumb: 't')], source: 'feed', now: 50);
    await embed([5]);
    expect(await dao.pruneCandidates(firstSeenBefore: 20), 2);
    Future<List<int>> left() async => (await dao.db.customSelect('SELECT gid FROM rec_cover ORDER BY gid').get()).map((row) => row.read<int>('gid')).toList();
    expect(await left(), [1, 3, 5]);
    await dao.clearAll();
    expect(await left(), isEmpty);
  });

  test('a database of version 1 gets the new table and keeps its data', () async {
    Directory dir = Directory.systemTemp.createTempSync('jhentai_rec_cover_test_');
    addTearDown(() => dir.deleteSync(recursive: true));
    File file = File(p.join(dir.path, 'rec.sqlite'));
    RecDao old = RecDao(RecDatabase(NativeDatabase(file)));
    await old.setKv('a', '1');
    await old.db.customStatement('DROP TABLE rec_cover');
    await old.db.customStatement('PRAGMA user_version = 1');
    await old.close();

    RecDao upgraded = RecDao(RecDatabase(NativeDatabase(file)));
    expect(await upgraded.getKv('a'), '1');
    expect(await upgraded.countEmbeddedFavorites(model: testModelId), 0);
    expect((await upgraded.db.customSelect('PRAGMA user_version').getSingle()).read<int>('user_version'), 2);
    await upgraded.close();
  });
}
