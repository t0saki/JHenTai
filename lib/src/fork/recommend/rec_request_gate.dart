import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/service/log.dart';

enum RecRequestKind { listPage, gdata }

enum _Failure { refused, retryable, network, siteError, unexpectedResponse }

/// Every request of the recommender passes through one instance: one at a time, slowly, and none at all for a while after the site
/// refused us.
class RecRequestGate {
  static const Duration listPageInterval = Duration(milliseconds: 3500);
  static const int gdataBurst = 4;
  static const Duration gdataPause = Duration(seconds: 5);

  /// Waited before the second and the third attempt
  static const List<Duration> retryDelays = [Duration(seconds: 5), Duration(seconds: 20)];

  final RecDao dao;
  final DateTime Function() now;
  final Future<void> Function(Duration) _sleep;

  /// Covers what the timeouts of dio don't, a request that never ends would block the recommender until the app is restarted
  final Duration hardTimeout;

  Future<void> _tail = Future.value();
  DateTime? _lastListPageTime;
  DateTime? _lastGdataTime;
  int _gdataInBurst = 0;

  RecRequestGate({
    required this.dao,
    DateTime Function()? now,
    Future<void> Function(Duration)? sleep,
    this.hardTimeout = const Duration(minutes: 2),
  })  : now = now ?? DateTime.now,
        _sleep = sleep ?? Future.delayed;

  /// The clock of all sync services
  int get nowSeconds => now().millisecondsSinceEpoch ~/ 1000;

  /// Unix seconds, null when requests are allowed
  Future<int?> cooldownUntil() async {
    int? until = await dao.getKvInt(RecKvKeys.cooldownUntil);
    int current = nowSeconds;
    if (until == null || until <= current) {
      return null;
    }

    /// Written while the device clock was wrong
    if (until - current > RecConstants.cooldownSeconds) {
      until = current + RecConstants.cooldownSeconds;
      await dao.setKvInt(RecKvKeys.cooldownUntil, until);
    }
    return until;
  }

  /// Throws nothing but [RecSyncException]s, apart from database errors
  Future<T> run<T>(RecRequestKind kind, Future<T> Function() request, {required RecRequestBudget budget, RecCancelToken? cancelToken}) {
    Future<T> result = _tail.then((_) => _run(kind, request, budget, cancelToken));
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<T> _run<T>(RecRequestKind kind, Future<T> Function() request, RecRequestBudget budget, RecCancelToken? cancelToken) async {
    for (int attempt = 1;; attempt++) {
      await _checkAllowed(cancelToken);

      Duration wait = _waitFor(kind);
      if (attempt > 1 && retryDelays[attempt - 2] > wait) {
        wait = retryDelays[attempt - 2];
      }
      if (wait > Duration.zero) {
        await Future.any([_sleep(wait), if (cancelToken != null) cancelToken.whenCancelled]);
        await _checkAllowed(cancelToken);
      }

      budget.take();
      _onRequest(kind);
      try {
        return await request().timeout(hardTimeout);
      } catch (e) {
        _Failure failure = _classify(e);
        log.warning('Recommender request failed (${kind.name}, attempt $attempt, ${failure.name})', e);

        switch (failure) {
          case _Failure.refused:
            int until = nowSeconds + RecConstants.cooldownSeconds;
            await dao.setKvInt(RecKvKeys.cooldownUntil, until);
            throw RecSyncException(RecStopReason.coolingDown, e.toString());
          case _Failure.retryable:
            if (attempt >= RecConstants.maxAttemptsPerRequest) {
              throw RecSyncException(RecStopReason.network, e.toString());
            }
          case _Failure.network:
            throw RecSyncException(RecStopReason.network, e.toString());
          case _Failure.siteError:
            throw RecSyncException(RecStopReason.siteError, e.toString());
          case _Failure.unexpectedResponse:
            throw RecSyncException(RecStopReason.unexpectedResponse, e.toString());
        }
      } finally {
        _setLastTime(kind);
      }
    }
  }

  Future<void> _checkAllowed(RecCancelToken? cancelToken) async {
    if (cancelToken?.isCancelled ?? false) {
      throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
    }
    int? until = await cooldownUntil();
    if (until != null) {
      throw RecSyncException(RecStopReason.coolingDown, 'Cooling down until $until');
    }
  }

  Duration _waitFor(RecRequestKind kind) {
    switch (kind) {
      case RecRequestKind.listPage:
        return _remaining(_lastListPageTime, listPageInterval);
      case RecRequestKind.gdata:
        return _gdataInBurst < gdataBurst ? Duration.zero : _remaining(_lastGdataTime, gdataPause);
    }
  }

  /// Never longer than [interval], even if the clock was set back
  Duration _remaining(DateTime? last, Duration interval) {
    if (last == null) {
      return Duration.zero;
    }
    int elapsed = math.max(0, now().difference(last).inMilliseconds);
    return Duration(milliseconds: math.max(0, interval.inMilliseconds - elapsed));
  }

  void _onRequest(RecRequestKind kind) {
    if (kind == RecRequestKind.gdata) {
      if (_remaining(_lastGdataTime, gdataPause) == Duration.zero) {
        _gdataInBurst = 0;
      }
      _gdataInBurst++;
    }
    _setLastTime(kind);
  }

  void _setLastTime(RecRequestKind kind) {
    switch (kind) {
      case RecRequestKind.listPage:
        _lastListPageTime = now();
      case RecRequestKind.gdata:
        _lastGdataTime = now();
    }
  }

  static _Failure _classify(Object e) {
    if (e is EHSiteException) {
      return switch (e.type) {
        EHSiteExceptionType.banned || EHSiteExceptionType.cloudflare => _Failure.refused,
        EHSiteExceptionType.ehServerError => _Failure.retryable,
        _ => _Failure.siteError,
      };
    }

    if (e is DioException) {
      int statusCode = e.response?.statusCode ?? 0;
      dynamic body = e.response?.data;
      if (statusCode == 403 || statusCode == 429 || (body is String && isRefusalText(body))) {
        return _Failure.refused;
      }
      return switch (e.type) {
        DioExceptionType.badResponse => statusCode >= 500 ? _Failure.retryable : _Failure.siteError,
        DioExceptionType.cancel || DioExceptionType.badCertificate => _Failure.siteError,
        _ => _Failure.retryable,
      };
    }

    /// The request may still be running, so it isn't sent again
    if (e is TimeoutException) {
      return _Failure.network;
    }
    if (e is IOException) {
      return _Failure.retryable;
    }
    return _Failure.unexpectedResponse;
  }
}
