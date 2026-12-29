import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_image.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_source.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:path/path.dart' as p;

import '../../filter_test_util.dart';

const String testModelId = 'model';

const RecCoverModelSpec testCoverSpec = RecCoverModelSpec(
  id: testModelId,
  description: 'description',
  fileSize: 1,
  asset: 'model.onnx',
  inputSize: 2,
  mean: [0, 0, 0],
  std: [1, 1, 1],
  dimension: 3,
  inputName: 'in',
  outputName: 'out',
  openDimensions: {},
  int8Scale: 254,
  selfTestImageAsset: 'image',
  selfTestVectorAsset: 'vector',
);

RecCoverHeadMeta buildHeadMeta({
  int version = 1,
  String model = testModelId,
  int trainedAt = 1798400000,
  int embeddedPositives = 600,
  int embeddedNegatives = 1500,
}) {
  return RecCoverHeadMeta(
    version: version,
    model: model,
    trainedAt: trainedAt,
    nPos: 600,
    nNeg: 1500,
    embeddedPositives: embeddedPositives,
    embeddedNegatives: embeddedNegatives,
    durationMs: 5,
  );
}

/// The content of the file of [importableTestSpec], and of [otherTestSpec]
const String importableTestBytes = 'a better model';
const String otherTestBytes = 'yet another model';

const RecCoverModelSpec importableTestSpec = RecCoverModelSpec(
  id: 'imported',
  description: 'description',
  fileSize: 14,
  origin: RecCoverModelOrigin(
    url: 'https://models.test/model.onnx',
    sha256: '570f1c620892c34d54f158f17366bab760d93b06ab9e1bdd3efbf7f97ce73a35',
    page: 'https://models.test',
    needsToken: true,
  ),
  inputSize: 2,
  mean: [0, 0, 0],
  std: [1, 1, 1],
  dimension: 3,
  inputName: 'in',
  outputName: 'out',
  openDimensions: {},
  int8Scale: 254,
  selfTestImageAsset: 'image',
  selfTestVectorAsset: 'vector',
);

const RecCoverModelSpec otherTestSpec = RecCoverModelSpec(
  id: 'other',
  description: 'description',
  fileSize: 17,
  origin: RecCoverModelOrigin(
    url: 'https://models.test/other.onnx',
    sha256: 'f543132a84a0281257e5797642fec347c0c3a770c3cba8991b3587f0fccc8eb1',
    page: 'https://models.test',
    needsToken: false,
  ),
  inputSize: 2,
  mean: [0, 0, 0],
  std: [1, 1, 1],
  dimension: 3,
  inputName: 'in',
  outputName: 'out',
  openDimensions: {},
  int8Scale: 254,
  selfTestImageAsset: 'image',
  selfTestVectorAsset: 'vector',
);

/// Default settings for every test, which are saved in memory only. Those of Android, whose backends can be told apart best.
void setUpCoverSettings() {
  setUpWithoutDatabase();
  RecommendSetting original = recommendSetting;
  setUp(() => recommendSetting = RecommendSetting(operatingSystem: 'android'));
  tearDown(() => recommendSetting = original);
}

/// A store in a new directory, which is deleted after the test
RecCoverModelStore buildModelStore() {
  Directory dir = Directory.systemTemp.createTempSync('jhentai_rec_cover_test_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return RecCoverModelStore(models: const [testCoverSpec, importableTestSpec, otherTestSpec], directory: () => Directory(p.join(dir.path, 'models')));
}

/// Of the test pictures below: a picture of the number 3, and its embedding
Future<ByteData> loadTestAsset(String asset) async => ByteData.sublistView(
      asset == 'image' ? Uint8List.fromList([3, 0]) : Float32List.fromList([0.5, 3 / 255 - 0.5, 1]),
    );

/// The bytes are the two lowest bytes of the number in the url, eg: 'https://ehgt.org/20005.webp'
class FakeCoverSource implements RecCoverSource {
  final List<String> urls = [];
  FutureOr<void> Function(String url) onLoad = (_) {};

  @override
  Future<Uint8List> load(String url, {RecCancelToken? cancelToken}) async {
    urls.add(url);
    await Future.any([Future.sync(() => onLoad(url)), if (cancelToken != null) cancelToken.whenCancelled]);
    if (cancelToken?.isCancelled ?? false) {
      throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
    }
    int number = int.parse(RegExp(r'(\d+)').firstMatch(url)!.group(1)!);
    return Uint8List.fromList([number & 255, (number >> 8) & 255]);
  }
}

/// A picture of 2 x 2 in one color, whose red is 255 for odd numbers
Future<RecCoverPixels> fakeDecodeCover(Uint8List bytes, int size) async => (
      rgba: Uint8List.fromList([
        for (int i = 0; i < size * size; i++) ...[bytes[0].isOdd ? 255 : 0, bytes[0], bytes[1], 255],
      ]),
      width: size,
      height: size,
    );

/// The embedding points to where the color is
class FakeCoverEncoder implements RecCoverEncoder {
  int loads = 0;
  int embeds = 0;
  int releases = 0;
  FutureOr<void> Function() onLoad = () {};
  FutureOr<void> Function() onEmbed = () {};
  FutureOr<void> Function() onRelease = () {};
  Float32List Function(Float32List nchw) output = (nchw) => Float32List.fromList([nchw[0] - 0.5, nchw[4] - 0.5, 1]);

  @override
  Future<void> load() async {
    loads++;
    await onLoad();
  }

  @override
  Future<Float32List> embed(Float32List nchw) async {
    embeds++;
    await onEmbed();
    return output(nchw);
  }

  @override
  Future<void> release() async {
    releases++;
    await onRelease();
  }
}
