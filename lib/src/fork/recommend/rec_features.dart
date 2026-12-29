import 'package:jhentai/src/fork/recommend/rec_item.dart';

const Set<String> _skippedNamespaces = {'language', 'reclass', 'temp'};

const List<int> _pageBucketEdges = [11, 21, 31, 51, 101, 201];

/// Unicode mode counts code points, like the offline evaluation did
final RegExp _bracketToken = RegExp(r'[\[\(（【]([^\]\)）】]{1,40})[\]\)）】]', unicode: true);

final RegExp _fullWidth = RegExp('[\u3000\uFF01-\uFF5E]');

final RegExp _htmlEntity = RegExp('&(?:amp|quot|lt|gt|#0?39);');

const Map<String, String> _htmlEntities = {'&amp;': '&', '&quot;': '"', '&lt;': '<', '&gt;': '>', '&#039;': "'", '&#39;': "'"};

/// The only source of model features: used for favorites, background rows and live candidates alike. The strings are the keys of rec_weight.
///
/// 't:namespace:key' tag, 'k:category', 'p:bucket' page count, 'b:token' bracketed part of a title, 'u:uploader'
List<String> extractFeatures(RecItem item) {
  Set<String> features = {};

  for (String tag in item.tags) {
    int index = tag.indexOf(':');
    if (index > 0 && index < tag.length - 1 && !_skippedNamespaces.contains(tag.substring(0, index))) {
      features.add('t:$tag');
    }
  }

  if (item.category.isNotEmpty) {
    features.add('k:${item.category.toLowerCase()}');
  }

  if (item.pages > 0) {
    features.add('p:${pageBucket(item.pages)}');
  }

  for (String title in [item.title, item.titleJpn]) {
    for (RegExpMatch match in _bracketToken.allMatches(unescapeHtml(title))) {
      String token = _foldFullWidth(match.group(1)!.toLowerCase()).trim();
      if (token.isNotEmpty) {
        features.add('b:$token');
      }
    }
  }

  String? uploader = item.uploader;
  if (uploader != null && uploader.isNotEmpty) {
    features.add('u:$uploader');
  }

  return features.toList();
}

/// Whether [feature] is one [extractFeatures] could have made, or the bias, which is stored as ''
bool isFeature(String feature) => feature.isEmpty || RegExp(r'^(t:[^:]+:|[kpbu]:).', dotAll: true).hasMatch(feature);

/// 0..6, see [_pageBucketEdges]
int pageBucket(int pages) => _pageBucketEdges.where((edge) => edge <= pages).length;

/// gdata and the background sample escape titles, list pages don't
String unescapeHtml(String s) => s.contains('&') ? s.replaceAllMapped(_htmlEntity, (match) => _htmlEntities[match.group(0)]!) : s;

String _foldFullWidth(String s) {
  return s.replaceAllMapped(_fullWidth, (match) {
    int unit = match.group(0)!.codeUnitAt(0);
    return unit == 0x3000 ? ' ' : String.fromCharCode(unit - 0xFEE0);
  });
}
