import 'dart:typed_data';

import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';

/// A gallery to arrange. [isOld]: see [RecCandidate.isOldWork]. [batch] is the source of an old work, null for the others.
typedef RecRankingEntry = ({int gid, double display, bool isOld, List<String> creators, String? batch});

/// The gids of [entries] in the order of the list. [entries] are best first: by display, then by gid, both descending.
///
/// Without this, dozens of old works of a few creators would fill the top of the list. So only the best [oldWorksPerCreator] of each batch stay, and
/// at most one of them comes in [interval] places while there are new ones left (0: none at all). Galleries of the same creator are kept
/// [creatorGap] places apart, old works [oldWorkCreatorGap]. If nothing among the next [lookahead] galleries is far enough from the others of its
/// creators, the best new one comes anyway, an old work only if no new one is left.
///
/// Must give the same order as test/fork/recommend/fixtures/make_ranking_golden.py.
List<int> arrangeRanking(
  List<RecRankingEntry> entries, {
  int interval = RecConstants.defaultOldWorkInterval,
  int oldWorksPerCreator = RecConstants.oldWorksPerCreator,
  int creatorGap = RecConstants.creatorGap,
  int oldWorkCreatorGap = RecConstants.oldWorkCreatorGap,
  int lookahead = RecConstants.rankingLookahead,
}) {
  Map<String, int> creatorIds = {};
  Map<String?, int> batchSizes = {};
  List<_Entry> newEntries = [];
  List<_Entry> oldWorks = [];
  for (RecRankingEntry entry in entries) {
    if (entry.isOld) {
      int size = batchSizes[entry.batch] ?? 0;
      if (interval == 0 || size >= oldWorksPerCreator) {
        continue;
      }
      batchSizes[entry.batch] = size + 1;
    }
    List<int> creators = [for (String creator in entry.creators) creatorIds.putIfAbsent(creator, () => creatorIds.length)];
    (entry.isOld ? oldWorks : newEntries).add((gid: entry.gid, display: entry.display, creators: creators));
  }

  /// Where something of each creator was last placed, and an old work
  Int32List lastPlaces = Int32List(creatorIds.length)..fillRange(0, creatorIds.length, _never);
  Int32List lastOldPlaces = Int32List(creatorIds.length)..fillRange(0, creatorIds.length, _never);
  int lastOldPlace = _never;

  _Queue newQueue = _Queue(newEntries);
  _Queue oldQueue = _Queue(oldWorks);
  List<int> result = [];
  while (!newQueue.isEmpty || !oldQueue.isEmpty) {
    int place = result.length;
    bool isFree(_Entry entry) => entry.creators.every((creator) => place - lastPlaces[creator] >= creatorGap);
    bool isFreeForOld(_Entry entry) => isFree(entry) && entry.creators.every((creator) => place - lastOldPlaces[creator] >= oldWorkCreatorGap);

    int? newIndex = newQueue.firstWhere(isFree, lookahead);
    bool isOldAllowed = newQueue.isEmpty || place - lastOldPlace >= interval;
    int? oldIndex = isOldAllowed ? oldQueue.firstWhere(isFreeForOld, lookahead) : null;
    if (newIndex == null && oldIndex == null) {
      /// The gap gives way
      if (newQueue.isEmpty) {
        oldIndex = oldQueue.first;
      } else {
        newIndex = newQueue.first;
      }
    }

    bool isOld = newIndex == null || (oldIndex != null && oldWorks[oldIndex].display > newEntries[newIndex].display);
    _Entry entry = isOld ? oldQueue.take(oldIndex!) : newQueue.take(newIndex);
    result.add(entry.gid);
    for (int creator in entry.creators) {
      lastPlaces[creator] = place;
      if (isOld) {
        lastOldPlaces[creator] = place;
      }
    }
    if (isOld) {
      lastOldPlace = place;
    }
  }
  return result;
}

/// The creators [arrangeRanking] keeps apart: the artists of a gallery, or its groups if it has no artist. For an old work with the source [batch]
/// also the creator it was found by, who may be missing in its tags. Without duplicates.
List<String> rankingCreators(List<String> tags, {String? batch}) {
  String? found = batch == null ? null : RecCandidate.creatorOf(batch);
  return {..._creatorTags(tags), if (found != null) found}.toList();
}

/// The creators ('artist:name' or 'group:name') whose older works are worth looking for because of a gallery with these [tags]: its artists, or
/// its groups if it has no artist. None if there are more than [RecConstants.maxTriggerCreatorsPerGallery].
List<String> triggerCreators(List<String> tags) {
  List<String> creators = _creatorTags(tags);
  return creators.length <= RecConstants.maxTriggerCreatorsPerGallery ? creators : const [];
}

List<String> _creatorTags(List<String> tags) {
  List<String> artists = tags.where((tag) => tag.startsWith('artist:')).toList();
  return artists.isNotEmpty ? artists : tags.where((tag) => tag.startsWith('group:')).toList();
}

/// A place before the list, far enough for every gap
const int _never = -(1 << 30);

typedef _Entry = ({int gid, double display, List<int> creators});

/// The entries that aren't placed yet, in their order. A linked list: taking one from the middle must not move or leave anything behind.
class _Queue {
  final List<_Entry> _entries;

  /// Index of the next and the previous entry. The last place stands for both ends.
  final Int32List _next;
  final Int32List _previous;

  _Queue(this._entries)
      : _next = Int32List.fromList([for (int i = 1; i <= _entries.length; i++) i, 0]),
        _previous = Int32List.fromList([_entries.length, for (int i = 0; i < _entries.length; i++) i]);

  int get _end => _entries.length;

  bool get isEmpty => first == _end;

  /// Index of the first one, not valid if the queue is empty
  int get first => _next[_end];

  /// Index of the first of the next [limit] entries with [test], null if there is none
  int? firstWhere(bool Function(_Entry entry) test, int limit) {
    int index = first;
    for (int i = 0; i < limit && index != _end; i++) {
      if (test(_entries[index])) {
        return index;
      }
      index = _next[index];
    }
    return null;
  }

  _Entry take(int index) {
    _next[_previous[index]] = _next[index];
    _previous[_next[index]] = _previous[index];
    return _entries[index];
  }
}
