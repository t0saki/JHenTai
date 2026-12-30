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

  /// A gallery gdata has no data of is asked for again after this long, but the first time it may just have been a problem of the site.
  /// Shorter than [autoRefreshIntervalSeconds] or equal, so that the next automatic refresh does it.
  static const int metadataFirstRetrySeconds = 6 * 3600;
  static const int metadataRetrySeconds = 30 * secondsPerDay;

  /// How long nothing is requested after the site refused us
  static const int cooldownSeconds = 6 * 3600;

  /// Attempts of the same request, including the first one
  static const int maxAttemptsPerRequest = 3;

  /// Requests of one full favorites run, including retries. A longer walk goes on in the next run.
  static const int maxFullFavoriteRequests = 400;

  /// An incremental sync that doesn't get to known favorites within this many pages gives way to a full sync
  static const int maxIncrementalFavoritePages = 5;

  /// Limit of the gdata API
  static const int metadataBatchSize = 25;

  /// Requests of one metadata run, including retries. The rest is fetched by the next run.
  static const int maxMetadataRequests = 1000;

  static const int firstFeedCrawlPages = 5;
  static const int defaultFeedPagesPerRefresh = 8;

  /// Whatever the setting says
  static const int maxFeedPagesPerRefresh = 16;

  /// A gallery below the high-water mark is new if it was posted this recently: gids are given to uploads before they are published.
  /// Must be shorter than the candidate retention, so that pruned candidates don't come back.
  static const int feedLateUploadSeconds = 14 * secondsPerDay;

  static const int maxCreatorPagesPerRefresh = 2;

  /// On purpose longer than any retention of candidates: old works that got no favorite must not come back every few weeks, even if their creator
  /// has a new upload meanwhile. The first page of a creator's works rarely changes, and new ones come with the feed anyway.
  static const int creatorRecrawlSeconds = 90 * secondsPerDay;

  /// So many of the best new galleries decide whose older works are looked for
  static const int creatorTriggerTop = 50;

  /// A gallery with more artists, or groups if it has no artist, is an anthology and says little about each of them
  static const int maxTriggerCreatorsPerGallery = 2;

  /// A gallery found by looking for the works of a creator is an old work if it was posted this long before it was found
  static const int oldWorkAgeSeconds = 30 * secondsPerDay;

  /// The arrangement of the list, see [arrangeRanking]. These come from offline tuning as well.
  ///
  /// At most one old work in this many places. The default of the setting, where 0 means none at all.
  static const int defaultOldWorkInterval = 10;

  /// Old works listed of those found by looking for the same creator
  static const int oldWorksPerCreator = 3;

  /// Places between two galleries of the same creator, and between two old works of the same creator
  static const int creatorGap = 8;
  static const int oldWorkCreatorGap = 25;

  /// How far down the list the next gallery is looked for when the best ones are too close to others of their creators. Limits the work.
  static const int rankingLookahead = 400;

  /// Favorites added or removed since the last training that make a new one due
  static const int retrainAfterFavoriteChanges = 20;
  static const int retrainAfterSeconds = 7 * secondsPerDay;

  static const int scoreBatchSize = 200;

  static const int autoRefreshIntervalSeconds = 6 * 3600;

  /// An automatic refresh that didn't get to its end isn't repeated by the next app start before this long
  static const int autoRefreshRetrySeconds = 1800;

  static const int defaultCoversPerRefresh = 300;

  /// This many of the newest favorites get an embedding of their cover. Older ones keep theirs.
  static const int coverFavoritesTarget = 600;

  /// A cover that couldn't be loaded is tried again after this long
  static const int coverRetrySeconds = 7 * secondsPerDay;

  /// Instead of [coverRetrySeconds] after the first failure of a cover, if no other one worked after it: it may have been the network
  static const int coverFirstRetrySeconds = 6 * 3600;

  /// After this many failures in a row the problem isn't the covers and the run stops
  static const int coverMaxFailuresInARow = 8;

  /// The covers are paused when the app ended this often in a row while the model was loaded or used for the first time, probably by a
  /// crash of its runtime
  static const int coverMaxUnfinishedStarts = 3;

  /// Between two downloads of covers
  static const int coverDownloadIntervalMs = 400;

  /// Embedded favorites and others a cover head is trained with
  static const int coverMinPositives = 100;
  static const int coverMinNegatives = 200;
  static const int coverMaxPositives = 800;
  static const int coverMaxNegatives = 2400;

  /// The number of embedded favorites or others must have grown by this fraction to make a new training due before [retrainAfterSeconds]
  static const double coverRetrainGrowth = 0.1;

  /// Ridge penalty per training sample: lambda = this * (positives + negatives). Matched a logistic regression offline at every size,
  /// a constant one didn't.
  static const double coverRidgeLambdaPerSample = 3;
  static const double coverMinStd = 1e-6;

  /// Fewer scored covers than this don't change the ranking
  static const int coverMinScored = 30;

  /// Standard deviation of what the covers add, relative to the one of the tag scores
  static const double coverWeight = 0.5;

  /// A model must reproduce the reference embedding at least this well, on every backend
  static const double coverMinSelfTestCosine = 0.99;
  static const int defaultCoverThreads = 2;

  /// Bytes of each of the small parts of an exported file, unpacked. See [RecTransferLimits] for the database.
  static const int transferMaxTextSize = 1 << 20;

  /// The dialog of a phone that saves a file wants its whole content in memory, so larger ones can only be shared
  static const int transferMaxSaveSize = 64 << 20;

  static const int secondsPerDay = 86400;

  static const String backgroundAsset = 'assets/fork/rec_background_zh.jsonl.gz';
}

/// Keys of the rec_kv table
class RecKvKeys {
  RecKvKeys._();

  static const String modelVersion = 'model_version';
  static const String modelMeta = 'model_meta';

  /// Exists while a full favorites walk is due or under way. The page to go on with, '' for the first one.
  static const String favFullCursor = 'fav_full_cursor';
  static const String favFullSeq = 'fav_full_seq';

  /// Name of the [FavoriteSortOrder] of the walk, its cursor means nothing in another one. Missing while unknown.
  static const String favFullOrder = 'fav_full_order';

  /// Exists if the walk was started again because it ended with an empty page
  static const String favFullRepeated = 'fav_full_repeated';
  static const String favFullDoneAt = 'fav_full_done_at';

  /// Favorites added and removed since the last training
  static const String favChanges = 'fav_changes';

  /// The feed the high-water mark and the fresh candidates belong to
  static const String feedSignature = 'feed_signature';
  static const String feedHighWater = 'feed_high_water';
  static const String creatorCrawled = 'creator_crawled';
  static const String cooldownUntil = 'cooldown_until';

  /// ipb_member_id of the account all other data belongs to
  static const String memberId = 'member_id';

  /// When a refresh last got through all its steps
  static const String lastRefreshAt = 'last_refresh_at';

  /// When a refresh last started by itself, whatever became of it
  static const String lastAutoRefreshAt = 'last_auto_refresh_at';

  /// Number of the last training of the cover head, whatever became of the head
  static const String coverHeadVersion = 'cover_head_version';
  static const String coverHeadMeta = 'cover_head_meta';

  /// Mean, inverse standard deviation and weights as float64, one after the other, in base64
  static const String coverHeadVectors = 'cover_head_vectors';

  /// Technical text, exists if the covers failed in the last refresh
  static const String coverLastError = 'cover_last_error';

  /// Exists while the cover model is tested, or loaded or used for the first time in a run. On another backend than the CPU also whenever it is
  /// used or freed. Found when nothing of that is going on, the app ended meanwhile. The name of the [RecCoverBackend], or that a model was
  /// about to be installed. Anything else is the CPU.
  static const String coverStarting = 'cover_starting';

  /// How often in a row that happened on the CPU
  static const String coverUnfinishedStarts = 'cover_unfinished_starts';

  /// '<name of the RecCoverBackendProblem>:<name of the backend>', and ':given_up' if it was in use and set back to the CPU. Exists until the
  /// user chooses one.
  static const String coverBackendProblem = 'cover_backend_problem';

  /// JSON with the settings and the feed of an import whose data is already here, see [RecTransfer.finishImport]. Exists until they are applied.
  static const String pendingImport = 'pending_import';

  /// Name of an exported file that the file picker of iOS may have left in the documents, see [RecTransfer.deleteSavedCopy]
  static const String savedCopy = 'saved_copy';

  /// About this device or its network, not about the user or the data. An import neither takes them from the file nor changes those here.
  static const Set<String> deviceLocal = {
    cooldownUntil,
    lastAutoRefreshAt,
    coverLastError,
    coverStarting,
    coverUnfinishedStarts,
    coverBackendProblem,
    pendingImport,
    savedCopy,
  };
}
