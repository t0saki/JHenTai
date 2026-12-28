/// The part of a gallery the model looks at. The same class describes favorites, background rows and live candidates.
class RecItem {
  final int gid;
  final String token;
  final String title;
  final String titleJpn;
  final String category;
  final String? uploader;

  /// Unix seconds, UTC
  final int posted;
  final int pages;

  /// 'namespace:key', tags without a namespace are stored as 'temp:key'
  final List<String> tags;

  /// First gid of the version chain when known
  final int? rootGid;

  const RecItem({
    required this.gid,
    required this.token,
    required this.title,
    this.titleJpn = '',
    required this.category,
    this.uploader,
    required this.posted,
    this.pages = 0,
    this.tags = const [],
    this.rootGid,
  });

  /// One line of the bundled background sample, see [RecConstants.backgroundAsset]
  factory RecItem.fromBackgroundJson(Map<String, dynamic> json) {
    return RecItem(
      gid: json['g'] as int,
      token: '',
      title: json['t'] as String? ?? '',
      titleJpn: json['j'] as String? ?? '',
      category: json['c'] as String? ?? '',
      uploader: json['u'] == disownedUploader ? null : json['u'] as String?,
      posted: json['p'] as int? ?? 0,
      pages: json['n'] as int? ?? 0,
      tags: [for (dynamic tag in json['x'] as List? ?? const []) normalizeTag(tag as String)],
      rootGid: json['r'] as int?,
    );
  }

  /// What the site shows for a gallery its uploader gave up. Not a person, so not a feature.
  static const String disownedUploader = '(Disowned)';

  static String normalizeTag(String tag) => tag.contains(':') ? tag : 'temp:$tag';
}

/// A row of rec_gallery: a [RecItem] plus what only the list needs
class RecGallery {
  /// [fetchedAt] of a row built from a list page, whose tags are still to be fetched
  static const int provisional = 0;

  final RecItem item;
  final double rating;
  final String thumb;

  /// Unix seconds of the gdata answer, or [provisional]
  final int fetchedAt;

  const RecGallery({required this.item, this.rating = 0, this.thumb = '', required this.fetchedAt});

  int get gid => item.gid;

  /// Whether tags are known. False for provisional rows and for galleries gdata has no data of (category '').
  bool get hasMetadata => fetchedAt != provisional && item.category.isNotEmpty;

  static const List<String> columns = [
    'gid', 'token', 'title', 'title_jpn', 'category', 'uploader', 'posted', 'pages', 'rating', 'thumb', 'tags', 'root_gid', 'fetched_at', //
  ];

  /// Values in the order of [columns]
  List<Object?> toRow() {
    return [
      item.gid,
      item.token,
      item.title,
      item.titleJpn,
      item.category,
      item.uploader,
      item.posted,
      item.pages,
      rating,
      thumb,
      item.tags.map(RecItem.normalizeTag).join('\n'),
      item.rootGid,
      fetchedAt,
    ];
  }

  factory RecGallery.fromRow(Map<String, Object?> row) {
    String tags = row['tags'] as String;
    return RecGallery(
      item: RecItem(
        gid: row['gid'] as int,
        token: row['token'] as String,
        title: row['title'] as String,
        titleJpn: row['title_jpn'] as String,
        category: row['category'] as String,
        uploader: row['uploader'] as String?,
        posted: row['posted'] as int,
        pages: row['pages'] as int,
        tags: tags.isEmpty ? const [] : tags.split('\n'),
        rootGid: row['root_gid'] as int?,
      ),
      rating: (row['rating'] as num).toDouble(),
      thumb: row['thumb'] as String,
      fetchedAt: row['fetched_at'] as int,
    );
  }
}
