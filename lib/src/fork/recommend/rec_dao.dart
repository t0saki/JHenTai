import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';

/// Opened by the first query
RecDao recDao = RecDao(RecDatabase(openRecDatabase()));

typedef RecGidToken = ({int gid, String token});

typedef RecHHDownload = ({int gid, int ts, String resolution});

/// A row of rec_favorite
class RecFavorite {
  final int gid;
  final String token;
  final int? favcat;
  final int? favedAt;

  /// Position in the favorites listing, lower = newer. Only the order matters: values may be negative or have gaps.
  final int seq;

  const RecFavorite({required this.gid, required this.token, this.favcat, this.favedAt, required this.seq});
}

enum RecCandidateState {
  fresh(0),
  dismissed(1),
  opened(2),
  favorited(3);

  /// Persisted
  final int code;

  const RecCandidateState(this.code);

  static RecCandidateState fromCode(int code) => values.firstWhere((state) => state.code == code);
}

/// A row of rec_candidate
class RecCandidate {
  static const String feedSource = 'feed';

  static String creatorSource(String tag) => 'creator:$tag';

  final int gid;
  final String source;
  final int firstSeen;
  final RecCandidateState state;
  final double? score;
  final int? scoredModel;

  const RecCandidate({
    required this.gid,
    required this.source,
    required this.firstSeen,
    this.state = RecCandidateState.fresh,
    this.score,
    this.scoredModel,
  });
}

/// All SQL of the recommender
class RecDao {
  final RecDatabase db;

  RecDao(this.db);

  /// SQLite allows 999 variables per statement in old builds
  static const int _maxVariables = 500;

  static const String _hasMetadata = "(g.fetched_at <> ${RecGallery.provisional} AND g.category <> '')";

  /// Takes the time before which an unavailable gallery was last asked for
  static const String _needsMetadata = "(g.fetched_at = ${RecGallery.provisional} OR (g.category = '' AND g.fetched_at < ?))";

  static final String _galleryColumns = RecGallery.columns.map((column) => 'g.$column').join(', ');

  static final String _insertGallery =
      'INSERT INTO rec_gallery (${RecGallery.columns.join(', ')}) VALUES (${List.filled(RecGallery.columns.length, '?').join(', ')})';

  /// Several calls as one atomic write, eg: a page of favorites and the cursor that follows it
  Future<T> transaction<T>(Future<T> Function() action) => db.transaction(action);

  Future<void> close() => db.close();

  // ---------------------------------------------------------------- rec_gallery

  /// Stores gdata answers. A cover known from a list page is kept when the new row has none.
  Future<void> upsertGalleries(List<RecGallery> galleries) {
    String updates = [
      for (String column in RecGallery.columns)
        if (column != 'gid' && column != 'thumb') '$column = excluded.$column',
      "thumb = CASE WHEN excluded.thumb = '' THEN thumb ELSE excluded.thumb END",
    ].join(', ');
    return _batch('$_insertGallery ON CONFLICT (gid) DO UPDATE SET $updates', galleries.map((g) => g.toRow()));
  }

  /// Records that gdata has no data of these galleries, so that [listMissingMetadata] doesn't return them before
  /// [RecConstants.metadataRetrySeconds] have passed, or [RecConstants.metadataFirstRetrySeconds] the first time: their fetched_at is then set
  /// back accordingly. Known metadata is never overwritten.
  Future<void> markMetadataUnavailable(List<RecGidToken> galleries, {required int now}) {
    return _batch(
      '''
      INSERT INTO rec_gallery (gid, token, title, category, posted, fetched_at) VALUES (?, ?, '', '', 0, ?)
      ON CONFLICT (gid) DO UPDATE SET category = '', tags = '',
        fetched_at = CASE WHEN fetched_at = ${RecGallery.provisional} THEN excluded.fetched_at ELSE ? END
      WHERE fetched_at = ${RecGallery.provisional} OR category = ''
      ''',
      galleries.map((g) => [g.gid, g.token, now - RecConstants.metadataRetrySeconds + RecConstants.metadataFirstRetrySeconds, now]),
    );
  }

  Future<RecGallery?> getGallery(int gid) async => (await getGalleries([gid])).firstOrNull;

  /// In the order of [gids], unknown ones are left out
  Future<List<RecGallery>> getGalleries(List<int> gids) async {
    Map<int, RecGallery> result = {};
    for (List<int> chunk in gids.slices(_maxVariables)) {
      for (Map<String, Object?> row in await _select('SELECT $_galleryColumns FROM rec_gallery g WHERE g.gid IN (${_marks(chunk)})', chunk)) {
        RecGallery gallery = RecGallery.fromRow(row);
        result[gallery.gid] = gallery;
      }
    }
    return [
      for (int gid in gids)
        if (result[gid] != null) result[gid]!,
    ];
  }

  Future<void> deleteGalleries(Iterable<int> gids) => _batch('DELETE FROM rec_gallery WHERE gid = ?', gids.map((gid) => [gid]));

  static const String _missingMetadata = '''
    SELECT c.gid AS gid, g.token AS token, 0 AS kind, -c.gid AS position
    FROM rec_candidate c JOIN rec_gallery g ON g.gid = c.gid
    WHERE $_needsMetadata AND NOT EXISTS (SELECT 1 FROM rec_favorite f WHERE f.gid = c.gid)
    UNION ALL
    SELECT f.gid, f.token, 1, f.seq
    FROM rec_favorite f LEFT JOIN rec_gallery g ON g.gid = f.gid
    WHERE g.gid IS NULL OR $_needsMetadata
  ''';

  /// Favorites and candidates gdata has to be asked for: candidates first, then favorites, newest first.
  ///
  /// Every returned gid has to be answered with [upsertGalleries] or [markMetadataUnavailable], otherwise it's returned again forever.
  Future<List<RecGidToken>> listMissingMetadata({required int now, required int limit}) async {
    int retryBefore = now - RecConstants.metadataRetrySeconds;
    List<Map<String, Object?>> rows = await _select(
      'SELECT gid, token FROM ($_missingMetadata) ORDER BY kind, position LIMIT ?',
      [retryBefore, retryBefore, limit],
    );
    return [for (Map<String, Object?> row in rows) (gid: row['gid'] as int, token: row['token'] as String)];
  }

  Future<int> countMissingMetadata({required int now}) {
    int retryBefore = now - RecConstants.metadataRetrySeconds;
    return _count('SELECT COUNT(*) AS n FROM ($_missingMetadata)', [retryBefore, retryBefore]);
  }

  // ---------------------------------------------------------------- rec_favorite

  /// A null favcat or favorited time doesn't erase a known one
  Future<void> upsertFavorites(List<RecFavorite> favorites) {
    return _batch(
      '''
      INSERT INTO rec_favorite (gid, token, favcat, faved_at, seq) VALUES (?, ?, ?, ?, ?)
      ON CONFLICT (gid) DO UPDATE SET token = excluded.token, favcat = COALESCE(excluded.favcat, favcat),
        faved_at = COALESCE(excluded.faved_at, faved_at), seq = excluded.seq
      ''',
      favorites.map((f) => [f.gid, f.token, f.favcat, f.favedAt, f.seq]),
    );
  }

  /// Puts [favorites] (newest first, their seq is ignored) in front of all others
  Future<void> prependFavorites(List<RecFavorite> favorites) {
    return db.transaction(() async {
      int? first = (await _select('SELECT MIN(seq) AS seq FROM rec_favorite')).single['seq'] as int?;

      /// Below 0 even during a full walk, see [beginFavoriteWalk]
      int start = math.min(first ?? 0, 0) - favorites.length;
      await upsertFavorites([
        for (int i = 0; i < favorites.length; i++)
          RecFavorite(
            gid: favorites[i].gid,
            token: favorites[i].token,
            favcat: favorites[i].favcat,
            favedAt: favorites[i].favedAt,
            seq: start + i,
          ),
      ]);
    });
  }

  Future<RecFavorite?> getFavorite(int gid) async {
    List<Map<String, Object?>> rows = await _select('SELECT * FROM rec_favorite WHERE gid = ?', [gid]);
    return rows.isEmpty ? null : _favoriteFromRow(rows.single);
  }

  /// Newest first
  Future<List<RecFavorite>> listFavorites({required int limit, int offset = 0}) async {
    return (await _select('SELECT * FROM rec_favorite ORDER BY seq, gid DESC LIMIT ? OFFSET ?', [limit, offset])).map(_favoriteFromRow).toList();
  }

  Future<Set<int>> allFavoriteGids() async => {for (Map<String, Object?> row in await _select('SELECT gid FROM rec_favorite')) row['gid'] as int};

  /// The ones among [gids] that are favorites
  Future<Set<int>> knownFavoriteGids(Iterable<int> gids) async {
    return {
      for (List<int> chunk in gids.toList().slices(_maxVariables))
        for (Map<String, Object?> row in await _select('SELECT gid FROM rec_favorite WHERE gid IN (${_marks(chunk)})', chunk)) row['gid'] as int,
    };
  }

  Future<int> countFavorites() => _count('SELECT COUNT(*) AS n FROM rec_favorite');

  /// The number of positives a training would have, compare it to [RecConstants.minPositives]
  Future<int> countTrainableFavorites() =>
      _count('SELECT COUNT(*) AS n FROM rec_favorite f JOIN rec_gallery g ON g.gid = f.gid WHERE $_hasMetadata');

  Future<void> deleteFavorites(Iterable<int> gids) => _batch('DELETE FROM rec_favorite WHERE gid = ?', gids.map((gid) => [gid]));

  /// Returns the number of deleted rows
  Future<int> deleteFavoritesNotIn(Set<int> gids) {
    return db.transaction(() async {
      Set<int> gone = (await allFavoriteGids()).difference(gids);
      await deleteFavorites(gone);
      return gone.length;
    });
  }

  /// Larger than any position a walk assigns
  static const int _unseenSeq = 1000000000;

  /// Starts a full walk through the favorites pages by moving every row behind [_unseenSeq], keeping the order. The walk then calls
  /// [upsertFavorites] with seq 0, 1, 2..., which takes the rows it sees out of there. Which rows were seen thereby survives an app restart:
  /// call this once per walk, not when resuming one.
  Future<void> beginFavoriteWalk() {
    return db.transaction(() async {
      int? first = (await _select('SELECT MIN(seq) AS seq FROM rec_favorite')).single['seq'] as int?;
      if (first != null) {
        await _update('UPDATE rec_favorite SET seq = seq - ? + ?', [first, _unseenSeq]);
      }
    });
  }

  /// Deletes the favorites the completed walk didn't see. Returns their number.
  Future<int> finishFavoriteWalk() => _update('DELETE FROM rec_favorite WHERE seq >= ?', [_unseenSeq]);

  // ---------------------------------------------------------------- rec_candidate

  /// Stores unseen galleries of a list page as candidates, together with the provisional rows gdata needs the tokens of.
  /// Favorites and known candidates are skipped. Returns the number of new candidates.
  Future<int> insertCandidates(List<RecGallery> galleries, {required String source, required int now}) {
    return db.transaction(() async {
      int before = await countCandidates();
      await _batch('$_insertGallery ON CONFLICT (gid) DO NOTHING', galleries.map((g) => g.toRow()));
      await _batch(
        '''
        INSERT INTO rec_candidate (gid, source, first_seen, state) SELECT ?1, ?2, ?3, ${RecCandidateState.fresh.code}
        WHERE NOT EXISTS (SELECT 1 FROM rec_favorite WHERE gid = ?1) AND NOT EXISTS (SELECT 1 FROM rec_candidate WHERE gid = ?1)
        ''',
        galleries.map((g) => [g.gid, source, now]),
      );
      return await countCandidates() - before;
    });
  }

  Future<RecCandidate?> getCandidate(int gid) async {
    List<Map<String, Object?>> rows = await _select('SELECT * FROM rec_candidate WHERE gid = ?', [gid]);
    return rows.isEmpty ? null : _candidateFromRow(rows.single);
  }

  /// [onlyFrom]: leave candidates in other states alone, eg: opening a card must not revive a dismissed one. Returns whether a row changed.
  Future<bool> setCandidateState(int gid, RecCandidateState state, {Set<RecCandidateState>? onlyFrom}) async {
    String condition = onlyFrom == null ? '' : 'AND state IN (${_codes(onlyFrom)})';
    return await _update('UPDATE rec_candidate SET state = ? WHERE gid = ? $condition', [state.code, gid]) > 0;
  }

  /// Marks every candidate that is a favorite by now, wherever it was favorited. Returns the number of changed rows.
  Future<int> markFavoritedCandidates() {
    return _update(
      'UPDATE rec_candidate SET state = ?1 WHERE state <> ?1 AND gid IN (SELECT gid FROM rec_favorite)',
      [RecCandidateState.favorited.code],
    );
  }

  /// All states by default
  Future<int> countCandidates([Set<RecCandidateState>? states]) =>
      _count('SELECT COUNT(*) AS n FROM rec_candidate ${states == null ? '' : 'WHERE state IN (${_codes(states)})'}');

  static final String _visibleStates = _codes({RecCandidateState.fresh, RecCandidateState.opened});

  /// Candidates with metadata whose score is missing or comes from another model. Empty once all got a score by [updateScores].
  Future<List<RecItem>> listCandidatesToScore({required int modelVersion, required int limit}) async {
    List<Map<String, Object?>> rows = await _select(
      '''
      SELECT $_galleryColumns FROM rec_candidate c JOIN rec_gallery g ON g.gid = c.gid
      WHERE c.state IN ($_visibleStates) AND c.scored_model IS NOT ? AND $_hasMetadata ORDER BY c.gid DESC LIMIT ?
      ''',
      [modelVersion, limit],
    );
    return [for (Map<String, Object?> row in rows) RecGallery.fromRow(row).item];
  }

  Future<void> updateScores(Map<int, double> scores, {required int modelVersion}) {
    return _batch(
      'UPDATE rec_candidate SET score = ?, scored_model = ? WHERE gid = ?',
      scores.entries.map((entry) => [entry.value, modelVersion, entry.key]),
    );
  }

  static final String _ranked = '''
    FROM rec_candidate c JOIN rec_gallery g ON g.gid = c.gid
    WHERE c.state IN ($_visibleStates) AND c.score IS NOT NULL ORDER BY c.score DESC, c.gid DESC
  ''';

  /// The visible candidates by raw score. For the displayed order apply [displayScore] to [listRankedKeys].
  Future<List<({RecGallery gallery, RecCandidate candidate})>> listRanked({required int limit, int offset = 0}) async {
    List<Map<String, Object?>> rows = await _select(
      'SELECT $_galleryColumns, c.source, c.first_seen, c.state, c.score, c.scored_model $_ranked LIMIT ? OFFSET ?',
      [limit, offset],
    );
    return [for (Map<String, Object?> row in rows) (gallery: RecGallery.fromRow(row), candidate: _candidateFromRow(row))];
  }

  /// Just enough of every visible candidate to order them all, load the rows of a page by [getGalleries]
  Future<List<({int gid, double score, int posted})>> listRankedKeys() async {
    return [
      for (Map<String, Object?> row in await _select('SELECT c.gid, c.score, g.posted $_ranked'))
        (gid: row['gid'] as int, score: (row['score'] as num).toDouble(), posted: row['posted'] as int),
    ];
  }

  /// Dismissed ones stay: they must not come back as new ones, and remain negatives. Returns the number of deleted candidates.
  Future<int> pruneCandidates({required int firstSeenBefore}) =>
      _deleteCandidates('first_seen < ? AND state <> ?', [firstSeenBefore, RecCandidateState.dismissed.code]);

  /// Returns the number of deleted candidates
  Future<int> deleteCandidatesInState(RecCandidateState state) => _deleteCandidates('state = ?', [state.code]);

  /// Also deletes the galleries nothing refers to any more
  Future<int> _deleteCandidates(String condition, List<Object?> args) {
    return db.transaction(() async {
      int count = await _update('DELETE FROM rec_candidate WHERE $condition', args);
      await _update('''
        DELETE FROM rec_gallery WHERE NOT EXISTS (SELECT 1 FROM rec_favorite f WHERE f.gid = rec_gallery.gid)
          AND NOT EXISTS (SELECT 1 FROM rec_candidate c WHERE c.gid = rec_gallery.gid)
      ''');
      return count;
    });
  }

  // ---------------------------------------------------------------- model

  /// The one deliberately unbounded read: everything [trainModel] needs
  Future<TrainingInput> loadTrainingInput({required Uint8List backgroundGz, required int now}) {
    return db.transaction(() async {
      List<Map<String, Object?>> favorites = await _select('''
        SELECT $_galleryColumns, f.faved_at, f.position
        FROM (SELECT gid, faved_at, ROW_NUMBER() OVER (ORDER BY seq, gid DESC) - 1 AS position FROM rec_favorite) f
        JOIN rec_gallery g ON g.gid = f.gid WHERE $_hasMetadata
      ''');

      Future<List<RecItem>> candidates(String condition, List<Object?> args) async {
        List<Map<String, Object?>> rows = await _select(
          'SELECT $_galleryColumns FROM rec_candidate c JOIN rec_gallery g ON g.gid = c.gid WHERE $condition AND $_hasMetadata',
          args,
        );
        return [for (Map<String, Object?> row in rows) RecGallery.fromRow(row).item];
      }

      return TrainingInput(
        favorites: [
          for (Map<String, Object?> row in favorites)
            TrainingFavorite(item: RecGallery.fromRow(row).item, favedAt: row['faved_at'] as int?, rank: row['position'] as int),
        ],
        favoriteGids: (await allFavoriteGids()).toList(),
        observedNegatives: await candidates('c.state IN ($_visibleStates) AND c.first_seen < ?', [now - RecConstants.observedNegativeAgeSeconds]),
        dismissed: await candidates('c.state = ?', [RecCandidateState.dismissed.code]),
        backgroundGz: backgroundGz,
        now: now,
      );
    });
  }

  /// The bias is stored as the feature ''
  static const String _biasFeature = '';

  /// Replaces the model as a whole and gives it the next version, which makes every candidate due for scoring
  Future<RecModel> saveModel(TrainingOutput output, {required int trainedAt}) {
    return db.transaction(() async {
      RecModelMeta meta = RecModelMeta(
        version: await modelVersion() + 1,
        trainedAt: trainedAt,
        nPos: output.nPos,
        nNeg: output.nNeg,
        nFeatures: output.nFeatures,
        durationMs: output.durationMs,
      );
      await _update('DELETE FROM rec_weight');
      await _batch('INSERT INTO rec_weight (feature, weight) VALUES (?, ?)', [
        [_biasFeature, output.bias],
        for (MapEntry<String, double> entry in output.weights.entries) [entry.key, entry.value],
      ]);
      await setKvInt(RecKvKeys.modelVersion, meta.version);
      await setKvJson(RecKvKeys.modelMeta, meta.toJson());
      return RecModel(meta: meta, weights: output.weights, bias: output.bias);
    });
  }

  /// Null when nothing was trained yet
  Future<RecModel?> loadModel() {
    return db.transaction(() async {
      RecModelMeta? meta = await loadModelMeta();
      if (meta == null) {
        return null;
      }
      Map<String, double> weights = {
        for (Map<String, Object?> row in await _select('SELECT feature, weight FROM rec_weight'))
          row['feature'] as String: (row['weight'] as num).toDouble(),
      };
      double? bias = weights.remove(_biasFeature);
      return bias == null ? null : RecModel(meta: meta, weights: weights, bias: bias);
    });
  }

  /// Of the current model, without its weights. Null when nothing was trained yet.
  Future<RecModelMeta?> loadModelMeta() async {
    Map<String, dynamic>? meta = await getKvJson(RecKvKeys.modelMeta);
    return meta == null ? null : RecModelMeta.fromJson(meta);
  }

  /// 0 before the first training
  Future<int> modelVersion() async => await getKvInt(RecKvKeys.modelVersion) ?? 0;

  // ---------------------------------------------------------------- rec_kv

  Future<String?> getKv(String key) async => (await _select('SELECT v FROM rec_kv WHERE k = ?', [key])).firstOrNull?['v'] as String?;

  Future<void> setKv(String key, String value) =>
      _update('INSERT INTO rec_kv (k, v) VALUES (?, ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v', [key, value]);

  Future<void> deleteKv(String key) => _update('DELETE FROM rec_kv WHERE k = ?', [key]);

  /// Null when missing or not a number
  Future<int?> getKvInt(String key) async => int.tryParse(await getKv(key) ?? '');

  Future<void> setKvInt(String key, int value) => setKv(key, value.toString());

  /// Null when missing or not a JSON object: a damaged value must not block the recommender for good
  Future<Map<String, dynamic>?> getKvJson(String key) async {
    String? value = await getKv(key);
    if (value == null) {
      return null;
    }
    try {
      dynamic json = jsonDecode(value);
      return json is Map<String, dynamic> ? json : null;
    } on FormatException {
      return null;
    }
  }

  Future<void> setKvJson(String key, Map<String, dynamic> value) => setKv(key, jsonEncode(value));

  // ---------------------------------------------------------------- rec_hh

  Future<void> putHHDownload(RecHHDownload download) {
    return _update(
      'INSERT INTO rec_hh (gid, ts, resolution) VALUES (?, ?, ?) ON CONFLICT (gid) DO UPDATE SET ts = excluded.ts, resolution = excluded.resolution',
      [download.gid, download.ts, download.resolution],
    );
  }

  Future<RecHHDownload?> getHHDownload(int gid) async {
    List<Map<String, Object?>> rows = await _select('SELECT * FROM rec_hh WHERE gid = ?', [gid]);
    return rows.isEmpty ? null : (gid: gid, ts: rows.single['ts'] as int, resolution: rows.single['resolution'] as String);
  }

  // ----------------------------------------------------------------

  /// Drops all rows of all tables, except a running cooldown: starting over must not hit a site that just complained
  Future<void> clearAll() {
    return db.transaction(() async {
      for (String table in ['rec_gallery', 'rec_favorite', 'rec_candidate', 'rec_weight', 'rec_hh']) {
        await _update('DELETE FROM $table');
      }
      await _update('DELETE FROM rec_kv WHERE k <> ?', [RecKvKeys.cooldownUntil]);
    });
  }

  Future<List<Map<String, Object?>>> _select(String sql, [List<Object?> args = const []]) async {
    return (await db.customSelect(sql, variables: _variables(args)).get()).map((row) => row.data).toList();
  }

  Future<int> _count(String sql, [List<Object?> args = const []]) async => (await _select(sql, args)).single['n'] as int;

  /// Returns the number of affected rows
  Future<int> _update(String sql, [List<Object?> args = const []]) => db.customUpdate(sql, variables: _variables(args));

  /// One transaction for all [rows]
  Future<void> _batch(String sql, Iterable<List<Object?>> rows) {
    return db.batch((batch) {
      for (List<Object?> row in rows) {
        batch.customStatement(sql, row);
      }
    });
  }

  static List<Variable> _variables(List<Object?> args) => [for (Object? arg in args) Variable(arg)];

  static String _marks(List<Object?> values) => List.filled(values.length, '?').join(', ');

  static String _codes(Set<RecCandidateState> states) => states.map((state) => state.code).join(', ');

  static RecFavorite _favoriteFromRow(Map<String, Object?> row) {
    return RecFavorite(
      gid: row['gid'] as int,
      token: row['token'] as String,
      favcat: row['favcat'] as int?,
      favedAt: row['faved_at'] as int?,
      seq: row['seq'] as int,
    );
  }

  static RecCandidate _candidateFromRow(Map<String, Object?> row) {
    return RecCandidate(
      gid: row['gid'] as int,
      source: row['source'] as String,
      firstSeen: row['first_seen'] as int,
      state: RecCandidateState.fromCode(row['state'] as int),
      score: (row['score'] as num?)?.toDouble(),
      scoredModel: row['scored_model'] as int?,
    );
  }
}
