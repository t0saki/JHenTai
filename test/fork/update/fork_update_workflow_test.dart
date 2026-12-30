import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/update/fork_update_service.dart';

void main() {
  test('CI passes what the app reads, in the build of either platform', () {
    /// A command goes on in the next line after a backslash
    String workflow = File('.github/workflows/fork_android.yml').readAsStringSync().replaceAll(RegExp(r'\\\n\s*'), '');

    Map<String, Map<String, String>> definesOfBuilds = {
      for (RegExpMatch build in RegExp(r'^ *flutter build (\w+) .*$', multiLine: true).allMatches(workflow))
        build[1]!: {
          for (RegExpMatch define in RegExp(r'--dart-define[= ](\w+)=(\S*)').allMatches(build[0]!)) define[1]!: define[2]!,
        },
    };

    const Map<String, String> expected = {
      ForkUpdateService.buildDefine: r'"$GITHUB_RUN_NUMBER"',
      ForkUpdateService.repositoryDefine: r'"$GITHUB_REPOSITORY"',
    };
    expect(definesOfBuilds, {'apk': expected, 'ios': expected});
  });
}
