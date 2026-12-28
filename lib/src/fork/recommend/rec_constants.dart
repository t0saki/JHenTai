/// Every tunable of the recommender. The training values come from the offline tuning, nearby values are within noise.
class RecConstants {
  RecConstants._();

  static const int epochs = 3;
  static const double eta = 0.1;
  static const double l2 = 1e-4;
  static const double adagradEps = 1e-8;
  static const int seed = 20261228;

  /// A feature must occur in at least this many training samples
  static const int minDf = 2;

  /// At most this many negatives per positive, background rows are subsampled to fit
  static const int negRatio = 3;

  /// Never train with fewer positives
  static const int minPositives = 30;

  static const double dismissedWeight = 3.0;

  /// Shown but not favorited for this long: counts as a negative
  static const int observedNegativeAgeSeconds = 14 * secondsPerDay;

  /// Recency weight of a favorite: floor + (1 - floor) * 2^(-ageDays / halfLife)
  static const double positiveWeightFloor = 0.4;
  static const double positiveHalfLifeDays = 365;

  /// Recency nudge of the displayed ranking: score + nudge * 2^(-ageDays / halfLife)
  static const double displayRecencyNudge = 0.3;
  static const double displayRecencyHalfLifeDays = 7;

  static const double explainMinPositive = 0.25;
  static const double explainMaxNegative = -0.5;

  /// An entry gdata answered with an error is asked for again after this long
  static const int metadataRetrySeconds = 30 * secondsPerDay;

  static const int secondsPerDay = 86400;

  static const String backgroundAsset = 'assets/fork/rec_background_zh.jsonl.gz';
}

/// Keys of the rec_kv table
class RecKvKeys {
  RecKvKeys._();

  static const String modelVersion = 'model_version';
  static const String modelMeta = 'model_meta';

  static const String favFullCursor = 'fav_full_cursor';
  static const String favFullSeq = 'fav_full_seq';
  static const String favFullDoneAt = 'fav_full_done_at';
  static const String feedHighWater = 'feed_high_water';
  static const String creatorCrawled = 'creator_crawled';
  static const String cooldownUntil = 'cooldown_until';
}
