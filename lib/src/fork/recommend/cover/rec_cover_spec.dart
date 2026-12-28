/// Everything that depends on one model file. Another model is another entry of [recCoverModels], and an entry in
/// test/fork/recommend/cover/make_self_test_assets.py, which makes its [selfTestVectorAsset].
class RecCoverModelSpec {
  /// Stored with every embedding and head. Those of another id are ignored and replaced.
  final String id;

  /// Of a bundled model. Not part of the repository, so it may be missing.
  final String? asset;

  /// Of a model that must not be bundled, which the user downloads and imports: the SHA-256 of the file in lower case, its name, and the page
  /// it is on
  final String? importSha256;
  final String? importFileName;
  final String? importPage;

  /// Width and height of the input
  final int inputSize;

  /// Per channel, for values of 0..1
  final List<double> mean;
  final List<double> std;

  /// Length of the output
  final int dimension;
  final String inputName;

  /// The only output that is computed
  final String outputName;

  /// Embeddings are stored as round(x * scale) in int8, larger values are clipped
  final double int8Scale;

  /// A picture of [inputSize] x [inputSize], and the normalized embedding the offline reference gives for it as little-endian float32
  final String selfTestImageAsset;
  final String selfTestVectorAsset;

  const RecCoverModelSpec({
    required this.id,
    this.asset,
    this.importSha256,
    this.importFileName,
    this.importPage,
    required this.inputSize,
    required this.mean,
    required this.std,
    required this.dimension,
    required this.inputName,
    required this.outputName,
    required this.int8Scale,
    required this.selfTestImageAsset,
    required this.selfTestVectorAsset,
  });

  bool get isImported => asset == null;
}

const RecCoverModelSpec builtInCoverModel = RecCoverModelSpec(
  id: 'anime_ages_mnv3_384',
  asset: 'assets/fork/cover/anime_ages_mnv3_384.onnx',
  inputSize: 384,
  mean: [0.5, 0.5, 0.5],
  std: [0.5, 0.5, 0.5],
  dimension: 1280,
  inputName: 'input',
  outputName: 'feat',
  int8Scale: 254,
  selfTestImageAsset: 'assets/fork/cover/self_test.png',
  selfTestVectorAsset: 'assets/fork/cover/anime_ages_mnv3_384_self_test.f32',
);

/// Better and faster, but only given to people who accept its terms: it must be neither in the repository nor in the app
const RecCoverModelSpec importableCoverModel = RecCoverModelSpec(
  id: 'animetimm_mnv4s_384',
  importSha256: '5d04dada1d3b07ae91cc225307bb522a3137c2f18ca9fcd2b251692ca7ba0c4f',
  importFileName: 'model.onnx',
  importPage: 'huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full',
  inputSize: 384,
  mean: [0.485, 0.456, 0.406],
  std: [0.229, 0.224, 0.225],
  dimension: 1280,
  inputName: 'input',
  outputName: 'embedding',
  int8Scale: 254,
  selfTestImageAsset: 'assets/fork/cover/self_test.png',
  selfTestVectorAsset: 'assets/fork/cover/animetimm_mnv4s_384_self_test.f32',
);

/// The built-in one first
const List<RecCoverModelSpec> recCoverModels = [builtInCoverModel, importableCoverModel];
