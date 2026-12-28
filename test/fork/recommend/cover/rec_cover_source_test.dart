import 'dart:async';
import 'dart:io';

import 'package:extended_image/extended_image.dart' show CancellationToken;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_source.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';

import '../rec_test_util.dart';

void main() {
  late FakeClock clock;
  late Map<String, Uint8List> cache;
  late List<(String url, int ms)> downloads;
  late Future<Uint8List?> Function(String url) download;
  late List<CancellationToken> tokens;
  late RecCachedCoverSource source;

  setUp(() {
    clock = FakeClock();
    DateTime start = clock.now;
    cache = {};
    downloads = [];
    tokens = [];
    download = (url) async => Uint8List.fromList([1]);
    source = RecCachedCoverSource(
      readCache: (url) async => cache[url],
      download: (url, token) {
        tokens.add(token);
        downloads.add((url, clock.now.difference(start).inMilliseconds));
        return download(url);
      },
      now: () => clock.now,
      sleep: clock.sleep,
    );
  });

  test('downloads are 400 ms apart, the cache does not wait', () async {
    await source.load('https://ehgt.org/1.webp');
    clock.now = clock.now.add(const Duration(milliseconds: 100));
    await source.load('https://ehgt.org/2.webp');
    cache['https://ehgt.org/3.webp'] = Uint8List.fromList([3]);
    expect(await source.load('https://ehgt.org/3.webp'), [3]);
    clock.now = clock.now.add(const Duration(seconds: 1));
    await source.load('https://ehgt.org/4.webp');
    expect(downloads, [('https://ehgt.org/1.webp', 0), ('https://ehgt.org/2.webp', 400), ('https://ehgt.org/4.webp', 1400)]);
  });

  test('uses the host the image widget uses, for the cache as well', () async {
    expect(RecCachedCoverSource.replaceExHost('https://s.exhentai.org/w/1/a.webp'), 'https://ehgt.org/w/1/a.webp');
    expect(RecCachedCoverSource.replaceExHost('https://ehgt.org/w/1/a.webp'), 'https://ehgt.org/w/1/a.webp');

    cache['https://ehgt.org/a.webp'] = Uint8List.fromList([9]);
    expect(await source.load('https://s.exhentai.org/a.webp'), [9]);
    await source.load('https://s.exhentai.org/b.webp');
    expect(downloads.single.$1, 'https://ehgt.org/b.webp');
  });

  test('nothing, an empty answer and an error are errors', () async {
    download = (_) async => null;
    await expectLater(source.load('https://ehgt.org/1.webp'), throwsStateError);
    download = (_) async => Uint8List(0);
    await expectLater(source.load('https://ehgt.org/1.webp'), throwsStateError);
    download = (_) async => throw const FormatException();
    await expectLater(source.load('https://ehgt.org/1.webp'), throwsFormatException);
  });

  test('a download that never ends times out', () async {
    CancellationToken? given;
    source = RecCachedCoverSource(
      readCache: (_) async => null,
      download: (_, token) {
        given = token;
        return Completer<Uint8List?>().future;
      },
      timeout: const Duration(milliseconds: 10),
    );
    await expectLater(source.load('https://ehgt.org/1.webp'), throwsA(isA<TimeoutException>()));
    expect(given!.isCanceled, isTrue);
  });

  test('a cancellation does not wait for the pause or the download', () async {
    RecCancelToken token = RecCancelToken();
    download = (_) => Completer<Uint8List?>().future;
    Future<void> stopped = expectLater(source.load('https://ehgt.org/1.webp', cancelToken: token), throwsStop(RecStopReason.cancelled));
    await pumpEventQueue();
    expect(downloads, hasLength(1));
    expect(tokens.single.isCanceled, isFalse);
    token.cancel();
    await stopped;
    expect(tokens.single.isCanceled, isTrue);

    source = RecCachedCoverSource(
      readCache: (_) async => null,
      download: (url, _) async => Uint8List.fromList([1]),
      now: () => clock.now,
      sleep: (_) => Completer<void>().future,
    );
    token = RecCancelToken();
    await source.load('https://ehgt.org/1.webp', cancelToken: token);
    stopped = expectLater(source.load('https://ehgt.org/2.webp', cancelToken: token), throwsStop(RecStopReason.cancelled));
    await pumpEventQueue();
    token.cancel();
    await stopped;
  });

  group('the real cache and network', () {
    late HttpServer server;
    late Directory temp;
    late int connections;
    late void Function(HttpRequest request) answer;
    HttpOverrides? overrides;

    setUp(() async {
      /// The test binding answers every request itself
      TestWidgetsFlutterBinding.ensureInitialized();
      overrides = HttpOverrides.current;
      HttpOverrides.global = null;

      temp = Directory.systemTemp.createTempSync('jhentai_rec_cover_cache_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => temp.path);

      connections = 0;
      answer = (request) => request.response
        ..add([1, 2, 3])
        ..close();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        connections++;
        answer(request);
      });
      source = RecCachedCoverSource();
    });
    tearDown(() async {
      HttpOverrides.global = overrides;
      await server.close(force: true);
      temp.deleteSync(recursive: true);
    });

    String url(String name) => 'http://127.0.0.1:${server.port}/$name';

    test('what was downloaded is found in the cache by its path', () async {
      expect(await source.load(url('a.webp')), [1, 2, 3]);
      File cached = temp.listSync(recursive: true).whereType<File>().single;
      expect(await source.load(url('a.webp')), [1, 2, 3]);
      expect(connections, 1);

      /// The package takes any file whose name ends with the right one, listing all of them
      cached.renameSync('${cached.parent.path}/x${cached.uri.pathSegments.last}');
      await source.load(url('a.webp'));
      expect(connections, 2);
    });

    test('a broken connection is not tried again', () async {
      answer = (request) async => (await request.response.detachSocket(writeHeaders: false)).destroy();
      await expectLater(source.load(url('b.webp')), throwsStateError);
      await Future.delayed(const Duration(milliseconds: 500));
      expect(connections, 1);
    });
  });
}
