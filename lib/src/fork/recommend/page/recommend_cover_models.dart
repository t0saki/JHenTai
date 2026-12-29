import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_cover_text.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_cover_token_dialog.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_picked_file.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_service_builder.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:jhentai/src/widget/eh_alert_dialog.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// The list of cover models: which there are, and to install, use and delete them
class RecommendCoverModels extends StatefulWidget {
  /// False while something else uses the model
  final bool isIdle;

  /// While something is done here that others must not disturb
  final ValueChanged<bool> onBusyChanged;

  const RecommendCoverModels({super.key, required this.isIdle, required this.onBusyChanged});

  @override
  State<RecommendCoverModels> createState() => _RecommendCoverModelsState();
}

class _RecommendCoverModelsState extends State<RecommendCoverModels> {
  /// What went wrong last, and with which model
  ({String model, String text})? _error;

  /// The picker of iOS can't be opened twice, and nothing keeps the user from tapping again before it is there
  bool _isPicking = false;

  @override
  Widget build(BuildContext context) {
    return RecommendServiceBuilder(
      ids: const [RecommendService.coverModelsId],
      builder: (context, service) => ExpansionTile(
        title: Text('recommendCoverModels'.tr),
        subtitle: Text('recommendCoverModelsHint'.tr),
        children: [
          for (({RecCoverModelSpec model, RecCoverModelState state}) entry in service.coverModels) _buildModel(context, service, entry.model, entry.state),
        ],
      ),
    );
  }

  Widget _buildModel(BuildContext context, RecommendService service, RecCoverModelSpec model, RecCoverModelState state) {
    RecCoverModelDownload? download = service.coverDownload?.model.id == model.id ? service.coverDownload : null;
    return ListTile(
      title: Text('${model.id} · ${formatRecCoverSize(model.fileSize)}'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(model.description.tr),
          Text(
            describeRecCoverModelState(state, isBuiltIn: model.isBuiltIn),
            style: state == RecCoverModelState.inUse ? TextStyle(color: UIConfig.primaryColor(context)) : null,
          ),
          if (_error?.model == model.id) Text(_error!.text, style: TextStyle(color: UIConfig.alertColor(context))),
          if (download != null) ..._buildDownload(service, download) else _buildActions(service, model, state),
        ],
      ),
    );
  }

  List<Widget> _buildDownload(RecommendService service, RecCoverModelDownload download) {
    RecSyncProgress? progress = download.progress;
    return [
      const SizedBox(height: 8),
      LinearProgressIndicator(minHeight: 2, value: recProgressFraction(progress)),
      Row(
        children: [
          Expanded(
            child: Text(
              switch (download.step) {
                RecCoverDownloadStep.downloading =>
                  '${formatRecCoverSize(progress?.done ?? 0)} / ${formatRecCoverSize(progress?.total ?? download.model.fileSize)}',
                RecCoverDownloadStep.waiting => 'recommendCoverWaiting'.tr,
                RecCoverDownloadStep.checking => 'recommendCoverChecking'.tr,
              },
            ),
          ),
          if (download.step != RecCoverDownloadStep.checking) TextButton(onPressed: service.cancelCoverDownload, child: Text('cancel'.tr)),
        ],
      ),
    ];
  }

  Widget _buildActions(RecommendService service, RecCoverModelSpec model, RecCoverModelState state) {
    Widget button(String text, VoidCallback action, {bool isEnabled = true}) => TextButton(onPressed: isEnabled ? action : null, child: Text(text.tr));

    bool isMissing = state == RecCoverModelState.notInstalled;
    return Wrap(
      spacing: 8,
      children: [
        if (isMissing) ...[
          button('download', () => _download(service, model), isEnabled: service.coverDownload == null),
          button('recommendCoverImport', () => _import(service, model), isEnabled: widget.isIdle),
          button('recommendCoverOpenPage', () => launchUrlString(model.origin!.page, mode: LaunchMode.externalApplication)),
        ],
        if (state == RecCoverModelState.installed)
          button('recommendCoverUse', () => _run(model, () => service.useCoverModel(model)), isEnabled: widget.isIdle),
        if (!isMissing && !model.isBuiltIn) button('delete', () => _delete(service, model), isEnabled: widget.isIdle),
      ],
    );
  }

  Future<void> _download(RecommendService service, RecCoverModelSpec model) async {
    if (!model.origin!.needsToken) {
      return _startDownload(service, model, null);
    }
    await Get.dialog<String>(RecommendCoverTokenDialog(model: model)).then((token) => token == null ? null : _startDownload(service, model, token));
  }

  /// Not async and without [token] in the closure, so that it isn't kept while the download is waited for
  Future<void> _startDownload(RecommendService service, RecCoverModelSpec model, String? token) {
    Future<void> download = service.downloadCoverModel(model, token: token);
    return _show(model, () => download);
  }

  /// Any model may be in the file, not only [model]
  Future<void> _import(RecommendService service, RecCoverModelSpec model) async {
    if (_isPicking) {
      return;
    }
    _isPicking = true;
    String? path;
    try {
      /// Android knows no type for this extension, so there is no filter
      FilePickerResult? result = await FilePicker.platform.pickFiles(allowCompression: false, compressionQuality: 0);
      path = result?.files.single.path;
      if (path != null) {
        String picked = path;
        await _run(model, () async {
          RecCoverModelSpec imported = await service.importCoverModel(picked);
          log.info('Imported ${imported.id}');
        });
      }
    } catch (e, s) {
      log.error('Pick a cover model failed', e, s);
      toast('failed'.tr);
    } finally {
      _isPicking = false;
      if (path != null) {
        recPickedFiles.deleteCopy(path);
      }
    }
  }

  Future<void> _delete(RecommendService service, RecCoverModelSpec model) async {
    if (await Get.dialog(EHDialog(title: '${'delete'.tr}?', content: model.id)) == true) {
      await _run(model, () => service.deleteCoverModel(model));
    }
  }

  Future<void> _run(RecCoverModelSpec model, Future<void> Function() action) async {
    widget.onBusyChanged(true);
    try {
      await _show(model, action);
    } finally {
      widget.onBusyChanged(false);
    }
  }

  /// Says how [action] ended
  Future<void> _show(RecCoverModelSpec model, Future<void> Function() action) async {
    setState(() => _error = null);
    String? error;
    try {
      await action();
      toast('success'.tr);
    } on RecSyncException catch (e) {
      log.info('The cover model ${model.id} was not installed: $e');
    } catch (e, s) {
      log.error('Change the cover model ${model.id} failed', e, s);
      error = describeRecCoverError(e);
    }
    if (mounted) {
      setState(() => _error = error == null ? null : (model: model.id, text: error));
    }
  }
}
