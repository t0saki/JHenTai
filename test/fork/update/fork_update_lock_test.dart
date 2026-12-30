import 'dart:async';

import 'package:extended_image/extended_image.dart' show keyToMd5;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/update/fork_release.dart';
import 'package:jhentai/src/fork/update/fork_update_dialog.dart';
import 'package:jhentai/src/fork/update/fork_update_service.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/pages/lock_page.dart';
import 'package:jhentai/src/routes/getx_router_observer.dart';
import 'package:jhentai/src/routes/routes.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/security_setting.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:jhentai/src/widget/app_manager.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../filter_test_util.dart';
import '../recommend/recommend_ui_test_util.dart';
import 'fork_update_test_util.dart';

/// Runs [onRead] while a value is read
class _InterruptedLocalConfigService extends InMemoryLocalConfigService {
  void Function()? onRead;

  @override
  Future<String?> read({required ConfigEnum configKey, String subConfigKey = LocalConfigService.defaultSubConfigKey}) {
    onRead?.call();
    onRead = null;
    return super.read(configKey: configKey, subConfigKey: subConfigKey);
  }
}

void main() {
  setUpWithoutDatabase();

  LogService originalLog = log;
  SecuritySetting originalSecuritySetting = securitySetting;

  setUp(() {
    log = SilentLog();
    securitySetting = SecuritySetting()..encryptedPassword.value = keyToMd5('1234');
    PackageInfo.setMockInitialValues(appName: 'app', packageName: 'app', version: '8.0.18', buildNumber: '348', buildSignature: '');
  });
  tearDown(() {
    log = originalLog;
    securitySetting = originalSecuritySetting;
    Get.reset();
  });

  final Finder lock = find.byType(LockPage);
  final Finder home = find.text('home');
  final Finder dialog = find.byType(ForkUpdateDialog);

  /// The app as main.dart builds it, as far as the lock is concerned
  Future<void> start(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(GetMaterialApp(
      translations: LocaleText(),
      locale: const Locale('en', 'US'),
      initialRoute: securitySetting.enablePasswordAuth.isTrue || securitySetting.enableBiometricAuth.isTrue ? Routes.lock : Routes.home,
      getPages: [
        GetPage(name: Routes.home, page: () => const Scaffold(body: Text('home'))),
        Routes.pages.firstWhere((page) => page.name == Routes.lock),
      ],
      navigatorObservers: [GetXRouterObserver(), FullScreenPageObserver()],
      builder: (context, child) => AppManager(child: child!),
    ));
    await tester.pumpAndSettle();
  }

  /// The check goes on while the app is locked, so it can't be awaited
  Future<void> check(WidgetTester tester) async {
    unawaited(ForkUpdateService(
      build: '13',
      repository: repository,
      currentPlatform: () => ForkPlatform.android,
      fetchJson: (url) async => [releaseJson('fork-8.0.19-14')],
    ).check());
    await tester.pumpAndSettle();
  }

  Future<void> enterPin(WidgetTester tester) async {
    await tester.enterText(find.byType(EditableText), '1234');
    await tester.pumpAndSettle();
  }

  /// Until the check has looked again
  Future<void> waitForCheck(WidgetTester tester) async {
    await tester.pump(ForkUpdateService.lockPollInterval);
    await tester.pumpAndSettle();
  }

  /// Leaves the app for long enough to be locked, and comes back
  Future<void> leaveAndReturn(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();

    /// It is compared with the real time, which doesn't pass in a test
    dynamic appManager = tester.state(find.byType(AppManager));
    appManager.lastInactiveTime = DateTime.now().subtract(const Duration(seconds: 5));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
  }

  Future<String?> dismissed() => localConfigService.read(configKey: ConfigEnum.dismissVersion);

  testWidgets('with a PIN the dialog waits until the app is unlocked', (tester) async {
    securitySetting.enablePasswordAuth.value = true;
    await start(tester);
    await check(tester);
    await tester.pump(const Duration(minutes: 1));
    expect(lock, findsOneWidget);
    expect(dialog, findsNothing);

    await enterPin(tester);
    expect(lock, findsNothing);
    expect(home, findsOneWidget);

    await waitForCheck(tester);
    expect(dialog, findsOneWidget);

    await tester.tap(find.text('dismiss'.tr));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(home, findsOneWidget);
    expect(await dismissed(), 'fork-8.0.19-14');
  });

  testWidgets('with biometrics the dialog waits until the app is unlocked', (tester) async {
    Completer<bool> authentication = Completer();
    const MethodChannel channel = MethodChannel('plugins.flutter.io/local_auth');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => call.method == 'authenticate' ? authentication.future : null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    securitySetting.enableBiometricAuth.value = true;
    await start(tester);
    await check(tester);
    await tester.pump(const Duration(minutes: 1));
    expect(lock, findsOneWidget);
    expect(dialog, findsNothing);

    authentication.complete(true);
    await tester.pumpAndSettle();
    expect(lock, findsNothing);
    expect(home, findsOneWidget);

    await waitForCheck(tester);
    expect(dialog, findsOneWidget);
  });

  testWidgets('a release that is dismissed while the app is locked stays away', (tester) async {
    securitySetting.enablePasswordAuth.value = true;
    await start(tester);
    await check(tester);
    await localConfigService.write(configKey: ConfigEnum.dismissVersion, value: 'fork-8.0.19-14');
    await enterPin(tester);
    await waitForCheck(tester);
    expect(home, findsOneWidget);
    expect(dialog, findsNothing);
  });

  testWidgets('gives up if the app stays locked', (tester) async {
    securitySetting.enablePasswordAuth.value = true;
    await start(tester);
    await check(tester);
    await tester.pump(ForkUpdateService.maxLockWait);

    await enterPin(tester);
    expect(home, findsOneWidget);
    await waitForCheck(tester);
    expect(dialog, findsNothing);

    /// The test would fail if there was still a timer
  });

  group('when the app comes back', () {
    setUp(() {
      securitySetting.enableBlur.value = true;
      securitySetting.enableAuthOnResume.value = true;
    });

    /// The start itself is not locked here, the lock is only set up afterwards
    Future<void> startUnlocked(WidgetTester tester) async {
      await start(tester);
      securitySetting.enablePasswordAuth.value = true;
      expect(home, findsOneWidget);
    }

    testWidgets('the dialog waits for the lock, too', (tester) async {
      await startUnlocked(tester);
      await leaveAndReturn(tester);
      expect(lock, findsOneWidget);

      await check(tester);
      await tester.pump(const Duration(minutes: 1));
      expect(dialog, findsNothing);

      await enterPin(tester);
      expect(lock, findsNothing);
      expect(home, findsOneWidget);
      await waitForCheck(tester);
      expect(dialog, findsOneWidget);
    });

    testWidgets('a lock above the open dialog can be unlocked, however often', (tester) async {
      await startUnlocked(tester);
      await check(tester);
      expect(dialog, findsOneWidget);

      for (int i = 0; i < 2; i++) {
        await leaveAndReturn(tester);
        expect(lock, findsOneWidget);
        expect(dialog.hitTestable(), findsNothing);

        await enterPin(tester);
        expect(lock, findsNothing);
        expect(dialog.hitTestable(), findsOneWidget);
      }

      await tester.tap(find.text('dismiss'.tr));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(home, findsOneWidget);
      expect(await dismissed(), 'fork-8.0.19-14');

      await leaveAndReturn(tester);
      expect(lock, findsOneWidget);
      await enterPin(tester);
      expect(lock, findsNothing);
      expect(home, findsOneWidget);
    });

    testWidgets('a lock that comes up just before the dialog is noticed', (tester) async {
      _InterruptedLocalConfigService config = _InterruptedLocalConfigService();
      localConfigService = config;
      await startUnlocked(tester);

      config.onRead = () => toRoute(Routes.lock);
      await check(tester);
      expect(config.onRead, isNull);
      expect(lock, findsOneWidget);
      expect(dialog, findsNothing);

      await enterPin(tester);
      await waitForCheck(tester);
      expect(lock, findsNothing);
      expect(dialog, findsOneWidget);
    });
  });
}
