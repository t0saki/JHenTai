import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_hh_guard.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/model/gallery_detail.dart';
import 'package:jhentai/src/model/gallery_hh_archive.dart';
import 'package:jhentai/src/model/gallery_hh_info.dart';
import 'package:jhentai/src/model/gallery_url.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/pages/details/details_page_logic.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/favorite_setting.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

import '../filter_test_util.dart';

class _FakeRequest extends EHRequest {
  Object? error;
  ({bool success, String message}) hhResult = (success: true, message: 'queued');
  final List<String> hhRequests = [];

  @override
  Future<T> get<T>({
    required String url,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
    Options? options,
    HtmlParser<T>? parser,
  }) async {
    return GalleryHHInfo(archives: [const GalleryHHArchive(resolutionDesc: 'Original', resolution: 'org', size: '1 MB', cost: 'Free')]) as T;
  }

  @override
  Future<T> requestHHDownload<T>({required String url, required String resolution, HtmlParser<T>? parser}) async {
    hhRequests.add(resolution);
    return hhResult as T;
  }

  @override
  Future<T> requestAddFavorite<T>(int gid, String token, int favcat, String note, {HtmlParser<T>? parser}) async => _answer();

  @override
  Future<T> requestRemoveFavorite<T>(int gid, String token, {HtmlParser<T>? parser}) async => _answer();

  @override
  Future<void> removeCacheByGalleryUrlAndPage(String galleryUrl, int pageIndex) async {}

  Future<T> _answer<T>() async {
    if (error != null) {
      throw error!;
    }
    return null as T;
  }
}

/// Files can't be written in the fake time of widget tests
class _SilentLog extends LogService {
  @override
  void debug(Object msg, [bool withStack = false]) {}

  @override
  void info(Object msg, [bool withStack = false]) {}

  @override
  void error(Object msg, [Object? error, StackTrace? stackTrace]) {}
}

class _FakeDetails extends Fake implements GalleryDetail {
  @override
  String get archivePageUrl => 'https://e-hentai.org/archiver.php';
}

class _FakeRecommendService extends RecommendService {
  final List<Object?> favorites = [];
  final List<Object?> downloads = [];
  Future<DateTime?> Function() downloadedAt = () async => null;

  @override
  Future<void> recordHHDownload(int gid, String resolution) async => downloads.add((gid, resolution));

  @override
  Future<void> onFavoriteChanged(int gid, String token, {required int? favIndex}) async => favorites.add((gid, token, favIndex));

  @override
  Future<DateTime?> hhDownloadedAt(int gid) => downloadedAt();
}

void main() {
  setUpWithoutDatabase();

  late _FakeRequest request;
  late _FakeRecommendService recommend;
  EHRequest originalRequest = ehRequest;
  RecommendService originalService = recommendService;
  LogService originalLog = log;

  setUp(() {
    log = _SilentLog();
    ehRequest = request = _FakeRequest();
    recommendService = recommend = _FakeRecommendService();
    userSetting = UserSetting();
    userSetting.ipbMemberId.value = 1;
    userSetting.defaultFavoriteIndex.value = 3;
    favoriteSetting.favoriteCounts = List.filled(10, 5);
  });
  tearDown(() {
    log = originalLog;
    ehRequest = originalRequest;
    recommendService = originalService;
    userSetting = UserSetting();
    Get.reset();
  });

  DetailsPageLogic buildLogic() {
    return DetailsPageLogic.preview()
      ..state.galleryUrl = const GalleryUrl(isEH: true, gid: 12, token: 'aaaaaaaaaa')
      ..state.gallery = buildGallery(gid: 12);
  }

  Future<void> pumpApp(WidgetTester tester) =>
      tester.pumpWidget(GetMaterialApp(translations: LocaleText(), locale: const Locale('zh', 'CN'), home: const Scaffold()));

  group('favorite button', () {

    test('reports added and removed favorites', () async {
      DetailsPageLogic logic = buildLogic();
      await logic.handleTapFavorite(useDefault: true);
      await logic.handleTapFavorite(useDefault: true);
      expect(recommend.favorites, [(12, 'aaaaaaaaaa', 3), (12, 'aaaaaaaaaa', null)]);
    });

    testWidgets('does not report what the site refused', (tester) async {
      await pumpApp(tester);
      request.error = EHSiteException(type: EHSiteExceptionType.internalError, message: 'refused');
      await buildLogic().handleTapFavorite(useDefault: true);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      expect(recommend.favorites, isEmpty);
    });
  });

  group('H@H button', () {
    Future<void> download(WidgetTester tester) async {
      await pumpApp(tester);
      DetailsPageLogic logic = buildLogic();
      logic.state.galleryDetails = _FakeDetails();
      logic.handleTapHH();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Original'));
      await tester.pumpAndSettle(const Duration(seconds: 6));
      expect(request.hhRequests, ['org']);
    }

    testWidgets('records what was queued', (tester) async {
      await download(tester);
      expect(recommend.downloads, [(12, 'org')]);
    });

    testWidgets('does not record what was rejected', (tester) async {
      request.hhResult = (success: false, message: 'no client');
      await download(tester);
      expect(recommend.downloads, isEmpty);
    });

    testWidgets('asks before the dialog if it was downloaded before', (tester) async {
      recommend.downloadedAt = () async => DateTime(2026, 3, 9);
      await pumpApp(tester);
      buildLogic().handleTapHH();
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('Original'), findsNothing);
      expect(request.hhRequests, isEmpty);
    });
  });

  group('repeated H@H download', () {
    Future<bool?> ask(WidgetTester tester, {String? tap}) async {
      await pumpApp(tester);
      bool? answer;
      confirmRepeatedHHDownload(12).then((value) => answer = value);
      await tester.pumpAndSettle();
      if (tap != null) {
        expect(find.text('这本在 2026 年 3 月 9 日已用 H@H 下载过，仍要再次下载吗？'), findsOneWidget);
        await tester.tap(find.text(tap));
        await tester.pumpAndSettle();
      }
      expect(find.byType(AlertDialog), findsNothing);
      return answer;
    }

    testWidgets('is not asked about the first time', (tester) async {
      expect(await ask(tester), isTrue);
    });

    testWidgets('needs a confirmation', (tester) async {
      recommend.downloadedAt = () async => DateTime(2026, 3, 9);
      expect(await ask(tester, tap: '确定'), isTrue);
      expect(await ask(tester, tap: '取消'), isFalse);
    });

    testWidgets('goes on when the recommender fails', (tester) async {
      recommend.downloadedAt = () async => throw StateError('broken');
      expect(await confirmRepeatedHHDownload(12), isTrue);
    });
  });
}
