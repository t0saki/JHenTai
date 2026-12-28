import 'package:get/get.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/pages/base/base_page_logic.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/utils/snack_util.dart';

import 'gallery_client_filter.dart';
import 'gallery_tag_enricher.dart';

/// Applies [state.searchConfig] on the device, for pages whose server side ignores it
mixin ClientFilterLogicMixin on BasePageLogic {
  GalleryTagEnricher get tagEnricher => galleryTagEnricher;

  GalleryClientFilter get clientFilter => GalleryClientFilter.fromSearchConfig(state.searchConfig);

  /// Returns a check that turns true once the load running now is superseded, so that no more tags are fetched for it
  bool Function() captureLoadCancellation();

  /// For subclass to react when the site refuses to serve more tags
  void onTagEnrichmentRefused() {}

  @override
  Future<void> applyClientFilter(List<Gallery> galleries) async {
    GalleryClientFilter filter = clientFilter;
    if (!filter.isActive) {
      return;
    }

    galleries.removeWhere((g) => !filter.passesCheapChecks(g));

    if (filter.needsTags || filter.needsPageCount) {
      bool Function() isCancelled = captureLoadCancellation();
      GalleryTagEnrichResult result = await tagEnricher.enrich(galleries, filter, isCancelled: isCancelled);
      if (!isCancelled() && !result.complete) {
        notifyEnrichmentFailed(result.siteException?.message ?? '');
        if (result.siteException != null) {
          onTagEnrichmentRefused();
        }
      }
    }

    /// Tags are translated after this hook, but terms without namespace match translated names too
    if (filter.needsTagTranslation) {
      await Future.wait(galleries.map((g) => tagTranslationService.translateTagsIfNeeded(g.tags)));
    }

    galleries.removeWhere((g) => !filter.matches(g));
  }

  void notifyEnrichmentFailed(String message) {
    snack('filterTagsFetchFailed'.tr, message, isShort: true);
  }
}
