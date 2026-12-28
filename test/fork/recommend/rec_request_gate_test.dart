import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

void main() {
  setUpLog();

  late RecDao dao;
  late FakeClock clock;
  late RecRequestGate gate;
  late RecRequestBudget budget;
  late DateTime start;

  setUp(() {
    dao = openMemoryDao();
    clock = FakeClock();
    gate = clock.gate(dao);
    budget = RecRequestBudget(100);
    start = clock.now;
  });
  tearDown(() => dao.close());

  /// When each request was sent, in milliseconds since the start
  Future<List<int>> send(RecRequestKind kind, int count, {Duration duration = Duration.zero}) async {
    List<int> times = [];
    for (int i = 0; i < count; i++) {
      await gate.run(kind, () async {
        times.add(clock.now.difference(start).inMilliseconds);
        clock.now = clock.now.add(duration);
      }, budget: budget);
    }
    return times;
  }

  DioException dioError(DioExceptionType type, {int? statusCode, String? body}) {
    RequestOptions options = RequestOptions(path: '/');
    return DioException(
      requestOptions: options,
      type: type,
      response: statusCode == null ? null : Response(requestOptions: options, statusCode: statusCode, data: body),
    );
  }

  /// Runs a request that always fails. Returns the reason of the stop and the number of attempts.
  Future<(RecStopReason, int)> failWith(Object error) async {
    int attempts = 0;
    try {
      await gate.run<void>(RecRequestKind.listPage, () async {
        attempts++;
        throw error;
      }, budget: budget);
    } on RecSyncException catch (e) {
      return (e.reason, attempts);
    }
    fail('should have thrown');
  }

  group('pacing', () {
    test('list pages are 3.5 s apart, counted from the end of the previous one', () async {
      expect(await send(RecRequestKind.listPage, 3), [0, 3500, 7000]);
      start = clock.now = clock.now.add(const Duration(minutes: 1));
      expect(await send(RecRequestKind.listPage, 2, duration: const Duration(seconds: 2)), [0, 5500]);
    });

    test('gdata pauses for 5 s after every 4 requests', () async {
      expect(await send(RecRequestKind.gdata, 9), [0, 0, 0, 0, 5000, 5000, 5000, 5000, 10000]);
    });

    test('a pause between gdata requests starts a new burst', () async {
      await send(RecRequestKind.gdata, 3);
      clock.now = clock.now.add(const Duration(seconds: 5));
      expect(await send(RecRequestKind.gdata, 5), [5000, 5000, 5000, 5000, 10000]);
    });

    test('a clock set back never makes it wait longer than the interval', () async {
      await send(RecRequestKind.listPage, 1);
      clock.now = clock.now.subtract(const Duration(days: 1));
      await send(RecRequestKind.listPage, 1);
      expect(clock.sleeps, [RecRequestGate.listPageInterval]);
    });

    test('only one request is in flight, a failed one lets the next one through', () async {
      Completer<int> first = Completer();
      List<String> events = [];
      Future<int> a = gate.run(RecRequestKind.listPage, () {
        events.add('a');
        return first.future;
      }, budget: budget);
      Future<int> b = gate.run(RecRequestKind.gdata, () async {
        events.add('b');
        return 2;
      }, budget: budget);
      Future<void> expectation = expectLater(a, throwsStop(RecStopReason.unexpectedResponse));

      await Future.delayed(const Duration(milliseconds: 20));
      expect(events, ['a']);
      first.completeError(const FormatException());
      await expectation;
      expect(await b, 2);
      expect(events, ['a', 'b']);
    });
  });

  group('failures', () {
    test('network errors are retried twice with a growing delay', () async {
      for (Object error in [
        dioError(DioExceptionType.connectionError),
        dioError(DioExceptionType.receiveTimeout),
        dioError(DioExceptionType.badResponse, statusCode: 502),
        const SocketException('offline'),
        EHSiteException(type: EHSiteExceptionType.ehServerError, message: ''),
      ]) {
        clock.sleeps.clear();
        clock.now = clock.now.add(const Duration(minutes: 1));
        expect(await failWith(error), (RecStopReason.network, 3), reason: '$error');
        expect(clock.sleeps, RecRequestGate.retryDelays);
      }
      expect(await gate.cooldownUntil(), isNull);
    });

    test('a retry can succeed', () async {
      int attempts = 0;
      int result = await gate.run(RecRequestKind.gdata, () async {
        if (++attempts < 3) {
          throw dioError(DioExceptionType.connectionTimeout);
        }
        return 7;
      }, budget: budget);
      expect([result, attempts, budget.used], [7, 3, 3]);
    });

    test('other errors are not retried and start no cooldown', () async {
      expect(await failWith(const FormatException()), (RecStopReason.unexpectedResponse, 1));
      expect(await failWith(TypeError()), (RecStopReason.unexpectedResponse, 1));
      expect(await failWith(EHSiteException(type: EHSiteExceptionType.blankBody, message: '')), (RecStopReason.siteError, 1));
      expect(await failWith(dioError(DioExceptionType.badResponse, statusCode: 404)), (RecStopReason.siteError, 1));
      expect(await gate.cooldownUntil(), isNull);
    });

    test('a request that never ends is given up', () async {
      gate = RecRequestGate(dao: dao, now: () => clock.now, sleep: clock.sleep, hardTimeout: const Duration(milliseconds: 10));
      int attempts = 0;
      await expectLater(
        gate.run<void>(RecRequestKind.gdata, () {
          attempts++;
          return Completer<void>().future;
        }, budget: budget),
        throwsStop(RecStopReason.network),
      );
      expect(attempts, 1);
      expect(await gate.run(RecRequestKind.gdata, () async => 1, budget: budget), 1);
    });

    test('the budget counts retries', () async {
      budget = RecRequestBudget(2);
      expect(await failWith(dioError(DioExceptionType.connectionError)), (RecStopReason.requestLimit, 2));
    });
  });

  group('cooldown', () {
    test('a refusal stops everything for 6 hours, across restarts', () async {
      for (Object error in [
        EHSiteException(type: EHSiteExceptionType.banned, message: ''),
        EHSiteException(type: EHSiteExceptionType.cloudflare, message: ''),
        dioError(DioExceptionType.badResponse, statusCode: 403),
        dioError(DioExceptionType.badResponse, statusCode: 429),
        dioError(DioExceptionType.badResponse, statusCode: 503, body: 'You are opening pages too fast, back down'),
      ]) {
        expect(await failWith(error), (RecStopReason.coolingDown, 1), reason: '$error');
        expect(await gate.cooldownUntil(), clock.seconds + 6 * 3600);

        gate = clock.gate(dao);
        expect(await failWith(error), (RecStopReason.coolingDown, 0));

        clock.now = clock.now.add(const Duration(hours: 6));
        expect(await gate.cooldownUntil(), isNull);
        expect(await gate.run(RecRequestKind.listPage, () async => 1, budget: budget), 1);
      }
    });

    test('a cooldown written with a wrong clock is shortened', () async {
      await dao.setKvInt(RecKvKeys.cooldownUntil, clock.seconds + 1000000);
      int until = clock.seconds + RecConstants.cooldownSeconds;
      expect(await gate.cooldownUntil(), until);
      clock.now = clock.now.add(const Duration(hours: 1));
      expect(await gate.cooldownUntil(), until);
    });
  });

  group('cancellation', () {
    test('before a request', () async {
      RecCancelToken token = RecCancelToken()..cancel();
      await expectLater(gate.run(RecRequestKind.gdata, () async => 1, budget: budget, cancelToken: token), throwsStop(RecStopReason.cancelled));
      expect(budget.used, 0);
    });

    test('ends a wait at once', () async {
      gate = RecRequestGate(dao: dao, now: () => clock.now, sleep: (_) => Completer<void>().future);
      RecCancelToken token = RecCancelToken();
      await gate.run(RecRequestKind.listPage, () async => 1, budget: budget, cancelToken: token);

      Future<int> waiting = gate.run(RecRequestKind.listPage, () async => 1, budget: budget, cancelToken: token);
      Future<void> expectation = expectLater(waiting, throwsStop(RecStopReason.cancelled));
      await Future.delayed(const Duration(milliseconds: 20));
      token.cancel();
      await expectation;
      expect(budget.used, 1);
    });
  });
}
