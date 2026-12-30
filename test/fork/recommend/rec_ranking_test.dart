import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_ranking.dart';

void main() {
  /// Best first, as the list is given to [arrangeRanking]
  List<RecRankingEntry> generate(int seed, int count, {int creators = 40, int oldPercent = 30, int batches = 15}) {
    math.Random random = math.Random(seed);

    /// A few creators have most galleries
    String creator() => 'artist:c${math.min(random.nextInt(creators), random.nextInt(creators))}';
    List<RecRankingEntry> entries = [];
    for (int i = 0; i < count; i++) {
      String? batch = random.nextInt(100) < oldPercent ? RecCandidate.creatorSource('artist:c${random.nextInt(batches)}') : null;
      List<String> tags = [for (int j = random.nextInt(10) < 8 ? 1 : random.nextInt(4); j > 0; j--) creator()];
      entries.add((
        gid: 1000 + i,
        display: random.nextInt(200) / 50 - 2,
        isOld: batch != null,
        creators: rankingCreators(tags, batch: batch),
        batch: batch,
      ));
    }
    return entries
      ..sort((a, b) {
        int result = b.display.compareTo(a.display);
        return result != 0 ? result : b.gid.compareTo(a.gid);
      });
  }

  /// Checks every place of [result] against the rules, with the whole rest of the list looked through again each time
  void expectRules(List<RecRankingEntry> entries, List<int> result, {required int interval, int lookahead = RecConstants.rankingLookahead}) {
    Map<int, RecRankingEntry> byGid = {for (RecRankingEntry entry in entries) entry.gid: entry};
    Set<int> listed = result.toSet();
    expect(listed, hasLength(result.length), reason: 'duplicates');

    Map<String, List<int>> batches = {};
    for (RecRankingEntry entry in entries) {
      if (entry.isOld) {
        batches.putIfAbsent(entry.batch!, () => []).add(entry.gid);
      }
    }
    expect(listed, {
      for (RecRankingEntry entry in entries)
        if (!entry.isOld) entry.gid,
      if (interval > 0)
        for (List<int> batch in batches.values) ...batch.take(RecConstants.oldWorksPerCreator),
    });

    List<RecRankingEntry> rest = entries.where((entry) => listed.contains(entry.gid)).toList();
    Map<String, int> lastPlaces = {};
    Map<String, int> lastOldPlaces = {};
    int? lastOldPlace;
    for (int place = 0; place < result.length; place++) {
      bool isFarEnough(int? last, int gap) => last == null || place - last >= gap;
      bool isValid(RecRankingEntry entry) => entry.creators.every((creator) =>
          isFarEnough(lastPlaces[creator], RecConstants.creatorGap) &&
          (!entry.isOld || isFarEnough(lastOldPlaces[creator], RecConstants.oldWorkCreatorGap)));

      RecRankingEntry entry = byGid[result[place]]!;
      List<RecRankingEntry> restNew = rest.where((entry) => !entry.isOld).toList();
      bool isOldAllowed = restNew.isEmpty || isFarEnough(lastOldPlace, interval);
      List<RecRankingEntry> valid = [
        ...restNew.take(lookahead).where(isValid),
        if (isOldAllowed) ...rest.where((entry) => entry.isOld).take(lookahead).where(isValid),
      ];
      if (entry.isOld) {
        expect(isOldAllowed, isTrue, reason: 'old work at $place after one at $lastOldPlace');
      }
      expect(isValid(entry) || valid.isEmpty, isTrue, reason: '${entry.gid} at $place is too close to another one of its creators');
      if (valid.isNotEmpty) {
        expect(entry.display, valid.map((entry) => entry.display).reduce(math.max), reason: 'there is a better one for $place');
      }

      rest.remove(entry);
      for (String creator in entry.creators) {
        lastPlaces[creator] = place;
        if (entry.isOld) {
          lastOldPlaces[creator] = place;
        }
      }
      if (entry.isOld) {
        lastOldPlace = place;
      }
    }
  }

  RecRankingEntry entry(int gid, double display, {List<String> creators = const [], String? batch}) =>
      (gid: gid, display: display, isOld: batch != null, creators: creators, batch: batch);

  group('parity with the reference', () {
    List<dynamic> cases = jsonDecode(File('test/fork/recommend/fixtures/ranking_golden.json').readAsStringSync());

    for (Map<String, dynamic> golden in cases.cast()) {
      test(golden['name'], () {
        List<int> result = arrangeRanking(
          [
            for (List<dynamic> row in golden['entries'])
              (gid: row[0], display: (row[1] as num).toDouble(), isOld: row[2] == 1, creators: (row[3] as List).cast<String>(), batch: row[4]),
          ],
          interval: golden['interval'],
          oldWorksPerCreator: golden['per_creator'],
          creatorGap: golden['gap'],
          oldWorkCreatorGap: golden['gap_old'],
          lookahead: golden['lookahead'],
        );
        expect(result, golden['expected']);
      });
    }

    test('there are cases', () => expect(cases, hasLength(greaterThan(10))));
  });

  group('arrangement', () {
    test('keeps its rules', () {
      for (int seed = 1; seed <= 12; seed++) {
        List<RecRankingEntry> entries = generate(seed, 300, creators: seed.isEven ? 40 : 6, oldPercent: seed % 3 == 0 ? 80 : 30);
        for (int interval in [0, 5, 10, 20]) {
          expectRules(entries, arrangeRanking(entries, interval: interval), interval: interval);
        }
      }
    });

    test('also with a short lookahead', () {
      List<RecRankingEntry> entries = generate(50, 300, creators: 5);
      expectRules(entries, arrangeRanking(entries, lookahead: 4), interval: RecConstants.defaultOldWorkInterval, lookahead: 4);
    });

    test('is always the same for the same input, which it leaves alone', () {
      List<RecRankingEntry> entries = generate(3, 400);
      List<RecRankingEntry> copy = List.of(entries);
      List<int> result = arrangeRanking(entries);
      expect(entries, copy);
      expect(arrangeRanking(List.unmodifiable(generate(3, 400))), result);
    });

    test('of nothing', () {
      expect(arrangeRanking([]), isEmpty);
      expect(arrangeRanking([entry(1, 1, batch: 'creator:artist:a')], interval: 0), isEmpty);
    });

    test('of old works only: there is nothing to put between them', () {
      List<RecRankingEntry> entries = [
        for (int i = 0; i < 10; i++) ...[
          entry(100 - 2 * i, 1.0 - i, creators: ['artist:a'], batch: 'creator:artist:a'),
          entry(99 - 2 * i, 1.0 - i, creators: ['artist:b'], batch: 'creator:artist:b'),
        ],
      ];
      expect(arrangeRanking(entries), [100, 99, 98, 97, 96, 95]);
      expect(arrangeRanking(entries, interval: 0), isEmpty);
    });

    test('the new one comes first on a tie', () {
      expect(arrangeRanking([entry(9, 1, batch: 'creator:artist:a'), entry(8, 1), entry(7, 1)], interval: 1), [8, 7, 9]);
      expect(arrangeRanking([entry(9, 1.1, batch: 'creator:artist:a'), entry(8, 1), entry(7, 1)]), [9, 8, 7]);
    });

    test('without old works and creators nothing changes', () {
      List<RecRankingEntry> entries = [for (int i = 0; i < 1000; i++) entry(5000 - i, -i / 10)];
      expect(arrangeRanking(entries), entries.map((entry) => entry.gid));
    });

    /// The second one is the worst case: every place looks through the whole lookahead
    /// The time allowed is generous, for slow machines: it only notices if the work gets out of hand. The limit of the lookahead keeps it small.
    for (int creators in [3000, 2]) {
      test('20,000 galleries of $creators creators take no time', () {
        List<RecRankingEntry> entries = generate(7, 20000, creators: creators, batches: 2000);
        Stopwatch stopwatch = Stopwatch()..start();
        List<int> result = arrangeRanking(entries);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
        expect(result.length, greaterThan(10000));
      });
    }
  });

  test('creators to keep apart', () {
    expect(rankingCreators(['female:x', 'artist:a b', 'group:g', 'artist:c']), ['artist:a b', 'artist:c']);
    expect(rankingCreators(['female:x', 'group:g', 'group:h', 'parody:artist:x']), ['group:g', 'group:h']);
    expect(rankingCreators(['female:x', 'temp:artist']), isEmpty);
    expect(rankingCreators([]), isEmpty);

    /// The creator an old work was found by, whose tag may have changed
    expect(rankingCreators(['artist:a'], batch: 'creator:artist:a'), ['artist:a']);
    expect(rankingCreators(['artist:a'], batch: 'creator:group:g'), ['artist:a', 'group:g']);
    expect(rankingCreators([], batch: 'creator:artist:a: b'), ['artist:a: b']);
  });

  test('creators worth looking for', () {
    expect(triggerCreators(['female:x', 'artist:a', 'group:g']), ['artist:a']);
    expect(triggerCreators(['artist:a', 'artist:b', 'group:g']), ['artist:a', 'artist:b']);
    expect(triggerCreators(['group:g', 'group:h']), ['group:g', 'group:h']);

    /// Anthologies
    expect(triggerCreators(['artist:a', 'artist:b', 'artist:c', 'group:g']), isEmpty);
    expect(triggerCreators(['group:g', 'group:h', 'group:i']), isEmpty);
    expect(triggerCreators(['female:x']), isEmpty);
  });

  test('an old work was found by its creator, 30 days after it was posted or later', () {
    const int firstSeen = 1000 * RecConstants.secondsPerDay;
    const int limit = firstSeen - 30 * RecConstants.secondsPerDay;
    bool isOld(String source, int posted) => RecCandidate.isOldWork(source: source, posted: posted, firstSeen: firstSeen);

    expect([isOld('creator:artist:a', limit - 1), isOld('creator:group:g', limit - 1)], [true, true]);
    expect([isOld('creator:artist:a', limit), isOld('creator:artist:a', limit + 1), isOld('creator:artist:a', firstSeen + 5)], [false, false, false]);
    expect([isOld(RecCandidate.feedSource, limit - 1), isOld(RecCandidate.feedSource, 0)], [false, false]);
    expect([RecCandidate.creatorOf(RecCandidate.creatorSource('artist:a')), RecCandidate.creatorOf(RecCandidate.feedSource)], ['artist:a', null]);
  });
}
