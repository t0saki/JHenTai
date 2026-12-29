import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:jhentai/src/fork/recommend/cover/rec_cover_download.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:path/path.dart';

RecPickedFiles recPickedFiles = RecPickedFiles();

/// The picker of a phone copies the file for the app and leaves the copy there. Its own clean-up isn't used: on iOS that deletes all temporary
/// files of the app, whoever needs them.
class RecPickedFiles {
  final String _operatingSystem;
  final List<Directory> Function()? _directories;

  RecPickedFiles({String? operatingSystem, List<Directory> Function()? directories})
      : _operatingSystem = operatingSystem ?? Platform.operatingSystem,
        _directories = directories;

  /// Where such copies can be. The picker of iOS uses 'tmp' next to the documents, which is not the directory path_provider calls the temporary
  /// one.
  @visibleForTesting
  List<Directory> get directories =>
      _directories?.call() ??
      [
        pathService.tempDir,
        if (_operatingSystem == 'ios') ...[
          Directory.systemTemp,
          if (pathService.appDocDir != null) Directory(join(pathService.appDocDir!.parent.path, 'tmp')),
        ],
      ];

  /// Deletes the file at [path], which came from the picker, if it is such a copy. On a desktop it is the file of the user. Never throws.
  void deleteCopy(String path) {
    if (_operatingSystem != 'android' && _operatingSystem != 'ios') {
      return;
    }
    try {
      /// The same directory may have several paths, eg: /var and /private/var
      String file = File(path).resolveSymbolicLinksSync();
      if (directories.where((directory) => directory.existsSync()).any((directory) => isWithin(directory.resolveSymbolicLinksSync(), file))) {
        File(file).deleteSync();
      }
    } catch (e) {
      log.warning('Delete the copy of the file picker failed', RecCoverDownloader.describeSafely(e));
    }
  }
}
