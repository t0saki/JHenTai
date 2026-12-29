import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_cover_text.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:jhentai/src/utils/screen_size_util.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:path/path.dart';
import 'package:share_plus/share_plus.dart';

/// What went wrong, for people
String describeRecTransferError(Object error) {
  if (error is! RecTransferException) {
    return 'failed'.tr;
  }
  return switch (error.reason) {
    RecTransferError.notLoggedIn => 'needLoginToOperate'.tr,
    RecTransferError.busy => 'recommendBusy'.tr,
    RecTransferError.unknownFile => 'recommendImportUnknown'.tr,
    RecTransferError.newerVersion => 'recommendImportNewer'.tr,
    RecTransferError.damaged => 'recommendImportDamaged'.tr,
    RecTransferError.otherAccount => 'recommendImportOtherAccount'.tr,
    RecTransferError.modelFailed => 'recommendTransferModelFailed'.trArgs([error.model ?? '?']),
    RecTransferError.storage => 'recommendTransferStorage'.tr,
    RecTransferError.other => 'failed'.tr,
  };
}

/// Results in whether to export the models as well, or in null
class RecommendExportDialog extends StatefulWidget {
  /// Bytes of all models that can be exported, 0 if there are none
  final int modelSize;

  const RecommendExportDialog({super.key, required this.modelSize});

  @override
  State<RecommendExportDialog> createState() => _RecommendExportDialogState();
}

class _RecommendExportDialogState extends State<RecommendExportDialog> {
  bool _withModels = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('recommendExport'.tr),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('recommendExportPrivacy'.tr),
            if (widget.modelSize > 0)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text('recommendExportModels'.trArgs([formatRecCoverSize(widget.modelSize)])),
                value: _withModels,
                onChanged: (value) => setState(() => _withModels = value!),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: backRoute, child: Text('cancel'.tr)),
        TextButton(onPressed: () => backRoute(result: _withModels), child: Text('OK'.tr)),
      ],
    );
  }
}

/// Hands the exported [file] to the user
class RecommendExportedDialog extends StatefulWidget {
  final File file;

  /// In bytes
  final int size;
  final String operatingSystem;

  RecommendExportedDialog({super.key, required this.file, required this.size, String? operatingSystem})
      : operatingSystem = operatingSystem ?? Platform.operatingSystem;

  bool get isMobile => operatingSystem == 'android' || operatingSystem == 'ios';

  @override
  State<RecommendExportedDialog> createState() => _RecommendExportedDialogState();
}

class _RecommendExportedDialogState extends State<RecommendExportedDialog> {
  bool _isBusy = false;

  /// See [_deleteCopyOfPicker]
  bool _isCopyWanted = false;

  bool get _canSave => !widget.isMobile || widget.size <= RecConstants.transferMaxSaveSize;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('recommendExported'.tr),
      content: Text([
        '${basename(widget.file.path)}\n${formatRecCoverSize(widget.size)}',
        if (!_canSave) 'recommendExportTooLarge'.tr,
      ].join('\n\n')),
      actions: [
        TextButton(onPressed: backRoute, child: Text('recommendClose'.tr)),
        if (_canSave) TextButton(onPressed: _isBusy ? null : () => _run(_save), child: Text('recommendSaveTo'.tr)),
        if (widget.isMobile) TextButton(onPressed: _isBusy ? null : () => _run(_share), child: Text('recommendShare'.tr)),
      ],
    );
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _isBusy = true);
    try {
      await action();
    } catch (e, s) {
      log.error('Hand over the exported file failed', RecTransfer.describeSafely(e), s);
      toast('failed'.tr);
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  Future<void> _save() async {
    String name = basename(widget.file.path);
    String? target;
    if (widget.isMobile) {
      Uint8List bytes = await widget.file.readAsBytes();
      if (widget.operatingSystem == 'ios') {
        target = await _saveOnIos(name, bytes);
      } else {
        target = await FilePicker.platform.saveFile(fileName: name, bytes: bytes);
      }
    } else {
      target = await FilePicker.platform.saveFile(fileName: name);
      if (target != null) {
        await widget.file.copy(target);
      }
    }
    if (target != null) {
      toast('success'.tr);
    }
  }

  Future<String?> _saveOnIos(String name, Uint8List bytes) async {
    /// The app may end while the picker is open, and never get to the clean-up
    if (!_isCopyWanted) {
      await recommendService.noteSavedCopy(name);
    }
    String? target;
    try {
      return target = await FilePicker.platform.saveFile(fileName: name, bytes: bytes);
    } finally {
      await _deleteCopyOfPicker(name, target);
      await recommendService.forgetSavedCopy();
    }
  }

  /// On iOS the picker first writes the file into the documents of the app, and leaves it there, where everybody can see it and backups include
  /// it. Unless that is where the user wants it, or wanted it before.
  Future<void> _deleteCopyOfPicker(String name, String? target) async {
    Directory? documents = pathService.appDocDir;
    if (documents == null) {
      return;
    }
    File copy = File(join(documents.path, name));

    /// The same path may begin with /private
    _isCopyWanted = _isCopyWanted || (target?.endsWith(copy.path) ?? false);
    if (!_isCopyWanted && await copy.exists()) {
      await copy.delete();
    }
  }

  Future<void> _share() async {
    await Share.shareXFiles(
      [XFile(widget.file.path, mimeType: 'application/zip')],

      /// An iPad shows nothing without it
      sharePositionOrigin: Rect.fromLTWH(0, 0, fullScreenWidth, screenHeight * 2 / 3),
    );
  }
}

/// Says what is in the file. Results in true if the user wants it.
class RecommendImportDialog extends StatelessWidget {
  final RecImportSummary summary;

  const RecommendImportDialog({super.key, required this.summary});

  @override
  Widget build(BuildContext context) {
    List<({String model, int count, bool isUsable})> useless = summary.covers.where((row) => !row.isUsable).toList();
    String covers = summary.covers.map((row) => '${row.model} ${formatRecCount(row.count)}').join(', ');
    String models = summary.newModels.map((model) => '${model.id} (${formatRecCoverSize(model.fileSize)})').join(', ');
    TextStyle alert = TextStyle(color: UIConfig.alertColor(context));
    return AlertDialog(
      title: Text('${'recommendImport'.tr}?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('recommendImportSource'.trArgs([formatRecTime(summary.createdAt), summary.app, summary.platform])),
            Text('recommendImportFavorites'.trArgs([formatRecCount(summary.favorites)])),
            Text('recommendImportCovers'.trArgs([covers.isEmpty ? '0' : covers])),
            if (models.isNotEmpty) Text('recommendImportModels'.trArgs([models])),
            if (useless.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('recommendImportUselessCovers'.trArgs([useless.map((row) => row.model).join(', '), summary.activeModel.id]), style: alert),
            ],
            const SizedBox(height: 12),
            Text('recommendImportConfirm'.tr, style: alert),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: backRoute, child: Text('cancel'.tr)),
        TextButton(onPressed: () => backRoute(result: true), child: Text('OK'.tr)),
      ],
    );
  }
}
