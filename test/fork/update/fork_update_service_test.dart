import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/update/fork_release.dart';
import 'package:jhentai/src/fork/update/fork_update_dialog.dart';
import 'package:jhentai/src/fork/update/fork_update_service.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/network/eh_cache_manager.dart';
import 'package:jhentai/src/network/eh_cookie_manager.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/schedule_service.dart';
import 'package:jhentai/src/setting/advanced_setting.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../filter_test_util.dart';
import '../recommend/recommend_ui_test_util.dart';
import 'fork_update_test_util.dart';

/// Keeps what is logged at info, the level of upstream for a check that failed
class _InfoLog extends SilentLog {
  final List<String> infos = [];

  @override
  void info(Object msg, [bool withStack = false]) => infos.add('$msg');
}

class _NoTimer implements Timer {
  @override
  bool get isActive => false;

  @override
  int get tick => 0;

  @override
  void cancel() {}
}

DioException _refused(String url) {
  RequestOptions options = RequestOptions(path: url);
  return DioException.badResponse(statusCode: 403, requestOptions: options, response: Response(requestOptions: options, statusCode: 403));
}

void main() {
  setUpWithoutDatabase();

  late _InfoLog infoLog;
  LogService originalLog = log;

  setUp(() {
    log = infoLog = _InfoLog();
    advancedSetting.enableCheckUpdate.value = true;
    PackageInfo.setMockInitialValues(appName: 'app', packageName: 'app', version: '8.0.18', buildNumber: '348', buildSignature: '');
  });
  tearDown(() {
    log = originalLog;
    advancedSetting.enableCheckUpdate.value = true;
    Get.reset();
  });

  /// Everything the service asked for, in order
  late List<String> asked;
  setUp(() => asked = []);

  /// [list], [location] and [isFileThere]: the answers, or an error to throw
  ForkUpdateService buildService({
    String build = '13',
    String repository = repository,
    ForkPlatform? platform = ForkPlatform.android,
    Object? list = const [],
    Object? location,
    Object isFileThere = false,
  }) {
    Future<T> answer<T>(String what, Object? value) async {
      asked.add(what);
      return value is Exception || value is Error ? throw value! : value as T;
    }

    return ForkUpdateService(
      build: build,
      repository: repository,
      currentPlatform: () => platform,
      fetchJson: (url) => answer('list $url', list),
      fetchRedirect: (url) => answer('redirect $url', location),
      hasFile: (url) => answer('file $url', isFileThere),
    );
  }

  /// The dialog after a check, null if there is none
  Future<ForkUpdateDialog?> check(WidgetTester tester, ForkUpdateService service) async {
    await tester.pumpWidget(GetMaterialApp(translations: LocaleText(), locale: const Locale('en', 'US'), home: const Scaffold()));
    await service.check();
    await tester.pumpAndSettle();
    Finder dialog = find.byType(ForkUpdateDialog);
    return dialog.evaluate().isEmpty ? null : tester.widget<ForkUpdateDialog>(dialog);
  }

  final List<Object?> update = [releaseJson('fork-8.0.19-14')];

  testWidgets('shows a newer release', (tester) async {
    ForkUpdateDialog? dialog = await check(tester, buildService(list: update));
    expect(dialog?.release.tag, 'fork-8.0.19-14');
    expect(dialog?.repository, repository);
    expect(find.text('8.0.18 (13)'), findsOneWidget);
    expect(find.text('8.0.19 (14)'), findsOneWidget);
    expect(asked, ['list $listUrl']);
  });

  testWidgets('says nothing if there is none', (tester) async {
    expect(await check(tester, buildService(list: [releaseJson('fork-8.0.19-13')])), isNull);

    /// An answer without an update is an answer
    expect(asked, ['list $listUrl']);
  });

  testWidgets('asks nothing if the user does not want it', (tester) async {
    advancedSetting.enableCheckUpdate.value = false;
    expect(await check(tester, buildService(list: update)), isNull);
    expect(asked, isEmpty);
  });

  for (String build in ['', '0', '000', '-13', '+13', ' 13', '1.5', '0x10', 'abc', '9' * 10]) {
    testWidgets('asks nothing in a build with the number "$build"', (tester) async {
      expect(await check(tester, buildService(build: build, list: update)), isNull);
      expect(asked, isEmpty);
    });
  }

  for (String repository in ['', 'app', 'someone/', '/app', 'someone/app/releases', 'someone/app?x=', 'some one/app', 'someone/app\n', '@evil/app']) {
    testWidgets('asks nothing in a build of the repository "${repository.trim()}"', (tester) async {
      expect(await check(tester, buildService(repository: repository, list: update)), isNull);
      expect(asked, isEmpty);
    });
  }

  testWidgets('asks nothing on a platform without releases', (tester) async {
    expect(await check(tester, buildService(platform: null, list: update)), isNull);
    expect(asked, isEmpty);
  });

  for (var (TargetPlatform target, String? tag) in [
    (TargetPlatform.android, 'fork-8.0.19-14'),
    (TargetPlatform.iOS, 'fork-8.0.19-15'),
    (TargetPlatform.linux, null),
  ]) {
    testWidgets('finds out the platform by itself', (tester) async {
      List<Object?> list = [
        releaseJson('fork-8.0.19-14', assets: [apkOf('fork-8.0.19-14')]),
        releaseJson('fork-8.0.19-15', assets: [ipaOf('fork-8.0.19-15')]),
      ];
      ForkUpdateService service = ForkUpdateService(build: '13', repository: repository, fetchJson: (url) async => list);
      expect((await check(tester, service))?.release.tag, tag);
    }, variant: TargetPlatformVariant.only(target));
  }

  testWidgets('asks nothing in a build that was not made by CI', (tester) async {
    expect(await check(tester, ForkUpdateService(currentPlatform: () => ForkPlatform.android, fetchJson: (url) async => asked.add(url))), isNull);
    expect(asked, isEmpty);
  });

  testWidgets('a dismissed release stays away, the next one does not', (tester) async {
    await localConfigService.write(configKey: ConfigEnum.dismissVersion, value: 'fork-8.0.19-14');
    expect(await check(tester, buildService(list: update)), isNull);
    expect((await check(tester, buildService(list: [...update, releaseJson('fork-8.0.19-15')])))?.release.tag, 'fork-8.0.19-15');
  });

  testWidgets('a dismissed version of upstream does not matter', (tester) async {
    await localConfigService.write(configKey: ConfigEnum.dismissVersion, value: 'v8.0.19');
    expect(await check(tester, buildService(list: update)), isNotNull);
  });

  group('without the API', () {
    const String location = 'https://github.com/$repository/releases/tag/fork-8.0.19-14';
    const String apk = 'https://github.com/$repository/releases/download/fork-8.0.19-14/JHenTai-fork-8.0.19-14-arm64-v8a.apk';
    const String ipa = 'https://github.com/$repository/releases/download/fork-8.0.19-14/JHenTai-fork-8.0.19-14-unsigned.ipa';

    for (Object? list in [_refused(listUrl), TypeError(), null, 'a login page', {'message': 'API rate limit exceeded'}]) {
      testWidgets('the website is asked instead: ${list.runtimeType}', (tester) async {
        expect((await check(tester, buildService(list: list, location: location, isFileThere: true)))?.release.tag, 'fork-8.0.19-14');
        expect(asked, ['list $listUrl', 'redirect $latestUrl', 'file $apk']);
      });
    }

    testWidgets('the file has to be the one of the platform', (tester) async {
      expect(await check(tester, buildService(platform: ForkPlatform.ios, list: null, location: location, isFileThere: false)), isNull);
      expect(asked.last, 'file $ipa');
    });

    testWidgets('the own release is no update', (tester) async {
      expect(await check(tester, buildService(build: '14', list: null, location: location, isFileThere: true)), isNull);
      expect(asked, hasLength(2));
    });

    testWidgets('a dismissed release stays away', (tester) async {
      await localConfigService.write(configKey: ConfigEnum.dismissVersion, value: 'fork-8.0.19-14');
      expect(await check(tester, buildService(list: null, location: location, isFileThere: true)), isNull);
    });

    for (String? location in [null, '', '/', 'https://github.com/$repository/releases', 'https://example.com/login?next=%FF', '$location/', '$location?x']) {
      testWidgets('a redirect to no release of the fork: $location', (tester) async {
        expect(await check(tester, buildService(list: null, location: location, isFileThere: true)), isNull);
        expect(asked, hasLength(2));
      });
    }

    testWidgets('gives up quietly if that fails too', (tester) async {
      for (Object error in [_refused(latestUrl), StateError('secret')]) {
        expect(await check(tester, buildService(list: error, location: error)), isNull);
        expect(await check(tester, buildService(list: error, location: location, isFileThere: error)), isNull);
      }
      expect(infoLog.infos.last, 'check update of the fork failed: StateError');
      expect(infoLog.infos, contains('check update of the fork failed: badResponse, status: 403'));
      expect(infoLog.errors, isEmpty);
    });
  });

  test('does not throw if there is no app to show a dialog in', () async {
    await buildService(list: update).check();
    expect(infoLog.infos.last, startsWith('check update of the fork failed'));
  });

  group('requests', () {
    late FakeGithub github;
    late EHCookieManager cookieManager;
    EHRequest originalRequest = ehRequest;

    setUp(() {
      github = FakeGithub();
      cookieManager = EHCookieManager(localConfigService)..cookies.add(Cookie('ipb_pass_hash', 'secret'));
      ehRequest = EHRequest()
        ..dioForTesting = (Dio()
          ..httpClientAdapter = github
          ..interceptors.add(cookieManager));
    });
    tearDown(() => ehRequest = originalRequest);

    const ForkUpdateService service = ForkUpdateService();
    const String fileUrl = 'https://github.com/$repository/releases/download/fork-8.0.19-14/JHenTai-fork-8.0.19-14-arm64-v8a.apk';

    ResponseBody json(Object? body, [int status = 200]) => ResponseBody.fromString(jsonEncode(body), status, headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });

    ResponseBody redirect(String location) => ResponseBody.fromString('<html></html>', 302, headers: {
          'location': [location],
          'set-cookie': ['igneous=github; path=/'],
        });

    test('the list is decoded', () async {
      github.answers[listUrl] = () => json(update);
      expect(await service.fetchJson(listUrl), update);
      expect(github.asked, ['GET $listUrl']);
    });

    for (var (String name, String url, Future<Object?> Function(String url) ask, ResponseBody Function() answer, Object? result) in [
      ('the list', listUrl, service.fetchJson, () => json(update), update),
      ('the redirect', latestUrl, service.fetchRedirect, () => redirect(fileUrl), fileUrl),
      ('the file', fileUrl, service.hasFile, () => redirect(fileUrl), true),
    ]) {
      test('three attempts for $name, like upstream', () async {
        github.answers[url] = () => github.requests.length < 3 ? json({'message': 'busy'}, 503) : answer();
        expect(await ask(url), result);
        expect(github.requests, hasLength(3));

        github.requests.clear();
        github.answers[url] = () => json({'message': 'API rate limit exceeded'}, 403);
        await expectLater(ask(url), throwsA(isA<DioException>()));
        expect(github.requests, hasLength(3));
      });
    }

    test('a redirect is read, not followed', () async {
      github.answers[latestUrl] = () => redirect('https://github.com/$repository/releases/tag/fork-8.0.19-14');
      expect(await service.fetchRedirect(latestUrl), 'https://github.com/$repository/releases/tag/fork-8.0.19-14');
      expect(github.asked, ['GET $latestUrl']);
      expect(github.requests.single.followRedirects, isFalse);
    });

    test('a page instead of a redirect is a failure', () async {
      github.answers[latestUrl] = () => ResponseBody.fromString('<html></html>', 200);
      await expectLater(service.fetchRedirect(latestUrl), throwsA(isA<DioException>()));
    });

    test('a file is asked for, not downloaded', () async {
      github.answers[fileUrl] = () => redirect('https://release-assets.githubusercontent.com/file');
      expect(await service.hasFile(fileUrl), isTrue);
      expect(github.asked, ['HEAD $fileUrl']);
      expect(github.requests.single.followRedirects, isFalse);
    });

    test('a file that is not there, and one nobody knows about', () async {
      expect(await service.hasFile(fileUrl), isFalse);
      expect(github.requests, hasLength(1));

      github.answers[fileUrl] = () => ResponseBody.fromString('', 500);
      await expectLater(service.hasFile(fileUrl), throwsA(isA<DioException>()));
    });

    test('nothing of the session goes to GitHub, and nothing of GitHub into the session or the cache', () async {
      github.answers[listUrl] = () => json(update);
      github.answers[latestUrl] = () => redirect(latestUrl);
      github.answers[fileUrl] = () => redirect(fileUrl);
      await service.fetchJson(listUrl);
      await service.fetchRedirect(latestUrl);
      await service.hasFile(fileUrl);

      expect(github.requests, hasLength(3));
      for (RequestOptions request in github.requests) {
        expect('${request.headers}'.toLowerCase(), allOf(isNot(contains('cookie')), isNot(contains('secret')), isNot(contains('referer'))));

        /// Without options of its own a request follows the policy of the app, which is not to use the cache
        expect(CacheOptions.fromExtra(request), isNull, reason: '${request.uri}');
      }
      expect(cookieManager.cookies.map((cookie) => cookie.name), ['nw', 'datatags', 'ipb_pass_hash']);

      /// The interceptor does work: it adds the cookies for the site itself. The answer is a fake one, too.
      github.answers['https://e-hentai.org/'] = () => ResponseBody.fromString('ok', 200);
      await ehRequest.get<Response>(url: 'https://e-hentai.org/');
      expect('${github.requests.last.headers}', contains('ipb_pass_hash=secret'));
    });

    test('the app runs this check, and never the one of upstream', () async {
      expect(forkUpdateService, same(const ForkUpdateService()));
      ForkUpdateService originalService = forkUpdateService;
      addTearDown(() => forkUpdateService = originalService);
      forkUpdateService = buildService();

      Map<Duration, List<void Function()>> timers = {};
      bool isStarting = true;
      await runZoned(
        () => ScheduleService().doAfterBeanReady(),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            /// The check runs in this zone, too, and a request needs timers that work
            if (!isStarting) {
              return parent.createTimer(zone, duration, callback);
            }
            timers.putIfAbsent(duration, () => []).add(callback);
            return _NoTimer();
          },
          createPeriodicTimer: (self, parent, zone, period, callback) => _NoTimer(),
        ),
      );

      isStarting = false;

      timers[const Duration(seconds: 3)]!.single();
      await pumpEventQueue();
      expect(asked, ['list $listUrl']);
      expect(github.requests, isEmpty);
    });
  });
}
