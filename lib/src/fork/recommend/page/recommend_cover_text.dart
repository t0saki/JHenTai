import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_download.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';

/// What went wrong with a cover model, for people as far as possible
String describeRecCoverError(Object error) {
  return switch (error) {
    RecCoverModelMissingException() => 'recommendCoverModelMissing'.tr,
    RecCoverBackendUnavailableException(:RecCoverBackend backend) => 'recommendCoverBackendUnavailable'.trArgs([backend.label]),
    RecCoverInstallException(reason: RecCoverInstallError.unknownFile) => 'recommendCoverImportUnknown'.tr,
    RecCoverInstallException(reason: RecCoverInstallError.wrongFile) => 'recommendCoverDownloadWrongFile'.tr,
    RecCoverInstallException(:double? cosine) => 'recommendCoverTestFailed'.trArgs(['${cosine?.toStringAsFixed(4)}']),
    RecCoverDownloadException(reason: RecCoverDownloadError.malformedToken) => 'recommendCoverTokenMalformed'.tr,
    RecCoverDownloadException(reason: RecCoverDownloadError.unauthorized) => 'recommendCoverUnauthorized'.tr,
    RecCoverDownloadException(reason: RecCoverDownloadError.forbidden) => 'recommendCoverForbidden'.tr,
    RecCoverInterruptedException() => 'recommendCoverInterrupted'.tr,
    RecCoverDownloadException(:String message) => '${'recommendCoverDownloadFailed'.tr}: $message',
    _ => '${'failed'.tr}: $error',
  };
}

/// The same for the text of an error in the database
String describeStoredRecCoverError(String error) =>
    error.startsWith(RecCoverModelMissingException.prefix) ? 'recommendCoverModelMissing'.tr : error;

String describeRecCoverModelState(RecCoverModelState state, {required bool isBuiltIn}) {
  return switch (state) {
    RecCoverModelState.inUse => 'recommendCoverStateInUse'.tr,
    _ when isBuiltIn => 'recommendCoverStateBuiltIn'.tr,
    RecCoverModelState.installed => 'recommendCoverStateInstalled'.tr,
    RecCoverModelState.notInstalled => 'recommendCoverStateNotInstalled'.tr,
  };
}

/// eg: '74.1 MB'
String formatRecCoverSize(int bytes) => '${(bytes / 1000000).toStringAsFixed(1)} MB';
