import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_cover_models.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_cover_text.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/service/log.dart';

/// The part of the settings page about covers
class SettingRecommendCovers extends StatefulWidget {
  final RecommendService service;

  const SettingRecommendCovers({super.key, required this.service});

  @override
  State<SettingRecommendCovers> createState() => _SettingRecommendCoversState();
}

class _SettingRecommendCoversState extends State<SettingRecommendCovers> {
  /// What is going on, only one thing at a time
  _CoverTask? _task;

  /// Null before the first test
  String? _testResult;
  String? _comparison;

  /// Why the last choice of a backend was refused
  String? _backendError;

  /// Id of the model in use the three texts are about
  String? _textModel;

  /// Runs and imports use the model as well
  bool get _isIdle => _task == null && !widget.service.isRunning && widget.service.transferStep == null;

  @override
  Widget build(BuildContext context) {
    /// An import may have changed it
    String model = widget.service.stats.covers.model.id;
    if (_textModel != model) {
      _textModel = model;
      _testResult = _comparison = _backendError = null;
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildSwitch(),
        _buildBudget(),
        _buildStatus(context),
        _buildSelfTest(),
        RecommendCoverModels(
          isIdle: _isIdle,
          onBusyChanged: (isBusy) {
            if (mounted) {
              setState(() {
                _task = isBusy ? _CoverTask.models : null;

                /// It may have been about another model
                _testResult = _comparison = _backendError = null;
              });
            }
          },
        ),
        _buildBackend(context),
        _buildThreads(),
        _buildComparison(),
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
            TextSpan(text: (stats.model.isBuiltIn ? 'recommendCoverModelBuiltIn' : 'recommendCoverModelInstalled').trArgs([stats.model.id])),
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
            if (stats.backendProblem != null)
              TextSpan(
                text: '\n${(switch ((stats.backendProblem!.problem, stats.backendProblem!.isGivenUp)) {
                  (RecCoverBackendProblem.crashed, true) => 'recommendCoverBackendCrashed',
                  (RecCoverBackendProblem.crashed, false) => 'recommendCoverBackendTestCrashed',
                  (RecCoverBackendProblem.failed, true) => 'recommendCoverBackendFailed',
                  (RecCoverBackendProblem.failed, false) => 'recommendCoverBackendTestFailed',
                }).trArgs([stats.backendProblem!.backend.label])}',
                style: TextStyle(color: UIConfig.alertColor(context)),
              ),
            if (stats.isPaused)
              TextSpan(
                text: '\n${'recommendCoverPaused'.trArgs(['${RecConstants.coverMaxUnfinishedStarts}'])}',
                style: TextStyle(color: UIConfig.alertColor(context)),
              ),
            if (lastError != null)
              TextSpan(
                text: '\n${'recommendCoverLastError'.tr}: ${describeStoredRecCoverError(lastError)}',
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
      subtitle: Text(_task == _CoverTask.selfTest ? 'recommendCoverSelfTestRunning'.tr : _testResult ?? 'recommendCoverSelfTestHint'.tr),
      enabled: _isIdle,
      onTap: _runSelfTest,
    );
  }

  Widget _buildBackend(BuildContext context) {
    return Obx(
      () => ListTile(
        title: Text('recommendCoverBackend'.tr),
        subtitle: Text(
          _task == _CoverTask.backend ? 'recommendCoverSelfTestRunning'.tr : _backendError ?? 'recommendCoverBackendHint'.tr,
          style: _backendError == null || _task == _CoverTask.backend ? null : TextStyle(color: UIConfig.alertColor(context)),
        ),
        trailing: DropdownButton<RecCoverBackend>(
          value: recommendSetting.coverBackend.value,
          elevation: 4,
          alignment: AlignmentDirectional.centerEnd,
          onChanged: _isIdle ? (RecCoverBackend? backend) => _selectBackend(backend!) : null,
          items: [for (RecCoverBackend backend in recommendSetting.coverBackendOptions) DropdownMenuItem(value: backend, child: Text(backend.label))],
        ),
      ),
    );
  }

  Widget _buildThreads() {
    return Obx(
      () => ListTile(
        title: Text('recommendCoverThreads'.tr),
        trailing: DropdownButton<int>(
          value: recommendSetting.coverThreads.value,
          elevation: 4,
          alignment: AlignmentDirectional.centerEnd,
          onChanged: (int? newValue) => recommendSetting.saveCoverThreads(newValue!),
          items: [for (int option in RecommendSetting.coverThreadsOptions) DropdownMenuItem(value: option, child: Text('$option'))],
        ),
      ),
    );
  }

  Widget _buildComparison() {
    return ListTile(
      title: Text('recommendCoverCompare'.tr),
      subtitle: Text(_task == _CoverTask.comparison ? 'recommendCoverSelfTestRunning'.tr : _comparison ?? 'recommendCoverCompareHint'.tr),
      enabled: _isIdle,
      onTap: _compareBackends,
    );
  }

  Future<void> _selectBackend(RecCoverBackend backend) async {
    String? error = await _run(_CoverTask.backend, () => widget.service.selectCoverBackend(backend));
    if (mounted) {
      setState(() => _backendError = error == null ? null : 'recommendCoverBackendRefused'.trArgs([backend.label, error]));
    }
  }

  Future<void> _compareBackends() async {
    String text = '';
    String? error = await _run(_CoverTask.comparison, () async {
      text = (await widget.service.compareCoverBackends()).map(_describeResult).join('\n');
    });
    if (mounted) {
      setState(() => _comparison = error ?? text);
    }
  }

  String _describeResult(RecCoverBackendResult result) {
    String text = result.result != null
        ? _describeSelfTest(result.result!)
        : result.isAvailable
            ? '${'failed'.tr}: ${result.error}'
            : 'recommendCoverNotAvailable'.tr;
    return '${result.backend.label}: $text';
  }

  Future<void> _runSelfTest() async {
    String text = '';
    String? error = await _run(_CoverTask.selfTest, () async => text = _describeSelfTest(await widget.service.testCoverModel()));
    if (mounted) {
      setState(() => _testResult = error ?? text);
    }
  }

  String _describeSelfTest(RecCoverSelfTestResult result) =>
      'recommendCoverSelfTestResult'.trArgs([result.cosine.toStringAsFixed(4), '${result.medianMs}']);

  /// Returns what went wrong
  Future<String?> _run(_CoverTask task, Future<void> Function() action) async {
    setState(() => _task = task);
    try {
      await action();
      return null;
    } catch (e, s) {
      log.error('Use the cover model failed: ${task.name}', e, s);
      return describeRecCoverError(e);
    } finally {
      if (mounted) {
        setState(() => _task = null);
      }
    }
  }
}

enum _CoverTask { selfTest, models, backend, comparison }
