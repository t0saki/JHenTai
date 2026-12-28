import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_fusion.dart';

void main() {
  /// Mean 0, standard deviation 2
  Map<int, double> tags(int count) => {for (int gid = 0; gid < count; gid++) gid: gid.isEven ? 2.0 : -2.0};

  test('adds half a standard deviation of the tag scores per standard deviation of the cover scores', () {
    /// Mean 10, standard deviation 0.1
    Map<int, double> covers = {for (int gid = 0; gid < 30; gid++) gid: gid < 15 ? 10.1 : 9.9};
    Map<int, double> result = coverContributions(tagScores: tags(40), coverScores: covers);
    expect(result.keys, covers.keys);
    expect(result[0], closeTo(1, 1e-9));
    expect(result[29], closeTo(-1, 1e-9));
    expect(result[30], isNull);
  });

  test('scores of galleries that are not ranked do not count', () {
    Map<int, double> covers = {for (int gid = 0; gid < 30; gid++) gid: gid.toDouble()};
    Map<int, double> alone = coverContributions(tagScores: tags(40), coverScores: covers);
    expect(coverContributions(tagScores: tags(40), coverScores: {...covers, 1000: 1e6}), alone);
    expect(alone.values.fold<double>(0, (sum, value) => sum + value), closeTo(0, 1e-9));
    expect(math.sqrt(alone.values.fold<double>(0, (sum, value) => sum + value * value) / 30), closeTo(1, 1e-9));
  });

  test('no change', () {
    Map<int, double> covers(int count) => {for (int gid = 0; gid < count; gid++) gid: gid.toDouble()};
    expect(coverContributions(tagScores: tags(40), coverScores: const {}), isEmpty);
    expect(coverContributions(tagScores: const {}, coverScores: covers(40)), isEmpty);
    expect(coverContributions(tagScores: tags(40), coverScores: covers(29)), isEmpty);
    expect(coverContributions(tagScores: tags(29), coverScores: covers(40)), isEmpty);
    expect(coverContributions(tagScores: tags(40), coverScores: covers(30)), isNotEmpty);

    /// 0.1 can't be represented exactly, the sum of many isn't either
    expect(coverContributions(tagScores: tags(40), coverScores: {for (int gid = 0; gid < 40; gid++) gid: 0.1}), isEmpty);
    expect(coverContributions(tagScores: {for (int gid = 0; gid < 40; gid++) gid: 0.1}, coverScores: covers(40)), isEmpty);
  });
}
