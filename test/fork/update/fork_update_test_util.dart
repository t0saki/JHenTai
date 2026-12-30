import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:jhentai/src/fork/update/fork_release.dart';

const String repository = 'someone/some.app';
const String listUrl = 'https://api.github.com/repos/$repository/releases?per_page=30';
const String latestUrl = 'https://github.com/$repository/releases/latest';

String apkOf(String tag) => 'JHenTai-$tag-arm64-v8a.apk';

String ipaOf(String tag) => 'JHenTai-$tag-unsigned.ipa';

/// An entry of the list of releases as GitHub's API returns it, as far as it matters. By default for both platforms.
Map<String, Object?> releaseJson(String tag, {List<String>? assets, Object? draft = false, Object? prerelease = false}) {
  return {
    /// Leads somewhere else on purpose: nothing may ever open it
    'html_url': 'https://example.com/phishing',
    'tag_name': tag,
    'draft': draft,
    'prerelease': prerelease,
    'assets': [
      for (String name in assets ?? [apkOf(tag), ipaOf(tag)]) {'name': name, 'browser_download_url': 'https://example.com/$name'},
    ],
  };
}

ForkRelease releaseOf(String tag) => ForkRelease.tryParse(tag)!;

/// Answers without a network and records what was asked for
class FakeGithub implements HttpClientAdapter {
  final List<RequestOptions> requests = [];

  /// A response, or an error to throw
  final Map<String, Object Function()> answers = {};

  List<String> get asked => [for (RequestOptions request in requests) '${request.method} ${request.uri}'];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    Object answer = answers['${options.uri}']?.call() ?? ResponseBody.fromString('', 404);
    return answer is ResponseBody ? answer : throw answer;
  }

  @override
  void close({bool force = false}) {}
}
