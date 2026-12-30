import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:get/get.dart' hide Response;
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/update/fork_release.dart';
import 'package:jhentai/src/fork/update/fork_update_dialog.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/routes/routes.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/advanced_setting.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:retry/retry.dart';

ForkUpdateService forkUpdateService = const ForkUpdateService();

/// Looks for updates in the releases of the fork. Upstream's are of no use: another application id and another signature.
class ForkUpdateService {
  /// The names CI passes the two values with, see fork_android.yml. A name that doesn't match turns the check off without any error.
  static const String buildDefine = 'FORK_BUILD';
  static const String repositoryDefine = 'FORK_REPOSITORY';

  static const Duration lockPollInterval = Duration(seconds: 1);

  /// Long enough for somebody who starts the app and is distracted. After that the next start asks again.
  static const Duration maxLockWait = Duration(minutes: 10);

  static final RegExp _runPattern = RegExp(r'^\d{1,9}$');
  static final RegExp _repositoryPattern = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');

  /// The run of CI that made this build. Like [repository] only set by CI, so a build without them has nothing to compare with.
  final String build;

  /// owner/name
  final String repository;

  /// Null where the fork publishes nothing
  final ForkPlatform? Function() currentPlatform;

  /// The decoded answer to a url of the API
  final Future<Object?> Function(String url) fetchJson;

  /// Where a url redirects to
  final Future<String?> Function(String url) fetchRedirect;

  /// Whether there is a file to download at a url
  final Future<bool> Function(String url) hasFile;

  const ForkUpdateService({
    this.build = const String.fromEnvironment(buildDefine),
    this.repository = const String.fromEnvironment(repositoryDefine),
    this.currentPlatform = ForkPlatform.current,
    this.fetchJson = _fetchJson,
    this.fetchRedirect = _fetchRedirect,
    this.hasFile = _hasFile,
  });

  /// The check to run in the place of [upstreamCheck], which is never called. It is only asked for so that it stays in use:
  /// upstream's code can then be left as it is without a warning of the analyzer.
  static Future<void> Function() insteadOf(Future<void> Function() upstreamCheck) => forkUpdateService.check;

  /// Shows a dialog if there is an update. Never throws.
  Future<void> check() async {
    try {
      if (advancedSetting.enableCheckUpdate.isFalse) {
        return;
      }

      int ownRun = _runPattern.hasMatch(build) ? int.parse(build) : 0;
      ForkPlatform? platform = currentPlatform();
      if (ownRun == 0 || !_repositoryPattern.hasMatch(repository) || platform == null) {
        return;
      }

      ForkRelease? release = await _findUpdate(platform, ownRun);
      if (release == null) {
        return;
      }
      log.info('Latest release of the fork: ${release.tag}, current build: $ownRun');

      String currentVersion = (await PackageInfo.fromPlatform()).version;

      do {
        if (!await _waitUntilUnlocked()) {
          log.info('The app is still locked, the update is left to the next start');
          return;
        }

        /// Not before the wait, the release may have been dismissed in the meantime
        if (await localConfigService.read(configKey: ConfigEnum.dismissVersion) == release.tag) {
          return;
        }

        /// The app may have been locked again while that was read. Nothing may be awaited between this and the dialog.
      } while (_isLocked);

      /// Its future ends when the dialog is closed
      unawaited(Get.dialog(ForkUpdateDialog(
        currentVersion: '$currentVersion ($ownRun)',
        release: release,
        repository: repository,
      )));
    } catch (e) {
      /// Not only exceptions: a surprise in an answer may well end in an error
      log.info('check update of the fork failed: ${_describe(e)}');
    }
  }

  /// The route stays the current one while a dialog is above it
  static bool get _isLocked => isRouteAtTop(Routes.lock);

  /// A dialog above the lock would break it: the lock page takes any earlier route for the page to go back to, closes the dialog instead
  /// of itself, and can't be unlocked any more. Routes can't be listened to without a change in upstream's code, so this looks again
  /// and again. False if it took too long.
  static Future<bool> _waitUntilUnlocked() async {
    for (Duration waited = Duration.zero; _isLocked; waited += lockPollInterval) {
      if (waited >= maxLockWait) {
        return false;
      }
      await Future.delayed(lockPollInterval);
    }
    return true;
  }

  Future<ForkRelease?> _findUpdate(ForkPlatform platform, int ownRun) async {
    try {
      Object? answer = await fetchJson('https://api.github.com/repos/$repository/releases?per_page=30');
      if (answer is List) {
        return chooseForkRelease(answer, platform: platform, ownRun: ownRun);
      }
      log.info('The list of releases is no list');
    } catch (e) {
      log.info('Get the list of releases failed: ${_describe(e)}');
    }

    /// The API only allows 60 anonymous requests per hour and address, and many people share the address of a proxy. The website has no such limit.
    String? location = await fetchRedirect('https://github.com/$repository/releases/latest');
    ForkRelease? release = ForkRelease.tryParse(location?.split('/').last);
    if (release == null || release.run <= ownRun) {
      return null;
    }

    /// The website doesn't tell which platforms the release is for
    String url = 'https://github.com/$repository/releases/download/${release.tag}/${release.assetName(platform)}';
    return await hasFile(url) ? release : null;
  }

  static Future<Object?> _fetchJson(String url) async {
    return (await retry(() => ehRequest.get<Response>(url: url), maxAttempts: 3)).data;
  }

  static Future<String?> _fetchRedirect(String url) async {
    Response response = await retry(
      () => ehRequest.get<Response>(
        url: url,
        options: Options(followRedirects: false, validateStatus: (status) => status == HttpStatus.found),
      ),
      maxAttempts: 3,
    );
    return response.headers.value(HttpHeaders.locationHeader);
  }

  /// A file that exists is answered with a redirect to the storage. It is not followed, and HEAD has no body, so nothing is downloaded.
  static Future<bool> _hasFile(String url) async {
    Response response = await retry(
      () => ehRequest.head(
        url: url,
        options: Options(followRedirects: false, validateStatus: (status) => status == HttpStatus.found || status == HttpStatus.notFound),
      ),
      maxAttempts: 3,
    );
    return response.statusCode == HttpStatus.found;
  }

  /// The text of an error may contain any part of an answer
  static String _describe(Object e) => e is DioException ? '${e.type.name}, status: ${e.response?.statusCode}' : '${e.runtimeType}';
}
