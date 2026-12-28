import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/toast_util.dart';

/// The part of the settings page about covers
class SettingRecommendCovers extends StatefulWidget {
  final RecommendService service;

  const SettingRecommendCovers({super.key, required this.service});

  @override
  State<SettingRecommendCovers> createState() => _SettingRecommendCoversState();
}

class _SettingRecommendCoversState extends State<SettingRecommendCovers> {
  bool _isTesting = false;
  bool _isSwitching = false;

  /// Null before the first test of the current model
  String? _testResult;

  /// Null if the last import worked
  String? _importError;

  /// Runs use the model as well
  bool get _isIdle => !_isTesting && !_isSwitching && !widget.service.isRunning;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildSwitch(),
        _buildBudget(),
        _buildStatus(context),
        _buildSelfTest(),
        _buildImport(context),
        if (widget.service.stats.covers.model.isImported) _buildUseBuiltIn(),
      ],
    );
  }

  Widget _buildSwitch() {
    return Obx(
      () => SwitchListTile(
        title: Text('recommendUseCovers'.tr),
        subtitle: Text('recommendUseCoversHint'.tr),
        value: recommendSetting.useCovers.value,
        onChanged: widget.service.setUseCovers,
      ),
    );
  }

  Widget _buildBudget() {
    return Obx(
      () => ListTile(
        title: Text('recommendCoversPerRefresh'.tr),
        trailing: DropdownButton<int>(
          value: recommendSetting.coversPerRefresh.value,
          elevation: 4,
          alignment: AlignmentDirectional.centerEnd,
          onChanged: (int? newValue) => recommendSetting.saveCoversPerRefresh(newValue!),
          items: [for (int option in RecommendSetting.coversPerRefreshOptions) DropdownMenuItem(value: option, child: Text('$option'))],
        ),
      ),
    );
  }

  Widget _buildStatus(BuildContext context) {
    RecCoverStats stats = widget.service.stats.covers;
    RecCoverHeadMeta? head = stats.head;
    String? lastError = stats.lastError;
    return ListTile(
      title: Text('recommendCoverStatus'.tr),
      subtitle: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: (stats.model.isImported ? 'recommendCoverModelImported' : 'recommendCoverModelBuiltIn').trArgs([stats.model.id])),
            const TextSpan(text: '\n'),
            TextSpan(
              text: 'recommendCoversEmbedded'.trArgs([
                formatRecCount(stats.embeddedFavorites),
                formatRecCount(math.min(RecConstants.coverFavoritesTarget, widget.service.stats.favorites)),
                '${formatRecCount(stats.embeddedCandidates)} / ${formatRecCount(widget.service.stats.candidates)}',
              ]),
            ),
            const TextSpan(text: '\n'),
            TextSpan(
              text: head == null
                  ? 'recommendNoCoverHead'.trArgs(['${RecConstants.coverMinPositives}', '${RecConstants.coverMinNegatives}'])
                  : 'recommendCoverHead'.trArgs([formatRecTime(head.trainedAt), formatRecCount(head.nPos), formatRecCount(head.nNeg)]),
            ),
            if (stats.isPaused)
              TextSpan(
                text: '\n${'recommendCoverPaused'.trArgs(['${RecConstants.coverMaxUnfinishedStarts}'])}',
                style: TextStyle(color: UIConfig.alertColor(context)),
              ),
            if (lastError != null)
              TextSpan(
                text: '\n${'recommendCoverLastError'.tr}: ${_describeError(lastError)}',
                style: TextStyle(color: UIConfig.alertColor(context)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelfTest() {
    return ListTile(
      title: Text('recommendCoverSelfTest'.tr),
      subtitle: Text(_isTesting ? 'recommendCoverSelfTestRunning'.tr : _testResult ?? 'recommendCoverSelfTestHint'.tr),
      enabled: _isIdle,
      onTap: _runSelfTest,
    );
  }

  Widget _buildImport(BuildContext context) {
    String text = _importError ?? 'recommendCoverImportHint'.trArgs([importableCoverModel.importPage!, importableCoverModel.importFileName!]);
    return ListTile(
      title: Text('recommendCoverImport'.tr),
      subtitle: Text(
        _isSwitching ? 'recommendCoverImportRunning'.tr : text,
        style: _importError == null || _isSwitching ? null : TextStyle(color: UIConfig.alertColor(context)),
      ),
      enabled: _isIdle,
      onTap: _importModel,
    );
  }

  Widget _buildUseBuiltIn() {
    return ListTile(
      title: Text('recommendCoverUseBuiltIn'.tr),
      subtitle: Text('recommendCoverUseBuiltInHint'.tr),
      enabled: _isIdle,
      onTap: () => _switchModel(widget.service.useBuiltInCoverModel),
    );
  }

  Future<void> _importModel() async {
    try {
      /// Android knows no type for this extension, so there is no filter
      FilePickerResult? result = await FilePicker.platform.pickFiles(allowCompression: false, compressionQuality: 0);
      String? path = result?.files.single.path;
      if (path != null) {
        await _switchModel(() => widget.service.importCoverModel(path));
      }
    } catch (e, s) {
      log.error('Pick a cover model failed', e, s);
      toast('failed'.tr);
    } finally {
      await _deletePickedCopy();
    }
  }

  /// The picker of a phone copies the file into the cache of the app
  Future<void> _deletePickedCopy() async {
    try {
      await FilePicker.platform.clearTemporaryFiles();
    } catch (e) {
      log.debug('The file picker has no copy to delete: $e');
    }
  }

  Future<void> _switchModel(Future<void> Function() action) async {
    setState(() {
      _isSwitching = true;
      _importError = null;
    });
    String? error;
    try {
      await action();
      toast('success'.tr);
    } on RecCoverImportException catch (e) {
      log.warning('The cover model was not imported', e);
      error = e.isUnknownFile
          ? 'recommendCoverImportUnknown'.trArgs([importableCoverModel.importPage!, importableCoverModel.importFileName!])
          : 'recommendCoverImportTestFailed'.trArgs([e.cosine!.toStringAsFixed(4)]);
    } catch (e, s) {
      log.error('Switch the cover model failed', e, s);
      error = '${'failed'.tr}: $e';
    }
    if (mounted) {
      setState(() {
        _isSwitching = false;
        _importError = error;
        _testResult = error == null ? null : _testResult;
      });
    }
  }

  Future<void> _runSelfTest() async {
    setState(() => _isTesting = true);
    String text;
    try {
      RecCoverSelfTestResult result = await widget.service.testCoverModel();
      text = 'recommendCoverSelfTestResult'.trArgs([result.cosine.toStringAsFixed(4), '${result.medianMs}']);
    } catch (e, s) {
      log.error('Test of the cover model failed', e, s);
      text = '${'failed'.tr}: ${_describeError('$e')}';
    }
    if (mounted) {
      setState(() {
        _isTesting = false;
        _testResult = text;
      });
    }
  }

  String _describeError(String error) => error.startsWith(RecCoverModelMissingException.prefix) ? 'recommendCoverModelMissing'.tr : error;
}
