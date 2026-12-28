import 'dart:math' as math;

import 'package:jhentai/src/fork/recommend/rec_constants.dart';

/// What the cover adds to the tag score of each gallery: its cover score, standardized and scaled to the spread of the tag scores. The mean
/// contribution is 0. Both maps are by gid, cover scores of galleries without a tag score don't count.
///
/// Empty if the cover scores can't be used: too few of them, or no spread.
Map<int, double> coverContributions({required Map<int, double> tagScores, required Map<int, double> coverScores}) {
  Map<int, double> usable = {
    for (MapEntry<int, double> entry in coverScores.entries)
      if (tagScores.containsKey(entry.key)) entry.key: entry.value,
  };
  if (usable.length < RecConstants.coverMinScored) {
    return const {};
  }

  ({double mean, double std}) tag = _meanAndStd(tagScores.values);
  ({double mean, double std}) cover = _meanAndStd(usable.values);
  if (!_isSpread(tag) || !_isSpread(cover)) {
    return const {};
  }
  double factor = RecConstants.coverWeight * tag.std / cover.std;
  return usable.map((gid, score) => MapEntry(gid, factor * (score - cover.mean)));
}

/// Equal values may have a tiny deviation from their mean by rounding
bool _isSpread(({double mean, double std}) values) => values.std.isFinite && values.std > 1e-12 * math.max(1, values.mean.abs());

({double mean, double std}) _meanAndStd(Iterable<double> values) {
  double mean = values.fold<double>(0, (sum, value) => sum + value) / values.length;
  double squares = values.fold<double>(0, (sum, value) => sum + (value - mean) * (value - mean));
  return (mean: mean, std: math.sqrt(squares / values.length));
}
