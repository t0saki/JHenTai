/// Everything that depends on one model file. Another model is another entry of [recCoverModels], and an entry in
/// test/fork/recommend/cover/make_self_test_assets.py, which makes its [selfTestVectorAsset].
class RecCoverModelSpec {
  /// Stored with every embedding and head, and the name the user sees. Rows of another id are ignored and replaced.
  final String id;

  /// Key of the text that says what it is good for
  final String description;

  /// Size of the file in bytes
  final int fileSize;

  /// Of the bundled model. Not part of the repository, so it may be missing. Null if [origin] isn't.
  final String? asset;

  /// Of a model that is not a part of the app
  final RecCoverModelOrigin? origin;

  /// Width and height of the input
  final int inputSize;

  /// Whether the model takes blue first. [mean] and [std] are in the order of the model.
  final bool isBgr;

  /// Per channel, for values of 0..1
  final List<double> mean;
  final List<double> std;

  /// Length of the output
  final int dimension;
  final String inputName;

  /// The only output that is computed
  final String outputName;

  /// Names of the dimensions the file leaves open, and what they are here. Backends other than the CPU need to know them in advance.
  final Map<String, int> openDimensions;

  /// Embeddings are stored as round(x * scale) in int8, larger values are clipped
  final double int8Scale;

  /// A picture of [inputSize] x [inputSize], and the normalized embedding the offline reference gives for it as little-endian float32
  final String selfTestImageAsset;
  final String selfTestVectorAsset;

  const RecCoverModelSpec({
    required this.id,
    required this.description,
    required this.fileSize,
    this.asset,
    this.origin,
    required this.inputSize,
    this.isBgr = false,
    required this.mean,
    required this.std,
    required this.dimension,
    required this.inputName,
    required this.outputName,
    required this.openDimensions,
    required this.int8Scale,
    required this.selfTestImageAsset,
    required this.selfTestVectorAsset,
  }) : assert((asset == null) != (origin == null));

  bool get isBuiltIn => asset != null;
}

/// Where the user gets the file of a model, to download it in the app or to import it
class RecCoverModelOrigin {
  final String url;

  /// In lower case
  final String sha256;

  /// For people, says what the terms are
  final String page;

  /// Only given to people who accepted the terms on [page], who have to send their token of Hugging Face. Such a file must be neither in the
  /// repository nor in the app.
  final bool needsToken;

  const RecCoverModelOrigin({required this.url, required this.sha256, required this.page, required this.needsToken});
}

const List<double> _half = [0.5, 0.5, 0.5];
const List<double> _imageNetMean = [0.485, 0.456, 0.406];
const List<double> _imageNetStd = [0.229, 0.224, 0.225];
const Map<String, int> _open384 = {'batch': 1, 'height': 384, 'width': 384};

const RecCoverModelSpec builtInCoverModel = RecCoverModelSpec(
  id: 'anime_ages_mnv3_384',
  description: 'recommendCoverModelAges',
  fileSize: 16798165,
  asset: 'assets/fork/cover/anime_ages_mnv3_384.onnx',
  inputSize: 384,
  mean: _half,
  std: _half,
  dimension: 1280,
  inputName: 'input',
  outputName: 'feat',
  openDimensions: _open384,
  int8Scale: 254,
  selfTestImageAsset: 'assets/fork/cover/self_test.png',
  selfTestVectorAsset: 'assets/fork/cover/anime_ages_mnv3_384_self_test.f32',
);

const RecCoverModelSpec mobileNetV4CoverModel = RecCoverModelSpec(
  id: 'animetimm_mnv4s_384',
  description: 'recommendCoverModelMnv4s',
  fileSize: 74103306,
  origin: RecCoverModelOrigin(
    url: 'https://huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full/resolve/c5708e3608a432795b58d77b697f3c8a3d02f450/model.onnx',
    sha256: '5d04dada1d3b07ae91cc225307bb522a3137c2f18ca9fcd2b251692ca7ba0c4f',
    page: 'https://huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full',
    needsToken: true,
  ),
  inputSize: 384,
  mean: _imageNetMean,
  std: _imageNetStd,
  dimension: 1280,
  inputName: 'input',
  outputName: 'embedding',
  openDimensions: _open384,
  int8Scale: 254,
  selfTestImageAsset: 'assets/fork/cover/self_test.png',
  selfTestVectorAsset: 'assets/fork/cover/animetimm_mnv4s_384_self_test.f32',
);

const RecCoverModelSpec mobileNetV3CoverModel = RecCoverModelSpec(
  id: 'animetimm_mnv3l_384',
  description: 'recommendCoverModelMnv3l',
  fileSize: 80961230,
  origin: RecCoverModelOrigin(
    url: 'https://huggingface.co/animetimm/mobilenetv3_large_100.dbv4-full/resolve/c78f5c46f7ce8ba0dab4d73fa6db08f0409cc031/model.onnx',
    sha256: '4d461868c63855127eb3436f4f23c1fb213447cb7d4d91013467228f2ce952c1',
    page: 'https://huggingface.co/animetimm/mobilenetv3_large_100.dbv4-full',
    needsToken: true,
  ),
  inputSize: 384,
  mean: _imageNetMean,
  std: _imageNetStd,
  dimension: 1280,
  inputName: 'input',
  outputName: 'embedding',
  openDimensions: _open384,
  int8Scale: 254,
  selfTestImageAsset: 'assets/fork/cover/self_test.png',
  selfTestVectorAsset: 'assets/fork/cover/animetimm_mnv3l_384_self_test.f32',
);

const RecCoverModelSpec wdVitCoverModel = RecCoverModelSpec(
  id: 'wd_vit_v3_224',
  description: 'recommendCoverModelWdVit',
  fileSize: 88983052,
  origin: RecCoverModelOrigin(
    url: 'https://github.com/t0saki/JHenTai/releases/download/fork-assets-1/wd_vit_tagger_v3_pooled_224_int8.onnx',
    sha256: '44ef084c070a37072509612df491571daa53ac035a098de719896ac3863687f0',
    page: 'https://github.com/t0saki/JHenTai/releases/tag/fork-assets-1',
    needsToken: false,
  ),
  inputSize: 224,
  isBgr: true,
  mean: _half,
  std: _half,
  dimension: 768,
  inputName: 'x',
  outputName: 'y',
  openDimensions: {'b': 1},
  int8Scale: 180,
  selfTestImageAsset: 'assets/fork/cover/self_test_224.png',
  selfTestVectorAsset: 'assets/fork/cover/wd_vit_v3_224_self_test.f32',
);

/// The built-in one first
const List<RecCoverModelSpec> recCoverModels = [builtInCoverModel, mobileNetV4CoverModel, mobileNetV3CoverModel, wdVitCoverModel];
