import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:extended_image/extended_image.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';

/// Where the bytes of a cover come from
abstract class RecCoverSource {
  /// Throws if there is no cover to get, and a [RecSyncException] as soon as [cancelToken] is cancelled
  Future<Uint8List> load(String url, {RecCancelToken? cancelToken});
}

RecCoverSource recCoverSource = RecCachedCoverSource();

/// The disk cache of the covers in the lists, then the network. What is downloaded ends up in that cache as well.
class RecCachedCoverSource implements RecCoverSource {
  final Future<Uint8List?> Function(String url) _readCache;
  final Future<Uint8List?> Function(String url, CancellationToken token) _download;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;
  final Duration timeout;

  DateTime? _lastDownload;

  RecCachedCoverSource({
    Future<Uint8List?> Function(String url)? readCache,
    Future<Uint8List?> Function(String url, CancellationToken token)? download,
    DateTime Function()? now,
    Future<void> Function(Duration)? sleep,
    this.timeout = const Duration(seconds: 30),
  })  : _readCache = readCache ?? _readImageCache,
        _download = download ?? _downloadImage,
        _now = now ?? DateTime.now,
        _sleep = sleep ?? Future.delayed;

  static Future<Uint8List?> _readImageCache(String url) async {
    /// The package's own lookup lists the whole directory, which it shares with the pages of the reader
    File file = File(join((await getTemporaryDirectory()).path, cacheImageFolderName, keyToMd5(url)));
    try {
      return await file.readAsBytes();
    } on FileSystemException {
      return null;
    }
  }

  /// Null after any failure. One attempt only: the package would repeat it without the pause.
  static Future<Uint8List?> _downloadImage(String url, CancellationToken token) =>
      ExtendedNetworkImageProvider(url, cache: true, printError: false, retries: 0, cancelToken: token).getNetworkImageData();

  @override
  Future<Uint8List> load(String url, {RecCancelToken? cancelToken}) async {
    String realUrl = replaceExHost(url);
    Uint8List? cached = await _readCache(realUrl);
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }

    _checkCancelled(cancelToken);
    Duration wait = _remainingPause();
    if (wait > Duration.zero) {
      await Future.any([_sleep(wait), if (cancelToken != null) cancelToken.whenCancelled]);
      _checkCancelled(cancelToken);
    }

    _lastDownload = _now();
    CancellationToken downloadToken = CancellationToken();
    Uint8List? bytes;
    try {
      bytes = await Future.any([
        _download(realUrl, downloadToken).timeout(timeout),
        if (cancelToken != null) cancelToken.whenCancelled.then((_) => null),
      ]);
    } on TimeoutException {
      downloadToken.cancel();
      rethrow;
    }
    if (cancelToken?.isCancelled ?? false) {
      downloadToken.cancel();
    }
    _checkCancelled(cancelToken);
    if (bytes == null || bytes.isEmpty) {
      throw StateError('Could not download $realUrl');
    }
    return bytes;
  }

  /// Never longer than the interval, even if the clock was set back
  Duration _remainingPause() {
    if (_lastDownload == null) {
      return Duration.zero;
    }
    int elapsed = _now().difference(_lastDownload!).inMilliseconds;
    return Duration(milliseconds: (RecConstants.coverDownloadIntervalMs - elapsed).clamp(0, RecConstants.coverDownloadIntervalMs));
  }

  void _checkCancelled(RecCancelToken? cancelToken) {
    if (cancelToken?.isCancelled ?? false) {
      throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
    }
  }

  /// Same as the image widget does, otherwise its cache wouldn't be found
  static String replaceExHost(String url) {
    Uri uri = Uri.parse(url);
    return uri.host == 's.exhentai.org' ? uri.replace(host: 'ehgt.org').toString() : url;
  }
}
