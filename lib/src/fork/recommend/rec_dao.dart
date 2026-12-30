import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_trainer.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer_limits.dart';
import 'package:jhentai/src/service/log.dart';

/// Opened by the first query
RecDao recDao = RecDao(RecDatabase(openRecDatabase()));

typedef RecGidToken = ({int gid, String token});

/// A cover to embed. [hasFailed]: that was tried before, without success.
typedef RecCoverTask = ({int gid, String thumb, bool hasFailed});

/// What the order of the list needs to know about a candidate
typedef RecRankedKey = ({int gid, double score, int posted, int firstSeen, String source});

typedef RecHHDownload = ({int gid, int ts, String resolution});

typedef _Column = ({String name, String type, bool isNullable});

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

  static const String _creatorPrefix = 'creator:';

  static String creatorSource(String tag) => '$_creatorPrefix$tag';

  /// The tag [creatorSource] was called with, null for another source
  static String? creatorOf(String source) => source.startsWith(_creatorPrefix) ? source.substring(_creatorPrefix.length) : null;

  /// Whether a candidate was already old when it was found by looking for the works of its creator. One of the feed never is an old work,
  /// whatever its age.
  static bool isOldWork({required String source, required int posted, required int firstSeen}) =>
      source.startsWith(_creatorPrefix) && posted < firstSeen - RecConstants.oldWorkAgeSeconds;

  /// The same as [isOldWork] for the candidate c and its gallery g. GLOB because LIKE ignores the case.
  static const String _isOldWork = "(c.source GLOB '$_creatorPrefix*' AND g.posted < c.first_seen - ${RecConstants.oldWorkAgeSeconds})";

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
  Future<List<RecRankedKey>> listRankedKeys() async {
    return [
      for (Map<String, Object?> row in await _select('SELECT c.gid, c.score, g.posted, c.first_seen, c.source $_ranked'))
        (
          gid: row['gid'] as int,
          score: (row['score'] as num).toDouble(),
          posted: row['posted'] as int,
          firstSeen: row['first_seen'] as int,
          source: row['source'] as String,
        ),
    ];
  }

  /// Dismissed ones stay: they must not come back as new ones, and remain negatives. Returns the number of deleted candidates.
  Future<int> pruneCandidates({required int firstSeenBefore}) =>
      _deleteCandidates('first_seen < ? AND state <> ?', [firstSeenBefore, RecCandidateState.dismissed.code]);

  /// Returns the number of deleted candidates
  Future<int> deleteCandidatesInState(RecCandidateState state) => _deleteCandidates('state = ?', [state.code]);

  /// Also deletes the galleries and covers nothing refers to any more
  Future<int> _deleteCandidates(String condition, List<Object?> args) {
    return db.transaction(() async {
      int count = await _update('DELETE FROM rec_candidate WHERE $condition', args);
      await _update('''
        DELETE FROM rec_gallery WHERE NOT EXISTS (SELECT 1 FROM rec_favorite f WHERE f.gid = rec_gallery.gid)
          AND NOT EXISTS (SELECT 1 FROM rec_candidate c WHERE c.gid = rec_gallery.gid)
      ''');
      await _update('''
        DELETE FROM rec_cover WHERE NOT EXISTS (SELECT 1 FROM rec_favorite f WHERE f.gid = rec_cover.gid)
          AND NOT EXISTS (SELECT 1 FROM rec_candidate c WHERE c.gid = rec_cover.gid)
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

        /// Not the old works: most of them are never shown, and they are by the creators the user likes most, who would be pushed down
        observedNegatives: await candidates(
          'c.state IN ($_visibleStates) AND c.first_seen < ? AND NOT ${RecCandidate._isOldWork}',
          [now - RecConstants.observedNegativeAgeSeconds],
        ),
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

  // ---------------------------------------------------------------- rec_cover

  /// Of the model given as argument. All other rows count as missing.
  static const String _embedded = '(v.model = ? AND v.emb IS NOT NULL)';

  /// Whether the gallery g needs an embedding. Takes the model, and the times between which a failure still counts: one in the future was
  /// written with a wrong clock.
  static const String _needsCover = '''
    (g.thumb <> '' AND NOT EXISTS (
      SELECT 1 FROM rec_cover v WHERE v.gid = g.gid AND v.model = ? AND (v.emb IS NOT NULL OR (v.failed_at > ? AND v.failed_at <= ?))
    ))
  ''';

  /// Whether an earlier attempt for the gallery g failed. Takes the model.
  static const String _hasFailedCover = 'EXISTS (SELECT 1 FROM rec_cover v WHERE v.gid = g.gid AND v.model = ? AND v.emb IS NULL) AS has_failed';

  static List<Object?> _needsCoverArgs(String model, int now) => [model, now - RecConstants.coverRetrySeconds, now];

  static const String _isNoFavorite = 'NOT EXISTS (SELECT 1 FROM rec_favorite f WHERE f.gid = c.gid)';

  /// The favorites that should have an embedding
  static const String _newestFavorites = '(SELECT gid, seq FROM rec_favorite ORDER BY seq, gid DESC LIMIT ${RecConstants.coverFavoritesTarget})';

  /// Embedded candidates that are neither a favorite nor another version of one, the same rule as in [assembleSamples]. Takes the model.
  static const String _embeddedNegatives = '''
    FROM rec_cover v JOIN rec_candidate c ON c.gid = v.gid LEFT JOIN rec_gallery g ON g.gid = v.gid
    WHERE $_embedded AND v.gid NOT IN favorite_versions AND (g.root_gid IS NULL OR g.root_gid NOT IN favorite_versions)
  ''';

  static const String _withFavoriteVersions = '''
    WITH favorite_versions AS (
      SELECT gid FROM rec_favorite
      UNION SELECT g.root_gid FROM rec_favorite f JOIN rec_gallery g ON g.gid = f.gid WHERE g.root_gid IS NOT NULL
    )
  ''';

  /// Of the newest [RecConstants.coverFavoritesTarget] favorites, in the order of [listFavorites]
  Future<List<RecCoverTask>> listFavoritesToEmbed({required String model, required int now, required int limit}) async {
    return (await _select(
      '''
      SELECT f.gid, g.thumb, $_hasFailedCover FROM $_newestFavorites f JOIN rec_gallery g ON g.gid = f.gid
      WHERE $_needsCover ORDER BY f.seq, f.gid DESC LIMIT ?
      ''',
      [model, ..._needsCoverArgs(model, now), limit],
    ))
        .map(_coverTaskFromRow)
        .toList();
  }

  /// Candidates that are ranked, those with the highest score first. With [shuffled] in an order that has nothing to do with the score or the
  /// age, but is always the same.
  Future<List<RecCoverTask>> listCandidatesToEmbed({required String model, required int now, required int limit, bool shuffled = false}) async {
    /// Multiplying by an odd number and taking the lower 32 bits gives every gid another place
    String order = shuffled ? '(c.gid * 2654435761) % 4294967296' : 'c.score DESC, c.gid DESC';
    return (await _select(
      '''
      SELECT c.gid, g.thumb, $_hasFailedCover FROM rec_candidate c JOIN rec_gallery g ON g.gid = c.gid
      WHERE c.state IN ($_visibleStates) AND c.score IS NOT NULL AND $_isNoFavorite AND $_needsCover ORDER BY $order LIMIT ?
      ''',
      [model, ..._needsCoverArgs(model, now), limit],
    ))
        .map(_coverTaskFromRow)
        .toList();
  }

  /// [embedding] is a quantized one. Replaces whatever is known about the cover, so it is due for scoring.
  Future<void> putCover(int gid, {required String model, required Int8List embedding, required int now}) => _putCover(gid, model, embedding, null, now);

  /// [failedAt] is usually [now], the cover is tried again [RecConstants.coverRetrySeconds] after it
  Future<void> putCoverFailure(int gid, {required String model, required int failedAt, required int now}) => _putCover(gid, model, null, failedAt, now);

  Future<void> _putCover(int gid, String model, Int8List? embedding, int? failedAt, int now) {
    return _update(
      'INSERT OR REPLACE INTO rec_cover (gid, model, emb, failed_at, at) VALUES (?, ?, ?, ?, ?)',
      [gid, model, embedding == null ? null : Uint8List.sublistView(embedding), failedAt, now],
    );
  }

  /// Among those [listFavoritesToEmbed] cares about
  Future<int> countEmbeddedNewestFavorites({required String model}) =>
      _count('SELECT COUNT(*) AS n FROM rec_cover v JOIN $_newestFavorites f ON f.gid = v.gid WHERE $_embedded', [model]);

  /// All of them
  Future<int> countEmbeddedFavorites({required String model}) =>
      _count('SELECT COUNT(*) AS n FROM rec_cover v JOIN rec_favorite f ON f.gid = v.gid WHERE $_embedded', [model]);

  /// Those counted by [countCandidates] with the visible states
  Future<int> countEmbeddedCandidates({required String model}) =>
      _count('SELECT COUNT(*) AS n FROM rec_cover v JOIN rec_candidate c ON c.gid = v.gid WHERE c.state IN ($_visibleStates) AND $_embedded', [model]);

  /// Candidates in any state that are neither favorites nor other versions of one
  Future<int> countEmbeddedNegatives({required String model}) => _count('$_withFavoriteVersions SELECT COUNT(*) AS n $_embeddedNegatives', [model]);

  /// The newest favorites, and the same random choice of the others as long as these don't change. Also says how many there are in total.
  Future<({RecCoverTrainingInput input, int embeddedPositives, int embeddedNegatives})> loadCoverTrainingInput({
    required String model,
    required int dimension,
    required double scale,
    int maxPositives = RecConstants.coverMaxPositives,
    int maxNegatives = RecConstants.coverMaxNegatives,
  }) {
    return db.transaction(() async {
      Future<List<int>> gids(String sql) async => [for (Map<String, Object?> row in await _select(sql, [model])) row['gid'] as int];

      List<int> favorites = await gids('SELECT v.gid FROM rec_cover v JOIN rec_favorite f ON f.gid = v.gid WHERE $_embedded ORDER BY f.seq, f.gid DESC');
      List<int> others = await gids('$_withFavoriteVersions SELECT v.gid $_embeddedNegatives ORDER BY v.gid');
      List<int> positives = favorites.take(maxPositives).toList()..sort();
      List<int> negatives = [for (int index in shuffledOrder(others.length, RecConstants.seed).order.take(maxNegatives)) others[index]]..sort();

      List<int> samples = [...positives, ...negatives];
      Map<int, int> positions = {for (int i = 0; i < samples.length; i++) samples[i]: i};
      Int8List embeddings = Int8List(samples.length * dimension);
      for (List<int> chunk in samples.slices(_maxVariables)) {
        for (Map<String, Object?> row in await _select('SELECT gid, emb FROM rec_cover WHERE gid IN (${_marks(chunk)})', chunk)) {
          Int8List embedding = _embeddingFromRow(row);
          if (embedding.length != dimension) {
            throw StateError('The embedding of ${row['gid']} has ${embedding.length} dimensions');
          }
          embeddings.setAll(positions[row['gid']]! * dimension, embedding);
        }
      }
      return (
        input: RecCoverTrainingInput(
          dimension: dimension,
          scale: scale,
          embeddings: embeddings,
          nPos: positives.length,
          nNeg: negatives.length,
        ),
        embeddedPositives: favorites.length,
        embeddedNegatives: others.length,
      );
    });
  }

  /// Visible candidates whose cover has no score of this head. Empty once all got one by [updateCoverScores].
  Future<List<({int gid, Int8List embedding})>> listCoversToScore({required String model, required int headVersion, required int limit}) async {
    List<Map<String, Object?>> rows = await _select(
      '''
      SELECT v.gid, v.emb FROM rec_cover v JOIN rec_candidate c ON c.gid = v.gid
      WHERE c.state IN ($_visibleStates) AND $_embedded AND v.scored_head IS NOT ? ORDER BY v.gid DESC LIMIT ?
      ''',
      [model, headVersion, limit],
    );
    return [for (Map<String, Object?> row in rows) (gid: row['gid'] as int, embedding: _embeddingFromRow(row))];
  }

  Future<void> updateCoverScores(Map<int, double> scores, {required int headVersion}) {
    return _batch(
      'UPDATE rec_cover SET score = ?, scored_head = ? WHERE gid = ?',
      scores.entries.map((entry) => [entry.value, headVersion, entry.key]),
    );
  }

  /// By gid. Scores of other heads are left out, they can't be compared.
  Future<Map<int, double>> coverScores({required String model, required int headVersion}) async {
    return {
      for (Map<String, Object?> row in await _select(
        'SELECT v.gid, v.score FROM rec_cover v WHERE $_embedded AND v.scored_head = ? AND v.score IS NOT NULL',
        [model, headVersion],
      ))
        row['gid'] as int: (row['score'] as num).toDouble(),
    };
  }

  /// Replaces the head and gives it the next version, which makes every embedded candidate due for scoring
  Future<RecCoverHead> saveCoverHead(
    RecCoverTrainingOutput output, {
    required String model,
    required int trainedAt,
    required int embeddedPositives,
    required int embeddedNegatives,
  }) {
    return db.transaction(() async {
      RecCoverHeadMeta meta = RecCoverHeadMeta(
        version: (await getKvInt(RecKvKeys.coverHeadVersion) ?? 0) + 1,
        model: model,
        trainedAt: trainedAt,
        nPos: output.nPos,
        nNeg: output.nNeg,
        embeddedPositives: embeddedPositives,
        embeddedNegatives: embeddedNegatives,
        durationMs: output.durationMs,
      );
      Float64List vectors = Float64List.fromList([...output.mean, ...output.inverseStd, ...output.weights]);
      await setKvInt(RecKvKeys.coverHeadVersion, meta.version);
      await setKvJson(RecKvKeys.coverHeadMeta, meta.toJson());
      await setKv(RecKvKeys.coverHeadVectors, base64Encode(Uint8List.sublistView(vectors)));
      return RecCoverHead(meta: meta, mean: output.mean, inverseStd: output.inverseStd, weights: output.weights);
    });
  }

  /// Null when there is none for this model, or it is damaged
  Future<RecCoverHead?> loadCoverHead({required String model, required int dimension}) {
    return db.transaction(() async {
      RecCoverHeadMeta? meta = await loadCoverHeadMeta(model: model);
      String? encoded = await getKv(RecKvKeys.coverHeadVectors);
      if (meta == null || encoded == null) {
        return null;
      }
      Uint8List bytes;
      try {
        /// Copied to be aligned
        bytes = Uint8List.fromList(base64Decode(encoded));
      } on FormatException {
        return null;
      }
      if (bytes.length != 3 * dimension * Float64List.bytesPerElement) {
        return null;
      }
      Float64List part(int index) => bytes.buffer.asFloat64List(index * dimension * Float64List.bytesPerElement, dimension);
      return RecCoverHead(meta: meta, mean: part(0), inverseStd: part(1), weights: part(2));
    });
  }

  /// Without its vectors. Null when there is none for this model.
  Future<RecCoverHeadMeta?> loadCoverHeadMeta({required String model}) async {
    Map<String, dynamic>? json = await getKvJson(RecKvKeys.coverHeadMeta);
    return json == null || json['model'] != model ? null : RecCoverHeadMeta.fromJson(json);
  }

  static RecCoverTask _coverTaskFromRow(Map<String, Object?> row) =>
      (gid: row['gid'] as int, thumb: row['thumb'] as String, hasFailed: row['has_failed'] == 1);

  static Int8List _embeddingFromRow(Map<String, Object?> row) => Int8List.sublistView(row['emb'] as Uint8List);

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
      for (String table in RecDatabase.tables) {
        if (table != 'rec_kv') {
          await _update('DELETE FROM $table');
        }
      }
      await _update('DELETE FROM rec_kv WHERE k <> ?', [RecKvKeys.cooldownUntil]);
    });
  }

  // ---------------------------------------------------------------- export and import

  /// Writes a consistent copy of the whole database to [file], which must not exist yet. Not inside of a transaction.
  Future<void> copyTo(File file) => db.customStatement('VACUUM INTO ?', [file.path]);

  /// The number of embeddings of each cover model, the most frequent ones first
  Future<List<({String model, int count})>> countEmbeddingsByModel({int limit = 10}) async {
    List<Map<String, Object?>> rows = await _select(
      'SELECT model, COUNT(*) AS n FROM rec_cover WHERE emb IS NOT NULL GROUP BY model ORDER BY n DESC, model LIMIT ?',
      [limit],
    );
    return [for (Map<String, Object?> row in rows) (model: row['model'] as String, count: row['n'] as int)];
  }

  /// The columns of [table] as they are in this database
  Future<List<_Column>> _columnsOf(String table) async {
    return [
      for (Map<String, Object?> row in await _select('PRAGMA table_info($table)'))
        (name: row['name'] as String, type: row['type'] as String, isNullable: row['notnull'] == 0 && row['pk'] == 0),
    ];
  }

  /// Whether every table has exactly the columns it has in [reference], in any order
  Future<bool> hasColumnsOf(RecDao reference) async {
    for (String table in RecDatabase.tables) {
      Set<(String, String)> expected = {for (_Column column in await reference._columnsOf(table)) (column.name, column.type)};
      List<_Column> columns = await _columnsOf(table);
      if (columns.length != expected.length || !expected.containsAll(columns.map((column) => (column.name, column.type)))) {
        return false;
      }
    }
    return true;
  }

  /// Whether there is no more in any table than [limits] allow, for a database whose file has [fileSize] bytes. Never loads a value, however large
  /// it is, and asks no index, which may say something else than the table.
  ///
  /// Each table is only read up to the first row that is too much. Nothing is known about the structure of the file yet: with pages that lead to
  /// the same pages again and again, a table has no end.
  Future<bool> isWithin(RecTransferLimits limits, {required int fileSize}) async {
    int total = 0;
    for (String table in RecDatabase.tables) {
      (int rows, int size) allowed = switch (table) {
        'rec_kv' => (limits.kvRows, limits.kvSize),
        'rec_weight' => (limits.weights, limits.featureSize),
        _ => (limits.rows, limits.valueSize),
      };
      List<String> columns = (await _columnsOf(table)).map((column) => column.name).toList();
      String sizes = columns.map((column) => 'COALESCE(octet_length($column), 0) AS size_$column').join(', ');
      Map<String, Object?> row = (await _select(
        '''
        SELECT COUNT(*) AS n,
          COALESCE(MAX(MAX(${columns.map((column) => 'size_$column').join(', ')})), 0) AS largest,
          COALESCE(SUM(${columns.map((column) => 'size_$column').join(' + ')}), 0) AS total,
          COALESCE(SUM(${table == 'rec_weight' ? 'size_feature' : '0'}), 0) AS features
        FROM (SELECT $sizes FROM $table NOT INDEXED LIMIT ?)
        ''',
        [allowed.$1 + 1],
      ))
          .single;
      total += row['total'] as int;
      if (row['n'] as int > allowed.$1 ||
          row['largest'] as int > allowed.$2 ||
          row['features'] as int > limits.featuresSize ||
          total > limits.contentRatio * fileSize + limits.contentSlack) {
        return false;
      }
    }
    return true;
  }

  /// Conditions for values this app never stores. SQLite itself accepts nearly everything everywhere.
  static String _isWrongValue(_Column column) {
    String name = column.name;
    (String types, String condition) allowed = switch (column.type) {
      /// Calculations with larger ones could overflow
      'INTEGER' => ("'integer'", '$name BETWEEN -9007199254740992 AND 9007199254740992'),

      /// Finite
      'REAL' => ("'real', 'integer'", 'abs($name) <= 1.7976931348623157e308'),
      'TEXT' => ("'text'", 'TRUE'),
      'BLOB' => ("'blob'", 'TRUE'),
      _ => throw StateError('Unknown type ${column.type}'),
    };
    return "(typeof($name) NOT IN (${allowed.$1}${column.isNullable ? ", 'null'" : ''}) OR NOT (${allowed.$2}))";
  }

  /// Whether every column has only values of its type
  Future<bool> hasRightTypes() async {
    for (String table in RecDatabase.tables) {
      String isWrong = (await _columnsOf(table)).map(_isWrongValue).join(' OR ');
      if (await _count('SELECT EXISTS (SELECT 1 FROM $table WHERE $isWrong) AS n') != 0) {
        return false;
      }
    }
    return true;
  }

  Future<bool> hasEmbeddingsOfLength(int dimension, {required String model}) async =>
      await _count('SELECT EXISTS (SELECT 1 FROM rec_cover WHERE model = ? AND length(emb) <> ?) AS n', [model, dimension]) == 0;

  /// Calls [onRow] with every row of [table], a few at a time. Leaves out what isn't a number or a text. The rest of the app gets a turn at least
  /// every few milliseconds, unless a single row takes longer.
  Future<void> readAll(String table, void Function(Map<String, Object?> row) onRow) async {
    String columns = (await _columnsOf(table)).where((column) => column.type != 'BLOB').map((column) => column.name).join(', ');

    /// The values of rec_kv may be large
    int limit = table == 'rec_kv' ? 10 : 100;
    int? last;
    while (true) {
      List<Map<String, Object?>> rows = await _select(
        'SELECT rowid AS position_, $columns FROM $table ${last == null ? '' : 'WHERE rowid > ?'} ORDER BY rowid LIMIT $limit',
        [if (last != null) last],
      );
      if (rows.isEmpty) {
        return;
      }
      Stopwatch sinceTurn = Stopwatch()..start();
      for (Map<String, Object?> row in rows) {
        if (sinceTurn.elapsed > const Duration(milliseconds: 8)) {
          await Future.delayed(Duration.zero);
          sinceTurn.reset();
        }
        onRow(row);
      }
      last = rows.last['position_'] as int;
    }
  }

  static const String _imported = 'rec_imported';

  /// Replaces all rows by those of the database in [file]. Only the [RecKvKeys.deviceLocal] stay as they are. [beforeCommit] is a part of it: if
  /// anything fails, everything is as before.
  ///
  /// Reads no index of [file], which could be anything: `NOT INDEXED` for the rows, and never `SELECT *`, with which SQLite may copy the content of
  /// the indexes as it is.
  Future<void> replaceBy(File file, {Future<void> Function()? beforeCommit}) async {
    String deviceLocal = _marks(RecKvKeys.deviceLocal.toList());

    /// Neither this nor the end of it is possible inside of a transaction
    await db.customStatement('ATTACH DATABASE ? AS $_imported', [file.path]);
    try {
      await db.transaction(() async {
        for (String table in RecDatabase.tables) {
          String columns = (await _columnsOf(table)).map((column) => column.name).join(', ');
          String condition = table == 'rec_kv' ? 'WHERE k NOT IN ($deviceLocal)' : '';
          List<Object?> args = table == 'rec_kv' ? RecKvKeys.deviceLocal.toList() : const [];
          await _update('DELETE FROM main.$table $condition', args);
          await _update('INSERT INTO main.$table ($columns) SELECT $columns FROM $_imported.$table NOT INDEXED $condition', args);
        }
        await beforeCommit?.call();
      });
    } finally {
      try {
        await db.customStatement('DETACH DATABASE $_imported');
      } catch (e, s) {
        /// What counts is whether the transaction succeeded
        log.error('Detach the imported database failed', e, s);
      }
    }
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
