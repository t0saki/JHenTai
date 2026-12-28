import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/isolate_service.dart';

/// Records what would have been sent, and answers without touching the network.
class _RecordingAdapter implements HttpClientAdapter {
  String? contentType;
  String body = '';

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    contentType = options.headers[Headers.contentTypeHeader]?.toString();
    final List<int> bytes = await requestStream?.expand((chunk) => chunk).toList() ?? [];
    body = latin1.decode(bytes);
    return ResponseBody.fromString('ok', 200);
  }

  @override
  void close({bool force = false}) {}
}

/// Parsers run in an isolate, so this must not capture anything from the tests.
Object? _ignoreResponse(Headers headers, dynamic data) => null;

void main() {
  const String url = 'https://e-hentai.org/archiver.php?gid=1&token=abc';

  final _RecordingAdapter adapter = _RecordingAdapter();

  /// The default is the opposite of what the JSON API needs, because Dio would imply JSON for a Map by itself.
  final EHRequest request = EHRequest()
    ..dioForTesting = (Dio(BaseOptions(contentType: Headers.formUrlEncodedContentType))..httpClientAdapter = adapter);

  setUpAll(() => isolateService.doInitBean());

  /// E-Hentai's web pages only read form data, and silently ignore JSON.
  void expectForm(String body) {
    expect(adapter.contentType, startsWith(Headers.formUrlEncodedContentType));
    expect(adapter.body, body);
  }

  /// The JSON API must not depend on the content type Dio implies for a Map.
  void expectJson(Map<String, dynamic> body) {
    expect(adapter.contentType, startsWith(Headers.jsonContentType));
    expect(jsonDecode(adapter.body), body);
  }

  test('H@H download is sent as form data', () async {
    await request.requestHHDownload(url: url, resolution: 'org');
    expectForm('hathdl_xres=org');
  });

  test('cancel archive is sent as form data', () async {
    await request.requestCancelArchive(url: url);
    expectForm('invalidate_sessions=1');
  });

  test('reset image limit is sent as form data', () async {
    await request.requestResetImageLimit();
    expectForm('reset_imagelimit=Reset+Quota');
  });

  test('rate gallery is sent as JSON', () async {
    await request.requestSubmitRating(1, 'abc', 2, 'key', 9, _ignoreResponse);
    expectJson({'apikey': 'key', 'apiuid': 2, 'gid': 1, 'method': 'rategallery', 'rating': 9, 'token': 'abc'});
  });

  test('vote tag is sent as JSON', () async {
    await request.voteTag(1, 'abc', 2, 'key', 'female:glasses', true);
    expectJson({'apikey': 'key', 'apiuid': 2, 'gid': 1, 'method': 'taggallery', 'token': 'abc', 'vote': 1, 'tags': 'female:glasses'});
  });

  test('vote comment is sent as JSON', () async {
    await request.voteComment(1, 'abc', 2, 'key', 3, false);
    expectJson({'apikey': 'key', 'apiuid': 2, 'gid': 1, 'method': 'votecomment', 'token': 'abc', 'comment_vote': -1, 'comment_id': 3});
  });

  test('tag suggestion is sent as JSON', () async {
    await request.requestTagSuggestion('glasses', _ignoreResponse);
    expectJson({'method': 'tagsuggest', 'text': 'glasses'});
  });

  test('image search uploads the file as multipart', () async {
    final Directory directory = Directory.systemTemp.createTempSync();
    addTearDown(() => directory.deleteSync(recursive: true));
    final File image = File('${directory.path}/cover.jpg')..writeAsStringSync('image-bytes');

    /// A real search answers with a redirect, so the fake 200 is reported as an error.
    await expectLater(
      request.requestLookup(imagePath: image.path, imageName: 'cover.jpg', parser: (_, __) => null),
      throwsA(isA<EHSiteException>()),
    );

    expect(adapter.contentType, startsWith(Headers.multipartFormDataContentType));
    expect(adapter.body, contains('name="sfile"; filename="cover.jpg"'));
    expect(adapter.body, contains('image-bytes'));
  });
}
