/// What an imported file may contain at most. Far more than real ones do: a limit is there so that a file can't make the app run out of memory,
/// or block it for minutes. Sizes are in bytes.
class RecTransferLimits {
  /// Of the unpacked database
  final int databaseSize;

  /// In each table that has no other limit
  final int rows;

  /// A real model has ~60,000 features. All of them are in memory whenever the model is used.
  final int weights;
  final int featureSize;
  final int featuresSize;

  /// All values together may be this many times as large as the file they come from, plus [contentSlack]. A file can say much more than it holds:
  /// by the default value of a column that was added later, or by pages that are used several times. Real ones say about as much as they hold: up
  /// to 1.4 times where nearly everything is a number, which counts with all its digits here.
  final int contentRatio;
  final int contentSlack;

  /// The list of tables and indexes. A real one has 11 rows and about 2 KB.
  final int schemaRows;
  final int schemaSize;

  final int kvRows;

  /// Of a single value of rec_kv, and of any other table
  final int kvSize;
  final int valueSize;

  const RecTransferLimits({
    this.databaseSize = 1 << 30,
    this.rows = 2000000,
    this.weights = 1000000,
    this.featureSize = 4096,
    this.featuresSize = 64 << 20,
    this.contentRatio = 4,
    this.contentSlack = 1 << 20,
    this.schemaRows = 100,
    this.schemaSize = 1 << 14,
    this.kvRows = 1000,
    this.kvSize = 1 << 20,
    this.valueSize = 1 << 16,
  });
}
