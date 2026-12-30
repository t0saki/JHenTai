import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/update/fork_update_dialog.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/service/local_config_service.dart';

import '../filter_test_util.dart';
import 'fork_update_test_util.dart';

void main() {
  setUpWithoutDatabase();
  tearDown(Get.reset);

  /// The arguments of every call that would have opened something
  late List<Map> opened;

  Future<void> pumpDialog(WidgetTester tester) async {
    opened = [];
    const MethodChannel channel = MethodChannel('plugins.flutter.io/url_launcher');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'launch') {
        opened.add(call.arguments as Map);
      }
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(GetMaterialApp(translations: LocaleText(), locale: const Locale('en', 'US'), home: const Text('home')));
    Get.dialog(ForkUpdateDialog(currentVersion: '8.0.18 (13)', release: releaseOf('fork-8.0.19-14'), repository: repository));
    await tester.pumpAndSettle();
  }

  Future<String?> dismissed() => localConfigService.read(configKey: ConfigEnum.dismissVersion);

  testWidgets('shows both versions', (tester) async {
    await pumpDialog(tester);
    expect(find.text('8.0.18 (13)'), findsOneWidget);
    expect(find.text('8.0.19 (14)'), findsOneWidget);
    expect(find.text('availableUpdate'.tr), findsOneWidget);
    expect('availableUpdate'.tr, isNot('availableUpdate'));
  });

  testWidgets('dismiss stores the tag and opens nothing', (tester) async {
    await pumpDialog(tester);
    await tester.tap(find.text('dismiss'.tr));
    await tester.pumpAndSettle();
    expect(find.byType(ForkUpdateDialog), findsNothing);
    expect(find.text('home'), findsOneWidget);
    expect(await dismissed(), 'fork-8.0.19-14');
    expect(opened, isEmpty);
  });

  testWidgets('check opens the page of the release in the browser and stores nothing', (tester) async {
    await pumpDialog(tester);
    await tester.tap(find.text('${'check'.tr} ->'));
    await tester.pumpAndSettle();
    expect(find.byType(ForkUpdateDialog), findsNothing);
    expect(opened.single['url'], 'https://github.com/$repository/releases/tag/fork-8.0.19-14');
    expect(opened.single['useWebView'], isFalse);
    expect(await dismissed(), isNull);
  });

  testWidgets('closing it stores nothing, so it comes back', (tester) async {
    await pumpDialog(tester);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(ForkUpdateDialog), findsNothing);
    expect(await dismissed(), isNull);
  });
}
