import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/widget/eh_alert_dialog.dart';

/// Asks whether to go on if this gallery was already queued for H@H in this app. True if it wasn't, or if that can't be told.
Future<bool> confirmRepeatedHHDownload(int gid) async {
  try {
    DateTime? time = await recommendService.hhDownloadedAt(gid);
    if (time == null) {
      return true;
    }
    String content = 'hhDownloadedBefore'.trArgs(['${time.year}', '${time.month}', '${time.day}']);
    return await Get.dialog(EHDialog(title: '${'attention'.tr}!', content: content)) == true;
  } catch (e, s) {
    log.error('Check for a repeated H@H download failed', e, s);
    return true;
  }
}
