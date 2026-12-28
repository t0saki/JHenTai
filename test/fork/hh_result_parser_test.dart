import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/l18n/fork_locale_text.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

void main() {
  const String notAccepted = 'hhRequestNotAccepted';

  ({bool success, String message}) parseResult(String html) => EHSpiderParser.downloadHHPage2Result(Headers(), html);

  String page(List<String> lines) => '<html><body><div id="db">${lines.map((line) => '<p>$line</p>').join()}</div></body></html>';

  test('a queued original download is a success', () {
    const String message = 'An original resolution download has been queued for client #12345';
    expect(parseResult(page([message])), (success: true, message: message));
  });

  test('a queued resampled download is a success', () {
    const String message = 'A 1280x resolution download has been queued for client #12345';
    expect(parseResult(page([message])), (success: true, message: message));
  });

  test('a success only shows the first line, as upstream does', () {
    const String message = 'An original resolution download has been queued for client #12345';
    expect(parseResult(page([message, 'Close this window'])), (success: true, message: message));
  });

  test('a missing H@H client is a failure with the server text', () {
    const String message = 'You must have a H@H client assigned to your account to use this feature.';
    expect(parseResult(page([message])), (success: false, message: message));
  });

  test('an offline H@H client is a failure with both lines', () {
    expect(
      parseResult(page(['Your H@H client appears to be offline.', 'Turn it on, then try again.'])),
      (success: false, message: 'Your H@H client appears to be offline.\nTurn it on, then try again.'),
    );
  });

  test('an archiver page echoed back is a failure', () {
    expect(parseResult(page(['Current Funds:', '1,000 GP [?] &nbsp; 2,000 Credits [?]'])), (success: false, message: notAccepted));
  });

  test('an empty body is a failure', () {
    expect(parseResult(''), (success: false, message: notAccepted));
    expect(parseResult(page([' '])), (success: false, message: notAccepted));
  });

  test('an unknown plain text body is a failure with the server text', () {
    const String message = 'You do not have enough funds to download this archive. Obtain some Credits or GP and try again.';
    expect(parseResult(message), (success: false, message: message));
  });

  test('the generic failure message is translated', () {
    expect(ForkLocaleText.keysOf('en_US')[notAccepted], 'H@H request was not accepted by the server');
    expect(ForkLocaleText.keysOf('zh_CN')[notAccepted], 'H@H 请求未被服务器接受');
  });
}
