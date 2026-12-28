import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';

void main() {
  const RecModel model = RecModel(
    meta: RecModelMeta(version: 1, trainedAt: 0, nPos: 0, nNeg: 0, nFeatures: 0, durationMs: 0),
    weights: {'a': 1, 'b': 0.5, 'c': 0.25, 'd': 2, 'e': 0.5, 'f': 0.3, 'x': -0.5, 'y': -0.6, 'z': -2, 'w': -0.7},
    bias: -1,
  );

  test('score is the bias plus the known weights', () {
    expect(model.score([]), -1);
    expect(model.score(['a', 'unknown', 'z']), -2);
  });

  test('explain returns the strongest reasons for and against', () {
    var explanation = model.explain(['unknown', 'f', 'e', 'c', 'y', 'b', 'a', 'x', 'd', 'z', 'w']);
    expect(explanation.positive, [(feature: 'd', weight: 2.0), (feature: 'a', weight: 1.0), (feature: 'b', weight: 0.5), (feature: 'e', weight: 0.5)]);
    expect(explanation.negative, [(feature: 'z', weight: -2.0), (feature: 'w', weight: -0.7)]);

    expect(model.explain(['f', 'e', 'a'], top: 1).positive, [(feature: 'a', weight: 1.0)]);
    explanation = model.explain(['c', 'x', 'unknown']);
    expect(explanation.positive, isEmpty);
    expect(explanation.negative, isEmpty);
  });

  test('displayScore favors new uploads a little', () {
    const int week = 7 * RecConstants.secondsPerDay;
    expect(displayScore(1, posted: week, now: week), closeTo(1.3, 1e-12));
    expect(displayScore(1, posted: 0, now: week), closeTo(1.15, 1e-12));
    expect(displayScore(1, posted: 2 * week, now: week), closeTo(1.3, 1e-12));
    expect(displayScore(1, posted: 0, now: 100 * week), closeTo(1, 1e-6));
  });
}
