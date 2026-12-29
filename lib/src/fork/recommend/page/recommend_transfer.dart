import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_picked_file.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_transfer_dialogs.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/utils/toast_util.dart';

/// The entries of the settings page that export and import the data of the recommender
class RecommendTransfer extends StatefulWidget {
  final RecommendService service;

  const RecommendTransfer({super.key, required this.service});

  @override
  State<RecommendTransfer> createState() => _RecommendTransferState();
}

class _RecommendTransferState extends State<RecommendTransfer> {
  /// The picker of iOS can't be opened twice, and nothing keeps the user from tapping again before it is there
  bool _isPicking = false;

  RecommendService get service => widget.service;

  @override
  Widget build(BuildContext context) {
    RecTransferStep? step = service.transferStep;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          title: Text('recommendExport'.tr),
          subtitle: Text(step == RecTransferStep.exporting ? 'recommendExporting'.tr : 'recommendExportHint'.tr),
          trailing: step == RecTransferStep.exporting ? _buildBusy() : null,
          enabled: step == null,
          onTap: _export,
        ),
        ListTile(
          title: Text('recommendImport'.tr),
          subtitle: Text(
            step != RecTransferStep.importing
                ? 'recommendImportHint'.tr
                : service.isRunning
                    ? 'recommendCoverWaiting'.tr
                    : 'recommendImporting'.tr,
          ),
          trailing: step == RecTransferStep.importing ? _buildBusy() : null,
          enabled: step == null && !service.isRunning,
          onTap: _import,
        ),
      ],
    );
  }

  Widget _buildBusy() => const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2));

  Future<void> _export() async {
    if (!_checkLogin()) {
      return;
    }
    try {
      List<RecCoverModelSpec> models = service.exportableModels;
      bool? withModels = await Get.dialog<bool>(RecommendExportDialog(modelSize: models.fold(0, (size, model) => size + model.fileSize)));
      if (withModels == null) {
        return;
      }
      File file = await service.exportData(withModels: withModels);
      await Get.dialog(RecommendExportedDialog(file: file, size: file.lengthSync()));
    } catch (e, s) {
      _showError('Export the data of the recommender failed', e, s);
    }
  }

  Future<void> _import() async {
    if (_isPicking || !_checkLogin()) {
      return;
    }
    _isPicking = true;
    String? path;
    try {
      /// Without a filter: what counts as a zip file depends on where the file comes from
      FilePickerResult? result = await FilePicker.platform.pickFiles(allowCompression: false, compressionQuality: 0);
      path = result?.files.single.path;
      if (path != null && await service.importData(path, confirm: _confirm)) {
        toast('success'.tr);
      }
    } catch (e, s) {
      _showError('Import the data of the recommender failed', e, s);
    } finally {
      _isPicking = false;
      if (path != null) {
        recPickedFiles.deleteCopy(path);
      }
    }
  }

  Future<bool> _confirm(RecImportSummary summary) async => await Get.dialog<bool>(RecommendImportDialog(summary: summary)) ?? false;

  bool _checkLogin() {
    if (!userSetting.hasLoggedIn()) {
      toast('needLoginToOperate'.tr);
      return false;
    }
    return true;
  }

  void _showError(String what, Object e, StackTrace s) {
    /// Others may contain paths
    log.error(what, e is RecTransferException ? e : RecTransfer.describeSafely(e), s);
    toast(describeRecTransferError(e), isShort: false);
  }
}
