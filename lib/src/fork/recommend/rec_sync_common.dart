import 'dart:async';

import 'package:jhentai/src/fork/recommend/rec_constants.dart';

/// [total] is null when unknown
typedef RecSyncProgress = ({int done, int? total});

typedef RecProgressCallback = void Function(RecSyncProgress progress);

enum RecStopReason {
  /// By the user, or because the stored state was reset meanwhile
  cancelled,

  /// The site refused us, now or less than [RecConstants.cooldownSeconds] ago
  coolingDown,

  /// The run used up its [RecRequestBudget]
  requestLimit,

  /// Still failing after all retries
  network,

  /// The site answered with an error that a retry doesn't fix, eg: no access
  siteError,

  /// The answer isn't what was asked for or can't be parsed
  unexpectedResponse,
}

/// Ends a sync run. Everything stored so far stays valid, the next run goes on from there.
class RecSyncException implements Exception {
  final RecStopReason reason;
  final String message;

  const RecSyncException(this.reason, this.message);

  @override
  String toString() => 'RecSyncException(${reason.name}): $message';
}

/// Checked before every request
class RecCancelToken {
  final Completer<void> _completer = Completer();

  bool get isCancelled => _completer.isCompleted;

  Future<void> get whenCancelled => _completer.future;

  void cancel() {
    if (!isCancelled) {
      _completer.complete();
    }
  }
}

/// The hard upper bound of the requests of one run, retries included
class RecRequestBudget {
  final int limit;
  int _used = 0;

  RecRequestBudget(this.limit);

  int get used => _used;

  /// Throws once the budget is used up
  void take() {
    if (_used >= limit) {
      throw RecSyncException(RecStopReason.requestLimit, 'Used all $limit requests of this run');
    }
    _used++;
  }
}
