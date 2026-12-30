import 'package:flutter/foundation.dart';

/// The platforms the fork publishes for
enum ForkPlatform {
  android(assetExtension: '.apk', assetSuffix: 'arm64-v8a.apk'),
  ios(assetExtension: '.ipa', assetSuffix: 'unsigned.ipa');

  final String assetExtension;

  /// What CI puts behind the tag in the name of the file
  final String assetSuffix;

  const ForkPlatform({required this.assetExtension, required this.assetSuffix});

  /// Null where the fork publishes nothing. Not from GetPlatform, which tests can't change.
  static ForkPlatform? current() {
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => android,
      TargetPlatform.iOS => ios,
      _ => null,
    };
  }
}

/// A release of the fork. Only made from a tag that was checked, so everything in it can be shown and put into a url.
class ForkRelease {
  /// The digits are limited, because a tag may contain anything: a number of any length would neither fit into an int nor into the dialog
  static final RegExp _tagPattern = RegExp(r'^fork-(\d{1,9}(?:\.\d{1,9}){1,3})-(\d{1,9})$');

  final String tag;
  final String version;

  /// Grows with every build of the fork, unlike the version, which is upstream's
  final int run;

  const ForkRelease._(this.tag, this.version, this.run);

  /// Null if [tag] is not one of the fork's
  static ForkRelease? tryParse(Object? tag) {
    RegExpMatch? match = tag is String ? _tagPattern.firstMatch(tag) : null;
    return match == null ? null : ForkRelease._(match[0]!, match[1]!, int.parse(match[2]!));
  }

  /// eg: JHenTai-fork-8.0.18-13-arm64-v8a.apk
  String assetName(ForkPlatform platform) => 'JHenTai-$tag-${platform.assetSuffix}';
}

/// The newest release for [platform] in the [answer] of GitHub's API, null if there is none that is newer than [ownRun].
/// Nothing about the answer is taken for granted. What doesn't look as expected is skipped.
ForkRelease? chooseForkRelease(Object? answer, {required ForkPlatform platform, required int ownRun}) {
  if (answer is! List) {
    return null;
  }

  ForkRelease? newest;
  for (Object? entry in answer) {
    if (entry is! Map || entry['draft'] != false || entry['prerelease'] != false) {
      continue;
    }

    /// Not necessarily in the order of the runs: a release can be edited or made again
    ForkRelease? release = ForkRelease.tryParse(entry['tag_name']);
    if (release == null || release.run <= (newest?.run ?? ownRun)) {
      continue;
    }

    /// A release may have been made for the other platform only
    if (_hasAsset(entry['assets'], platform)) {
      newest = release;
    }
  }
  return newest;
}

bool _hasAsset(Object? assets, ForkPlatform platform) {
  return assets is List &&
      assets.any((asset) {
        Object? name = asset is Map ? asset['name'] : null;
        return name is String && name.endsWith(platform.assetExtension);
      });
}
