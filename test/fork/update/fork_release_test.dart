import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/update/fork_release.dart';

import 'fork_update_test_util.dart';

void main() {
  String? choose(Object? answer, {ForkPlatform platform = ForkPlatform.android, int ownRun = 13}) =>
      chooseForkRelease(answer, platform: platform, ownRun: ownRun)?.tag;

  group('tag', () {
    test('is taken apart', () {
      ForkRelease release = releaseOf('fork-8.0.18-13');
      expect((release.tag, release.version, release.run), ('fork-8.0.18-13', '8.0.18', 13));
      expect(releaseOf('fork-8.1-7').version, '8.1');
      expect(releaseOf('fork-8.0.18.2-7').version, '8.0.18.2');
    });

    test('names the files as CI does', () {
      expect(releaseOf('fork-8.0.18-13').assetName(ForkPlatform.android), 'JHenTai-fork-8.0.18-13-arm64-v8a.apk');
      expect(releaseOf('fork-8.0.18-13').assetName(ForkPlatform.ios), 'JHenTai-fork-8.0.18-13-unsigned.ipa');
    });

    test('anything else is none of the fork', () {
      for (Object? tag in [
        null, 14, ['fork-8.0.18-14'], '', 'v8.0.18+348', 'latest', '8.0.18-14', 'fork-8-14', 'fork-8.0.18', 'fork-8.0.18-', 'fork-8.0.18--14', //
        'fork-8.0.18-14 ', ' fork-8.0.18-14', 'fork-8.0.18-14\n', 'fork-8.0.18-14/../..', 'fork-8.0.18-14-beta', 'xfork-8.0.18-14', 'fork-1.2.3.4.5-14',
        'fork-8.0.x-14', 'fork-8.0.18-1e3', 'fork-٨.٠-١٤',
      ]) {
        expect(ForkRelease.tryParse(tag), isNull, reason: '$tag');
      }
    });

    test('absurd numbers are none', () {
      expect(ForkRelease.tryParse('fork-8.0.18-${'9' * 9}')?.run, 999999999);
      expect(ForkRelease.tryParse('fork-8.0.18-${'9' * 10}'), isNull);
      expect(ForkRelease.tryParse('fork-8.0.18-${'9' * 100000}'), isNull);
      expect(ForkRelease.tryParse('fork-8.${'0' * 100000}.18-14'), isNull);
    });
  });

  group('choice', () {
    test('the highest run wins, whatever the order and the version', () {
      List<Object?> answer = [releaseJson('fork-8.0.19-15'), releaseJson('fork-8.0.18-100'), releaseJson('fork-9.0.0-20')];
      expect(choose(answer), 'fork-8.0.18-100');
      expect(choose(answer.reversed.toList()), 'fork-8.0.18-100');
    });

    test('only a higher run than the own one is an update', () {
      expect(choose([releaseJson('fork-9.0.0-12')]), isNull);
      expect(choose([releaseJson('fork-9.0.0-13')]), isNull);
      expect(choose([releaseJson('fork-8.0.0-14')]), 'fork-8.0.0-14');
    });

    test('only releases with a file for the platform count', () {
      List<Object?> answer = [
        releaseJson('fork-8.0.18-16', assets: ['checksums.txt', 'app.apk.sha256']),
        releaseJson('fork-8.0.18-15', assets: [ipaOf('fork-8.0.18-15')]),
        releaseJson('fork-8.0.18-14', assets: [apkOf('fork-8.0.18-14')]),
      ];
      expect(choose(answer), 'fork-8.0.18-14');
      expect(choose(answer, platform: ForkPlatform.ios), 'fork-8.0.18-15');
      expect(choose(answer, platform: ForkPlatform.ios, ownRun: 15), isNull);
    });

    test('drafts and prereleases do not count, nor what may be one', () {
      expect(choose([releaseJson('fork-8.0.18-14', draft: true)]), isNull);
      expect(choose([releaseJson('fork-8.0.18-14', prerelease: true)]), isNull);
      expect(choose([releaseJson('fork-8.0.18-14', draft: null)]), isNull);
      expect(choose([releaseJson('fork-8.0.18-14', prerelease: 'false')]), isNull);
    });

    test('an answer that is no list has no release', () {
      for (Object? answer in [null, 1, 'text', true, <String, Object?>{}, {'message': 'API rate limit exceeded'}, releaseJson('fork-8.0.18-14')]) {
        expect(choose(answer), isNull, reason: '$answer');
      }
      expect(choose([]), isNull);
    });

    test('broken entries are skipped', () {
      List<Object?> broken = [
        null, 1, 'fork-8.0.18-99', [releaseJson('fork-8.0.18-99')], <String, Object?>{}, {1: 2}, //
        {...releaseJson('fork-8.0.18-99'), 'tag_name': 99},
        {...releaseJson('fork-8.0.18-99')}..remove('tag_name'),
        {...releaseJson('fork-8.0.18-99')}..remove('assets'),
        for (Object? assets in [null, 1, 'a.apk', {'name': 'a.apk'}, [], [null, 1, 'a.apk', ['a.apk'], {}, {'name': null}, {'name': 5}]])
          {...releaseJson('fork-8.0.18-99'), 'assets': assets},
        releaseJson('fork-8.0.18-${'9' * 30}'),
      ];
      expect(choose(broken), isNull);
      expect(choose([...broken, releaseJson('fork-8.0.18-14'), ...broken]), 'fork-8.0.18-14');
    });

    test('thousands of entries', () {
      List<Object?> answer = [for (int run = 1; run <= 20000; run++) releaseJson('fork-8.0.18-$run')];
      expect(choose(answer), 'fork-8.0.18-20000');
    });
  });

  group('platform', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    for (TargetPlatform target in TargetPlatform.values) {
      ForkPlatform? expected = {TargetPlatform.android: ForkPlatform.android, TargetPlatform.iOS: ForkPlatform.ios}[target];
      test('on ${target.name} it is ${expected?.name}', () {
        debugDefaultTargetPlatformOverride = target;
        expect(ForkPlatform.current(), expected);
      });
    }
  });
}
