import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_trainer.dart';

void main() {
  group('parity with the offline reference', () {
    Map<String, dynamic> golden = jsonDecode(File('test/fork/recommend/fixtures/lr_golden.json').readAsStringSync());

    test('weights and bias', () {
      LrSamples samples = LrSamples.fromLists(golden['n_features'], [
        for (List sample in golden['samples']) (features: sample[0].cast<int>(), label: sample[1], weight: (sample[2] as num).toDouble()),
      ]);
      Map<String, dynamic> params = golden['params'];
      var model = trainLogisticRegression(samples, epochs: params['epochs'], eta: params['eta'], l2: params['l2'], seed: params['seed']);

      List expected = golden['expected_weights'];
      expect(model.weights, hasLength(expected.length));
      for (int i = 0; i < expected.length; i++) {
        expect(model.weights[i], closeTo(expected[i], 1e-6), reason: 'weight $i');
      }
      expect(model.bias, closeTo(golden['expected_bias'], 1e-6));
    });

    test('shuffle order and PRNG state', () {
      Map<String, dynamic> check = golden['shuffle_check'];
      var shuffled = shuffledOrder(check['n'], check['seed']);
      expect(shuffled.order, check['order']);
      expect(shuffled.state, check['state_after']);
    });
  });

  test('seed 0 still shuffles', () {
    expect(shuffledOrder(50, 0).order, shuffledOrder(50, 1).order);
    expect(shuffledOrder(50, 0).order.toList()..sort(), List.generate(50, (i) => i));
  });

  test('is deterministic and learns a separable problem', () {
    LrSamples samples = LrSamples.fromLists(3, [
      for (int i = 0; i < 200; i++) (features: [i % 2, 2], label: i % 2 == 0 ? 1 : 0, weight: 1.0),
    ]);
    var model = trainLogisticRegression(samples);
    expect(model.bias + model.weights[0] + model.weights[2], greaterThan(0.5));
    expect(model.bias + model.weights[1] + model.weights[2], lessThan(-0.5));

    var again = trainLogisticRegression(samples);
    expect(again.weights, model.weights);
    expect(again.bias, model.bias);
  });

  test('empty and one-class input stay finite', () {
    var empty = trainLogisticRegression(LrSamples.fromLists(2, []));
    expect(empty.weights, [0, 0]);
    expect(empty.bias, 0);

    for (int label in [0, 1]) {
      var model = trainLogisticRegression(LrSamples.fromLists(2, [
        for (int i = 0; i < 100; i++) (features: i % 3 == 0 ? const <int>[] : const [0], label: label, weight: 1.0),
      ]));
      expect([...model.weights, model.bias].every((value) => value.isFinite), isTrue);
      expect(model.bias, label == 1 ? isPositive : isNegative);
      expect(model.weights[1], 0);
    }
  });
}
