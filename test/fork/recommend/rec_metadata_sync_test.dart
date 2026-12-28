import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_metadata_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

void main() {
  setUpLog();

  late RecDao dao;
  late FakeClock clock;
  late RecMetadataSync sync;
  late List<List<int>> requests;
  late Set<int> dead;
  late void Function() onRequest;

  setUp(() {
    dao = openMemoryDao();
    clock = FakeClock();
    requests = [];
    dead = {};
    onRequest = () {};
    sync = RecMetadataSync(
      dao: dao,
      gate: clock.gate(dao),
      fetchMetadata: (batch) async {
        requests.add([for (RecGidToken gallery in batch) gallery.gid]);
        onRequest();
        return [
          for (RecGidToken gallery in batch.reversed)
            if (!dead.contains(gallery.gid)) buildRecGallery(gallery.gid, fetchedAt: RecGallery.provisional, tags: ['artist:a']),
        ];
      },
    );
  });
  tearDown(() => dao.close());

  Future<void> addFavorites(int count) =>
      dao.upsertFavorites([for (int i = 0; i < count; i++) RecFavorite(gid: 1000 + i, token: 'token${1000 + i}', seq: i)]);

  test('asks for candidates and favorites in chunks of 25', () async {
    await addFavorites(30);
    await dao.insertCandidates(
      [buildRecGallery(5, fetchedAt: RecGallery.provisional, thumb: 'cover')],
      source: RecCandidate.feedSource,
      now: 0,
    );

    List<RecSyncProgress> progress = [];
    expect(await sync.sync(onProgress: progress.add), (completed: true, fetched: 31, unavailable: 0));
    expect(requests.map((r) => r.length), [25, 6]);
    expect(requests.first.first, 5);
    expect(progress, [(done: 0, total: 31), (done: 25, total: 31), (done: 31, total: 31)]);

    RecGallery gallery = (await dao.getGallery(5))!;
    expect([gallery.fetchedAt, gallery.item.tags, gallery.thumb], [clock.seconds, ['artist:a'], 'cover']);
    expect(await dao.countTrainableFavorites(), 30);

    requests.clear();
    expect(await sync.sync(), (completed: true, fetched: 0, unavailable: 0));
    expect(requests, isEmpty);
  });

  test('an interrupted run goes on where it stopped', () async {
    await addFavorites(60);
    onRequest = () => requests.length >= 2 ? throw DioException.connectionError(requestOptions: RequestOptions(), reason: '') : null;
    await expectLater(sync.sync(), throwsStop(RecStopReason.network));
    expect(requests, hasLength(4));

    requests.clear();
    onRequest = () {};
    expect((await sync.sync()).fetched, 35);
    expect(requests.map((r) => r.first), [1025, 1050]);
  });

  test('cancellation keeps the finished chunk', () async {
    await addFavorites(60);
    RecCancelToken token = RecCancelToken();
    onRequest = token.cancel;
    await expectLater(sync.sync(cancelToken: token), throwsStop(RecStopReason.cancelled));
    expect(requests, hasLength(1));
    expect(await dao.countTrainableFavorites(), 25);
  });

  test('galleries without data are asked for again after 6 hours, then after 30 days', () async {
    await addFavorites(3);
    dead = {1001};
    expect(await sync.sync(), (completed: true, fetched: 2, unavailable: 1));

    clock.now = clock.now.add(const Duration(hours: 6));
    await sync.sync();
    expect(requests, hasLength(1));

    clock.now = clock.now.add(const Duration(seconds: 1));
    expect(await sync.sync(), (completed: true, fetched: 0, unavailable: 1));
    expect(requests, hasLength(2));

    clock.now = clock.now.add(const Duration(days: 29));
    await sync.sync();
    expect(requests, hasLength(2));

    clock.now = clock.now.add(const Duration(days: 2));
    dead = {};
    expect((await sync.sync()).fetched, 1);
    expect(requests.last, [1001]);
  });

  test('stops after a whole chunk without data', () async {
    await addFavorites(60);
    dead = {for (int i = 0; i < 60; i++) 1000 + i};
    expect(await sync.sync(), (completed: false, fetched: 0, unavailable: 25));
    expect(requests, hasLength(1));

    expect((await sync.sync()).unavailable, 25);
    expect(await sync.sync(), (completed: true, fetched: 0, unavailable: 10));
  });

  test('answers nobody asked for are ignored', () async {
    await addFavorites(1);
    sync = RecMetadataSync(dao: dao, gate: clock.gate(dao), fetchMetadata: (_) async => [buildRecGallery(7)]);
    expect(await sync.sync(), (completed: true, fetched: 0, unavailable: 1));
    expect(await dao.getGallery(7), isNull);
  });

  test('a failed parse marks nothing as unavailable', () async {
    await addFavorites(3);
    onRequest = () => throw const FormatException();
    await expectLater(sync.sync(), throwsStop(RecStopReason.unexpectedResponse));
    expect(await dao.countMissingMetadata(now: clock.seconds), 3);
  });

  test('a run has a request limit', () async {
    await addFavorites(RecConstants.maxMetadataRequests * RecConstants.metadataBatchSize + 1);
    expect(await sync.sync(), (completed: false, fetched: 25000, unavailable: 0));
    expect(requests, hasLength(RecConstants.maxMetadataRequests));
    expect(await sync.sync(), (completed: true, fetched: 1, unavailable: 0));
  });
}
