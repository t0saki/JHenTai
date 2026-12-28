import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/enum/eh_namespace.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/model/search_config.dart';

/// Evaluates a [SearchConfig] against galleries locally, for pages whose server side ignores search params (popular, ranklist).
class GalleryClientFilter {
  /// Tags under the 'language' namespace that don't tell which language the gallery is in
  static const Set<String> _languageModifiers = {'translated', 'rewrite'};

  /// Lower-cased name of every category that is switched off
  final Set<String> _excludedCategories;
  final int _minimumRating;
  final int? _pageAtLeast;
  final int? _pageAtMost;
  final String? _language;
  final List<GalleryFilterTerm> _terms;

  GalleryClientFilter._(this._excludedCategories, this._minimumRating, this._pageAtLeast, this._pageAtMost, this._language, this._terms);

  factory GalleryClientFilter.fromSearchConfig(SearchConfig c) {
    /// The same rule as [SearchConfig.toQueryParameters]
    bool ignorePageAtMost = c.pageAtLeast != null && c.pageAtMost != null && c.pageAtMost! < c.pageAtLeast!;

    return GalleryClientFilter._(
      {
        if (!c.includeDoujinshi) 'doujinshi',
        if (!c.includeManga) 'manga',
        if (!c.includeArtistCG) 'artist cg',
        if (!c.includeGameCg) 'game cg',
        if (!c.includeWestern) 'western',
        if (!c.includeNonH) 'non-h',
        if (!c.includeImageSet) 'image set',
        if (!c.includeCosplay) 'cosplay',
        if (!c.includeAsianPorn) 'asian porn',
        if (!c.includeMisc) 'misc',
      },
      c.minimumRating,
      c.pageAtLeast,
      ignorePageAtMost ? null : c.pageAtMost,
      c.language?.toLowerCase(),
      [
        ...GalleryFilterTerm.parse(c.keyword ?? ''),
        for (TagData tag in c.tags ?? const []) ...GalleryFilterTerm.parse(tag.namespace.isEmpty ? tag.key : '${tag.namespace}:"${tag.key}\$"'),
      ],
    );
  }

  bool get isActive => _excludedCategories.isNotEmpty || _minimumRating > 1 || needsPageCount || _language != null || _terms.isNotEmpty;

  /// Whether the tags of a gallery are required to decide
  bool get needsTags => _language != null || _terms.any((term) => term.needsTags);

  bool get needsPageCount => _pageAtLeast != null || _pageAtMost != null;

  /// Whether translated tag names may take part in the decision
  bool get needsTagTranslation => _terms.any((term) => term.namespace == null);

  /// Checks that don't need tags. Unknown categories and unknown page counts pass.
  bool passesCheapChecks(Gallery g) {
    if (_excludedCategories.contains(g.category.trim().toLowerCase())) {
      return false;
    }
    if (_minimumRating > 1 && g.rating < _minimumRating) {
      return false;
    }

    int? pageCount = g.pageCount;
    if (pageCount != null) {
      if (_pageAtLeast != null && pageCount < _pageAtLeast!) {
        return false;
      }
      if (_pageAtMost != null && pageCount > _pageAtMost!) {
        return false;
      }
    }
    return true;
  }

  bool matches(Gallery g) => passesCheapChecks(g) && _matchesLanguage(g) && _matchesTerms(g);

  /// Never use [Gallery.language] here: it is the first language tag, which can be 'translated', or a defaulted 'Japanese'.
  bool _matchesLanguage(Gallery g) {
    if (_language == null) {
      return true;
    }

    Set<String> languages = {...?g.tags['language']?.map((tag) => tag.tagData.key.toLowerCase())}..removeAll(_languageModifiers);
    if (languages.contains(_language)) {
      return true;
    }

    /// EHentai doesn't tag Japanese originals with a language
    return _language == 'japanese' && languages.isEmpty;
  }

  bool _matchesTerms(Gallery g) {
    bool hasOrTerm = false;
    bool orTermMatched = false;

    for (GalleryFilterTerm term in _terms) {
      switch (term.operator) {
        case GalleryFilterOperator.include:
          if (!term.matches(g)) {
            return false;
          }
        case GalleryFilterOperator.exclude:
          if (term.matches(g)) {
            return false;
          }
        case GalleryFilterOperator.or:
          hasOrTerm = true;
          orTermMatched = orTermMatched || term.matches(g);
      }
    }
    return !hasOrTerm || orTermMatched;
  }
}

enum GalleryFilterOperator { include, exclude, or }

/// One search term in EHentai syntax: [-~][namespace:]key[*][$], where the key can be quoted, see https://ehwiki.org/wiki/Gallery_Searching
class GalleryFilterTerm {
  static const String titleQualifier = 'title';
  static const String uploaderQualifier = 'uploader';

  /// Names the site accepts besides those of [EHNamespace]
  static const Map<String, String> _namespaceAlternates = {
    'char': 'character',
    'circle': 'group',
    'lang': 'language',
    'series': 'parody',
  };

  final GalleryFilterOperator operator;

  /// Full name of the namespace or one of the qualifiers above, null to match the title and tags of every namespace
  final String? namespace;

  /// Lower-cased
  final String key;

  /// Whether a tag must equal [key] instead of having a word that starts with it
  final bool exact;

  /// Whether [key] was followed by a wildcard. Only makes a difference for uploaders, other keys match by prefix anyway.
  final bool wildcard;

  const GalleryFilterTerm({required this.operator, this.namespace, required this.key, required this.exact, this.wildcard = false});

  bool get needsTags => namespace != titleQualifier && namespace != uploaderQualifier;

  /// Splits by whitespaces outside double quotes. Terms without a key are dropped.
  static List<GalleryFilterTerm> parse(String text) {
    return RegExp(r'(?:"[^"]*"?|[^\s"])+').allMatches(text).map((match) => _parseTerm(match.group(0)!)).whereType<GalleryFilterTerm>().toList();
  }

  static GalleryFilterTerm? _parseTerm(String term) {
    GalleryFilterOperator operator = GalleryFilterOperator.include;
    if (term.startsWith('-')) {
      operator = GalleryFilterOperator.exclude;
    } else if (term.startsWith('~')) {
      operator = GalleryFilterOperator.or;
    }

    String key = (operator == GalleryFilterOperator.include ? term : term.substring(1)).replaceAll('"', '').trim().toLowerCase();

    String? namespace;
    int colonIndex = key.indexOf(':');
    if (colonIndex > 0) {
      /// An unknown prefix is a part of the text, e.g. re:zero
      namespace = _parseNamespace(key.substring(0, colonIndex));
      if (namespace != null) {
        key = key.substring(colonIndex + 1);
      }
    }

    bool exact = key.endsWith(r'$');
    if (exact) {
      key = key.substring(0, key.length - 1);
    }

    bool wildcard = key.endsWith('*') || key.endsWith('%');
    if (wildcard) {
      key = key.replaceFirst(RegExp(r'[*%]+$'), '');
    }

    key = key.trim();
    return key.isEmpty ? null : GalleryFilterTerm(operator: operator, namespace: namespace, key: key, exact: exact, wildcard: wildcard);
  }

  static String? _parseNamespace(String prefix) {
    if (prefix == titleQualifier || prefix == uploaderQualifier) {
      return prefix;
    }
    return _namespaceAlternates[prefix] ?? EHNamespace.findNameSpaceFromDescOrAbbr(prefix)?.desc;
  }

  bool matches(Gallery g) {
    if (namespace == titleQualifier) {
      return _matchesTitle(g);
    }
    if (namespace == uploaderQualifier) {
      String? uploader = g.uploader?.toLowerCase();
      return uploader != null && (wildcard ? uploader.startsWith(key) : uploader == key);
    }
    if (namespace != null) {
      return g.tags[namespace]?.any(_matchesTagKey) ?? false;
    }

    /// A key with a trailing dollar only stands for a whole tag: the site finds no title with it
    if (exact) {
      return g.tags.values.any((tags) => tags.any(_matchesTagKey));
    }

    return _matchesTitle(g) ||
        g.tags.values.any((tags) => tags.any((tag) => _matchesTagKey(tag) || (tag.tagData.tagName?.toLowerCase().contains(key) ?? false)));
  }

  /// Anywhere, even in the middle of a word, as the site does
  bool _matchesTitle(Gallery g) => g.title.toLowerCase().contains(key);

  /// Without a dollar the key may begin at any word of the tag, as on the site: 'breasts' finds 'big breasts', 'reasts' doesn't
  bool _matchesTagKey(GalleryTag tag) {
    String tagKey = tag.tagData.key.toLowerCase();
    return exact ? tagKey == key : tagKey.startsWith(key) || tagKey.contains(' $key');
  }
}
