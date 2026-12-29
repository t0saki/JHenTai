import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_download.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/setting/network_setting.dart';
import 'package:path/path.dart' as p;

import '../../filter_test_util.dart';
import '../rec_test_util.dart';
import 'rec_cover_test_util.dart';

const String _token = 'hf_secretToken123';

/// Two servers in one: the site with the models, and the one it redirects to
void main() {
  setUpLog();
  setUpCoverSettings();

  final List<int> content = List.generate(300000, (i) => i % 251);

  late HttpServer site;
  late HttpServer storage;
  late List<HttpRequest> siteRequests;
  late List<HttpRequest> storageRequests;
  late FutureOr<void> Function(HttpRequest request) onSite;
  late FutureOr<void> Function(HttpRequest request) onStorage;
  late Directory dir;
  late RecCoverDownloader downloader;
  NetworkSetting originalNetworkSetting = networkSetting;

  String origin(HttpServer server) => 'http://127.0.0.1:${server.port}';

  Future<void> send(HttpRequest request, List<int> bytes) async {
    request.response.contentLength = bytes.length;
    request.response.add(bytes);
    await request.response.close();
  }

  Future<void> redirect(HttpRequest request, String location) async {
    request.response.statusCode = HttpStatus.found;
    request.response.headers
      ..set(HttpHeaders.locationHeader, location)
      ..set(HttpHeaders.setCookieHeader, 'session=1');
    await request.response.close();
  }

  Future<void> answer(HttpRequest request, int status) async {
    request.response.statusCode = status;
    request.response.write('no');
    await request.response.close();
  }

  RecCoverModelSpec buildSpec({String? url, List<int>? expected}) {
    List<int> bytes = expected ?? content;
    return RecCoverModelSpec(
      id: 'downloaded',
      description: '',
      fileSize: bytes.length,
      origin: RecCoverModelOrigin(url: url ?? '${origin(site)}/model.onnx', sha256: '${sha256.convert(bytes)}', page: '', needsToken: true),
      inputSize: 2,
      mean: const [0, 0, 0],
      std: const [1, 1, 1],
      dimension: 3,
      inputName: '',
      outputName: '',
      openDimensions: const {},
      int8Scale: 254,
      selfTestImageAsset: 'image',
      selfTestVectorAsset: 'vector',
    );
  }

  setUp(() async {
    networkSetting = NetworkSetting();
    networkSetting.proxyType.value = JProxyType.direct;
    dir = Directory.systemTemp.createTempSync('jhentai_rec_cover_download_');
    siteRequests = [];
    storageRequests = [];
    onSite = (request) => send(request, content);
    onStorage = (request) => send(request, content);
    site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    storage = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    site.listen((request) {
      siteRequests.add(request);
      onSite(request);
    });
    storage.listen((request) {
      storageRequests.add(request);
      onStorage(request);
    });
    downloader = RecCoverDownloader(
      createClient: () => RecCoverDownloader.createDownloadClient(systemProxyAddress: () => ''),
      tokenOrigin: origin(site),
      timeout: const Duration(seconds: 5),
    );
  });
  tearDown(() async {
    networkSetting = originalNetworkSetting;
    await site.close(force: true);
    await storage.close(force: true);
    dir.deleteSync(recursive: true);
  });

  group('downloader', () {
    late File target;
    setUp(() => target = File(p.join(dir.path, 'target')));

    Future<void> download({RecCoverModelSpec? spec, String? token, RecCancelToken? cancelToken, RecProgressCallback? onProgress}) =>
        downloader.download(spec ?? buildSpec(), target, token: token, cancelToken: cancelToken, onProgress: onProgress);

    /// None of the errors may tell the token
    Future<void> expectFailure(RecCoverDownloadError reason, {String? message, String? token, RecCoverModelSpec? spec}) async {
      await expectLater(
        download(token: token, spec: spec),
        throwsA(
          isA<RecCoverDownloadException>()
              .having((e) => e.reason, 'reason', reason)
              .having((e) => '$e', 'text', allOf(contains(message ?? ''), isNot(contains(_token)), isNot(contains('signature')))),
        ),
      );
      expect(target.existsSync(), isFalse);
    }

    test('writes the file and tells the progress', () async {
      List<RecSyncProgress> progress = [];
      await download(onProgress: progress.add);
      expect(target.readAsBytesSync(), content);
      expect([progress.first, progress.last], [(done: 0, total: 300000), (done: 300000, total: 300000)]);
      expect(progress.length, lessThanOrEqualTo(101));
      expect(siteRequests.single.headers.value(HttpHeaders.authorizationHeader), isNull);
      expect(siteRequests.single.cookies, isEmpty);
    });

    test('the token goes to its site only, not to where that redirects', () async {
      onSite = (request) => redirect(request, '${origin(storage)}/file?signature=1');
      await download(token: _token);
      expect(target.readAsBytesSync(), content);
      expect(siteRequests.single.headers.value(HttpHeaders.authorizationHeader), 'Bearer $_token');
      expect(storageRequests.single.uri.toString(), '/file?signature=1');
      expect(storageRequests.single.headers.value(HttpHeaders.authorizationHeader), isNull);
      expect(storageRequests.single.headers.value(HttpHeaders.cookieHeader), isNull);
    });

    test('a redirect within the site keeps it', () async {
      onSite = (request) => request.uri.path == '/model.onnx' ? redirect(request, '/other') : send(request, content);
      await download(token: _token);
      expect(siteRequests.map((request) => request.uri.path), ['/model.onnx', '/other']);
      expect(siteRequests.last.headers.value(HttpHeaders.authorizationHeader), 'Bearer $_token');
    });

    test('a token is not sent to another site at all', () async {
      await download(token: _token, spec: buildSpec(url: '${origin(storage)}/model.onnx'));
      expect(storageRequests.single.headers.value(HttpHeaders.authorizationHeader), isNull);
    });

    test('401 and 403 of the site are about the access, those of the storage are not', () async {
      onSite = (request) => answer(request, 401);
      await expectFailure(RecCoverDownloadError.unauthorized, message: '401', token: _token);
      onSite = (request) => answer(request, 403);
      await expectFailure(RecCoverDownloadError.forbidden, message: '403', token: _token);
      onSite = (request) => redirect(request, '${origin(storage)}/file?signature=1');
      onStorage = (request) => answer(request, 403);
      await expectFailure(RecCoverDownloadError.other, message: '403', token: _token);
      onSite = (request) => answer(request, 404);
      await expectFailure(RecCoverDownloadError.other, message: '404');
    });

    test('a text that is no token is not sent, and not repeated', () async {
      for (String token in ['$_token\nx', '$_token x', '令牌$_token']) {
        await expectFailure(RecCoverDownloadError.malformedToken, token: token);
      }
      expect(siteRequests, isEmpty);
    });

    test('only the exact site gets the token', () {
      const String huggingFace = 'https://huggingface.co';
      bool isTokenSite(String uri) => RecCoverDownloader.isSameOrigin(Uri.parse(uri), huggingFace);
      expect(RecCoverDownloader().tokenOrigin, huggingFace);
      for (String uri in ['https://huggingface.co/a/resolve/b/model.onnx', 'https://huggingface.co', 'https://HuggingFace.co:443/a']) {
        expect(isTokenSite(uri), isTrue, reason: uri);
      }
      for (String uri in [
        'http://huggingface.co/a',
        'http://huggingface.co:443/a',
        'https://huggingface.co.evil.example/a',
        'https://huggingface.co@evil.example/',
        'https://huggingface.co:444/a',
        'https://huggingface.co./a',
        'https://cdn.huggingface.co/a',
        'https://evil.example/https://huggingface.co/',
        'ftp://huggingface.co/a',
        '/a',
      ]) {
        expect(isTokenSite(uri), isFalse, reason: uri);
      }
      Uri next = RecCoverDownloader.resolveRedirect(Uri.parse('$huggingFace/a'), '//evil.example/b')!;
      expect([next.toString(), RecCoverDownloader.isSameOrigin(next, huggingFace)], ['https://evil.example/b', false]);
    });

    test('which redirects are followed', () {
      String? next(String from, String location) => RecCoverDownloader.resolveRedirect(Uri.parse(from), location)?.toString();
      expect(next('https://a.example/x/y', 'https://b.example/z?q=1'), 'https://b.example/z?q=1');
      expect(next('https://a.example/x/y', '/z'), 'https://a.example/z');
      expect(next('http://a.example/', 'https://b.example/'), 'https://b.example/');
      expect(next('http://a.example/', 'http://b.example/'), 'http://b.example/');
      for (String location in ['http://a.example/', 'http://b.example/', 'ftp://b.example/', 'file:///etc/passwd', 'data:,x']) {
        expect(next('https://a.example/', location), isNull, reason: location);
      }
    });

    test('redirects without end, or to something else than http', () async {
      onSite = (request) => redirect(request, '/again');
      await expectFailure(RecCoverDownloadError.other, message: 'Too many redirects');
      expect(siteRequests, hasLength(6));
      onSite = (request) => redirect(request, 'ftp://127.0.0.1/?signature=1');
      await expectFailure(RecCoverDownloadError.other, message: 'insecure');
    });

    test('a file of another size, broken connections and silence', () async {
      onSite = (request) => send(request, content.sublist(1));
      await expectFailure(RecCoverDownloadError.other, message: '299999 bytes instead of 300000');

      /// Without a length
      onSite = (request) async {
        request.response.add([...content, 1]);
        await request.response.close();
      };
      await expectFailure(RecCoverDownloadError.other, message: 'more than');

      onSite = (request) => redirect(request, '${origin(storage)}/file?signature=1');
      onStorage = (request) async {
        Socket socket = await request.response.detachSocket(writeHeaders: false);
        socket.write('HTTP/1.1 200 OK\r\ncontent-length: ${content.length}\r\n\r\n');
        socket.add(content.sublist(0, 1000));
        await socket.flush();
        socket.destroy();
      };
      await expectFailure(RecCoverDownloadError.other);

      downloader = RecCoverDownloader(
        createClient: () => RecCoverDownloader.createDownloadClient(systemProxyAddress: () => ''),
        tokenOrigin: origin(site),
        timeout: const Duration(milliseconds: 50),
      );
      onSite = (_) {};
      await expectFailure(RecCoverDownloadError.other, message: 'Timeout');
    });

    test('a cancellation ends it at once and deletes the file', () async {
      RecCancelToken cancelToken = RecCancelToken();
      onSite = (request) async {
        request.response.contentLength = content.length;
        request.response.add(content.sublist(0, 100000));
        await request.response.flush();
      };
      await expectLater(
        download(cancelToken: cancelToken, onProgress: (progress) => progress.done > 0 ? cancelToken.cancel() : null),
        throwsStop(RecStopReason.cancelled),
      );
      expect(target.existsSync(), isFalse);

      /// Before the answer, and before it began
      cancelToken = RecCancelToken();
      onSite = (_) => cancelToken.cancel();
      await expectLater(download(cancelToken: cancelToken), throwsStop(RecStopReason.cancelled));
      siteRequests.clear();
      await expectLater(download(cancelToken: cancelToken), throwsStop(RecStopReason.cancelled));
      expect(siteRequests, isEmpty);
    });
  });

  group('work that was given up', () {
    late File target;
    setUp(() => target = File(p.join(dir.path, 'target')));

    test('does not touch the file of the next download, nor its progress', () async {
      downloader = RecCoverDownloader(
        createClient: () => RecCoverDownloader.createDownloadClient(systemProxyAddress: () => ''),
        tokenOrigin: origin(site),
        timeout: const Duration(milliseconds: 200),
      );
      RecCancelToken cancelToken = RecCancelToken();
      late HttpRequest held;
      onSite = (request) {
        held = request;
        cancelToken.cancel();
      };
      List<RecSyncProgress> progress = [];
      await expectLater(downloader.download(buildSpec(), target, cancelToken: cancelToken, onProgress: progress.add), throwsStop(RecStopReason.cancelled));
      expect(target.existsSync(), isFalse);

      target.writeAsStringSync('the next one');
      unawaited(send(held, content).catchError((_) {}));
      await Future.delayed(const Duration(milliseconds: 400));
      expect([target.readAsStringSync(), progress], ['the next one', isEmpty]);
    });

    /// What a proxy does before it goes silent
    for ((String name, JProxyType type, String? answer) proxy in [
      ('an HTTP proxy that never answers', JProxyType.http, null),
      ('an HTTP proxy with nothing behind it', JProxyType.http, 'HTTP/1.1 200 Connection established\r\n\r\n'),
      ('a SOCKS5 proxy that never answers', JProxyType.socks5, null),
    ]) {
      group(proxy.$1, () {
        late ServerSocket server;
        late List<Socket> sockets;
        late Completer<void> connected;

        setUp(() async {
          sockets = [];
          connected = Completer();
          server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((socket) {
            sockets.add(socket);
            bool isAnswered = false;
            socket.listen((_) {
              if (!isAnswered && proxy.$3 != null) {
                socket.write(proxy.$3);
              }
              isAnswered = true;
              if (!connected.isCompleted) {
                connected.complete();
              }
            }, onError: (_) {});
          });
          networkSetting.proxyType.value = proxy.$2;
          networkSetting.proxyAddress.value = '127.0.0.1:${server.port}';
        });
        tearDown(() async {
          for (Socket socket in sockets) {
            socket.destroy();
          }
          await server.close();
        });

        RecCoverDownloader build(Duration timeout) =>
            RecCoverDownloader(createClient: () => RecCoverDownloader.createDownloadClient(systemProxyAddress: () => ''), timeout: timeout);
        RecCoverModelSpec spec() => buildSpec(url: 'https://models.test/model.onnx');

        test('ends by the timeout', () async {
          Stopwatch stopwatch = Stopwatch()..start();
          await expectLater(
            build(const Duration(milliseconds: 300)).download(spec(), target),
            throwsA(isA<RecCoverDownloadException>().having((e) => e.message, 'message', 'Timeout')),
          );
          expect(stopwatch.elapsed, lessThan(const Duration(seconds: 3)));
          expect([sockets, target.existsSync()], [isNotEmpty, false]);
        });

        test('ends at once when cancelled', () async {
          RecCancelToken cancelToken = RecCancelToken();
          Future<void> stopped = expectLater(
            build(const Duration(seconds: 20)).download(spec(), target, cancelToken: cancelToken),
            throwsStop(RecStopReason.cancelled),
          );
          await connected.future;
          Stopwatch stopwatch = Stopwatch()..start();
          cancelToken.cancel();
          await stopped;
          expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
          expect(target.existsSync(), isFalse);
        });
      });
    }
  });

  group('proxy', () {
    test('of the network settings', () async {
      Future<HttpClient> client() => RecCoverDownloader.createDownloadClient(systemProxyAddress: () => '127.0.0.1:${storage.port}');
      Future<void> download() => RecCoverDownloader(createClient: client).download(buildSpec(url: 'http://models.test/model.onnx'), File(p.join(dir.path, 'target')));

      /// The storage server plays the proxy, which gets the whole address
      networkSetting.proxyType.value = JProxyType.http;
      networkSetting.proxyAddress.value = '127.0.0.1:${storage.port}';
      await download();
      expect(storageRequests.single.requestedUri.toString(), 'http://models.test/model.onnx');
      expect(storageRequests.single.headers.value(HttpHeaders.cookieHeader), isNull);

      networkSetting.proxyType.value = JProxyType.system;
      await download();
      expect(storageRequests, hasLength(2));

      networkSetting.proxyType.value = JProxyType.direct;
      await expectLater(download(), throwsA(isA<RecCoverDownloadException>()));
      expect(storageRequests, hasLength(2));
    });
  });

  group('installation', () {
    late RecDao dao;
    late RecCoverModelStore models;
    late FakeCoverEncoder encoder;
    late RecommendService service;
    late RecCoverModelSpec spec;

    setUp(() {
      dao = openMemoryDao();
      encoder = FakeCoverEncoder();
      spec = buildSpec();
      models = RecCoverModelStore(models: [testCoverSpec, spec], directory: () => Directory(p.join(dir.path, 'models')));
      service = RecommendService(
        dao: dao,
        gate: FakeClock().gate(dao),
        memberId: () => 1,
        coverBranch: RecCoverBranch(
          dao: dao,
          models: models,
          source: FakeCoverSource(),
          downloader: downloader,
          createEncoder: (_, __, ___) => encoder,
          decode: fakeDecodeCover,
          loadAsset: loadTestAsset,
        ),
      );
    });
    tearDown(() => dao.close());

    List<String> stored() => [
          if (models.fileOf(spec)!.parent.existsSync())
            for (FileSystemEntity file in models.fileOf(spec)!.parent.listSync()) p.basename(file.path),
        ];

    test('after hash and self-test, without using it', () async {
      List<RecSyncProgress?> progress = [];
      service.addListenerId(RecommendService.coverModelsId, () => progress.add(service.coverDownload?.progress));
      Future<void> download = service.downloadCoverModel(spec, token: _token);
      expect(service.coverDownload!.model, same(spec));
      await expectLater(service.downloadCoverModel(spec), throwsStateError);
      await download;

      expect(stored(), ['downloaded.onnx']);
      expect(models.fileOf(spec)!.readAsBytesSync(), content);
      expect([models.active, encoder.embeds, service.coverDownload], [same(testCoverSpec), 5, null]);
      expect(service.coverModels.last.state, RecCoverModelState.installed);
      expect(progress.whereType<RecSyncProgress>().last.done, content.length);

      /// The token is nowhere
      List<String?> values = [for (var row in await dao.db.customSelect('SELECT v FROM rec_kv').get()) row.read<String>('v')];
      expect(jsonEncode(values), isNot(contains(_token)));
    });

    test('not with another content of the same size', () async {
      onSite = (request) => send(request, List.filled(content.length, 7));
      await expectLater(
        service.downloadCoverModel(spec),
        throwsA(isA<RecCoverInstallException>().having((e) => e.reason, 'reason', RecCoverInstallError.wrongFile)),
      );
      expect([stored(), encoder.loads, service.coverDownload], [isEmpty, 0, null]);
    });

    test('not if this device computes something else', () async {
      encoder.output = (nchw) => FakeCoverEncoder().output(nchw)..[1] = 9;
      await expectLater(
        service.downloadCoverModel(spec),
        throwsA(isA<RecCoverInstallException>().having((e) => e.reason, 'reason', RecCoverInstallError.selfTestFailed)),
      );
      expect([stored(), service.coverDownload], [isEmpty, null]);
    });

    test('not after a cancellation, and the next one works', () async {
      onSite = (request) async {
        request.response.contentLength = content.length;
        request.response.add(content.sublist(0, 100000));
        await request.response.flush();
        service.cancelCoverDownload();
      };
      await expectLater(service.downloadCoverModel(spec), throwsStop(RecStopReason.cancelled));
      expect([stored(), service.coverDownload], [isEmpty, null]);
      onSite = (request) => send(request, content);
      await service.downloadCoverModel(spec);
      expect(stored(), ['downloaded.onnx']);
    });

    test('waits for what uses the model, and can be cancelled meanwhile', () async {
      Completer<void> blocker = Completer();
      encoder.onLoad = () => encoder.loads == 1 ? blocker.future : null;
      Future<void> other = service.testCoverModel();
      await pumpEventQueue();

      List<RecCoverDownloadStep?> steps = [];
      Completer<void> waiting = Completer();
      service.addListenerId(RecommendService.coverModelsId, () {
        RecCoverDownloadStep? step = service.coverDownload?.step;
        if (steps.isEmpty || steps.last != step) {
          steps.add(step);
        }
        if (step == RecCoverDownloadStep.waiting && !waiting.isCompleted) {
          waiting.complete();
        }
      });
      Future<void> stopped = expectLater(service.downloadCoverModel(spec, token: _token), throwsStop(RecStopReason.cancelled));
      await waiting.future;
      expect(stored(), ['downloaded.onnx.download.part']);
      service.cancelCoverDownload();
      await stopped;
      expect([stored(), service.coverDownload, blocker.isCompleted], [isEmpty, null, false]);
      expect(steps, [RecCoverDownloadStep.downloading, RecCoverDownloadStep.waiting, null]);

      /// The next one of the same model is not disturbed by what is still in the queue
      steps.clear();
      waiting = Completer();
      Future<void> next = service.downloadCoverModel(spec);
      await waiting.future;
      expect(encoder.loads, 1);
      blocker.complete();
      await other;
      await next;
      expect([stored(), encoder.loads], [['downloaded.onnx'], 2]);
      expect(steps, [RecCoverDownloadStep.downloading, RecCoverDownloadStep.waiting, RecCoverDownloadStep.checking, null]);
    });

    test('a failed one does not cost the file there is', () async {
      await service.downloadCoverModel(spec);
      await service.useCoverModel(spec);
      onSite = (request) => answer(request, 403);
      await expectLater(service.downloadCoverModel(spec, token: _token), throwsA(isA<RecCoverDownloadException>()));
      expect([stored(), models.active], [['downloaded.onnx'], same(spec)]);
    });
  });
}
