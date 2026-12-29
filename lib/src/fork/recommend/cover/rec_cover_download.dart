import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_socks_proxy/socks_proxy.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/utils/proxy_util.dart';

enum RecCoverDownloadError {
  /// Something in the token that can't be part of one
  malformedToken,

  /// 401: the token is missing, wrong or expired
  unauthorized,

  /// 403: the token is fine, but the terms of the model were not accepted
  forbidden,
  other,
}

/// Never contains the token, nor the address of a redirect, which is as good as one
class RecCoverDownloadException implements Exception {
  final RecCoverDownloadError reason;

  /// Technical text
  final String message;

  const RecCoverDownloadException(this.reason, this.message);

  @override
  String toString() => message;
}

/// Downloads model files. Has nothing in common with the requests to the gallery site but the proxy: no cookies, no headers, no interceptors.
class RecCoverDownloader {
  static const int _maxRedirects = 5;

  final Future<HttpClient> Function() _createClient;

  /// The only place the token is sent to
  final String tokenOrigin;

  /// For the answer to a request, and between two parts of the file
  final Duration timeout;

  RecCoverDownloader({
    Future<HttpClient> Function()? createClient,
    this.tokenOrigin = 'https://huggingface.co',
    this.timeout = const Duration(seconds: 60),
  }) : _createClient = createClient ?? createDownloadClient;

  /// A client of its own with the proxy of the network settings
  static Future<HttpClient> createDownloadClient({String Function()? systemProxyAddress}) async {
    return createProxyHttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      ..findProxy = await findProxySettingFunc(systemProxyAddress ?? () => ehRequest.systemProxyAddress);
  }

  /// Writes the file of [model] to [target], which is deleted if that fails. Only looks at its size, the caller has to check the content.
  /// [token] is used for this download only.
  ///
  /// Throws a [RecCoverDownloadException], or a [RecSyncException] when cancelled.
  Future<void> download(
    RecCoverModelSpec model,
    File target, {
    String? token,
    RecCancelToken? cancelToken,
    RecProgressCallback? onProgress,
  }) async {
    if (token != null && !RegExp(r'^[\x21-\x7e]+$').hasMatch(token)) {
      throw const RecCoverDownloadException(RecCoverDownloadError.malformedToken, 'The token contains characters that no token has');
    }

    HttpClient? client;
    bool isOver = false;
    try {
      _checkCancelled(cancelToken);
      client = await _createClient();

      /// Opened here, so that work that was given up can't touch the path any more: another download may use it by then
      RandomAccessFile file = await target.open(mode: FileMode.write);
      Future<void> work = _fetch(client, model, file, token: token, onProgress: (progress) => isOver ? null : onProgress?.call(progress));

      /// Closing the client doesn't end everything, eg: a handshake inside of a tunnel. What becomes of the work then doesn't matter.
      await Future.any([work, if (cancelToken != null) cancelToken.whenCancelled]);
      _checkCancelled(cancelToken);
    } catch (e) {
      await _deleteQuietly(target);
      _checkCancelled(cancelToken);
      if (e is RecCoverDownloadException || e is RecSyncException) {
        rethrow;
      }

      /// The original one may contain anything
      throw RecCoverDownloadException(RecCoverDownloadError.other, describeSafely(e));
    } finally {
      isOver = true;
      client?.close(force: true);
    }
  }

  /// Closes [file] in any case, and touches nothing else
  Future<void> _fetch(HttpClient client, RecCoverModelSpec model, RandomAccessFile file, {String? token, required RecProgressCallback onProgress}) async {
    try {
      HttpClientResponse response = await _request(client, Uri.parse(model.origin!.url), token);
      await _save(response, file, size: model.fileSize, onProgress: onProgress);
    } finally {
      await file.close();
    }
  }

  /// Follows redirects itself: the client would send the token along to wherever they lead
  Future<HttpClientResponse> _request(HttpClient client, Uri uri, String? token) async {
    for (int redirects = 0; redirects <= _maxRedirects; redirects++) {
      bool isTokenSite = isSameOrigin(uri, tokenOrigin);

      /// The timeout of the client is only for the connection, which may be one to a proxy
      HttpClientRequest request = await client.getUrl(uri).timeout(timeout);
      request.followRedirects = false;
      if (token != null && isTokenSite) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }

      HttpClientResponse response = await request.close().timeout(timeout);
      int status = response.statusCode;
      if (status == HttpStatus.ok) {
        return response;
      }

      String? location = response.headers.value(HttpHeaders.locationHeader);
      if (response.isRedirect && location != null) {
        await response.drain<void>().timeout(timeout);
        uri = resolveRedirect(uri, location) ??
            (throw const RecCoverDownloadException(RecCoverDownloadError.other, 'Redirected to an insecure address'));
        continue;
      }

      /// Those of other hosts have nothing to do with the account
      throw RecCoverDownloadException(
        switch (status) {
          HttpStatus.unauthorized when isTokenSite => RecCoverDownloadError.unauthorized,
          HttpStatus.forbidden when isTokenSite => RecCoverDownloadError.forbidden,
          _ => RecCoverDownloadError.other,
        },
        'HTTP $status from ${uri.host}',
      );
    }
    throw const RecCoverDownloadException(RecCoverDownloadError.other, 'Too many redirects');
  }

  /// Whether [uri] has exactly the scheme, host and port of [origin], which decides about the token
  @visibleForTesting
  static bool isSameOrigin(Uri uri, String origin) => (uri.isScheme('https') || uri.isScheme('http')) && uri.host.isNotEmpty && uri.origin == origin;

  /// Where a redirect from [from] leads. Null if it must not be followed: from https only to https, and never to something else than http.
  @visibleForTesting
  static Uri? resolveRedirect(Uri from, String location) {
    Uri next = from.resolve(location);
    return next.isScheme('https') || (next.isScheme('http') && from.isScheme('http')) ? next : null;
  }

  Future<void> _save(
    HttpClientResponse response,
    RandomAccessFile file, {
    required int size,
    required RecProgressCallback onProgress,
  }) async {
    int length = response.contentLength;
    if (length >= 0 && length != size) {
      throw RecCoverDownloadException(RecCoverDownloadError.other, 'The file has $length bytes instead of $size');
    }

    onProgress((done: 0, total: size));
    int done = 0;
    int percent = 0;
    await for (List<int> part in response.timeout(timeout)) {
      done += part.length;
      if (done > size) {
        break;
      }
      await file.writeFrom(part);

      /// There are thousands of parts
      if (done * 100 ~/ size > percent) {
        percent = done * 100 ~/ size;
        onProgress((done: done, total: size));
      }
    }
    if (done != size) {
      throw RecCoverDownloadException(RecCoverDownloadError.other, 'Got ${done > size ? 'more than ' : ''}$done bytes instead of $size');
    }
  }

  /// Without addresses, which some errors contain
  static String describeSafely(Object e) {
    return switch (e) {
      TlsException(:String message) => 'TLS: $message',
      SocketException(:String message, :OSError? osError) => 'Connection: ${[message, if (osError != null) osError.message].join(', ')}',
      HttpException(:String message) => 'HTTP: $message',
      TimeoutException() => 'Timeout',
      FileSystemException(:String message, :OSError? osError) => 'File: ${[message, if (osError != null) osError.message].join(', ')}',
      _ => '${e.runtimeType}',
    };
  }

  static void _checkCancelled(RecCancelToken? cancelToken) {
    if (cancelToken?.isCancelled ?? false) {
      throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      /// It wasn't there
    }
  }
}
