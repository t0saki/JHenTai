# Cover models of the recommender

The recommender of this fork looks at gallery covers with a small image model, see `lib/src/fork/recommend/cover/`.

## anime_ages_mnv3_384.onnx (built in)

- Not in the repository (17 MB). The CI workflow downloads it from the release `fork-assets-1` of this repository and checks its SHA-256
  `6b0f7843db36cc74b207276886ce7042488f24a0196cbf9ecaf6ad8041dbe72f`. For a local build put the same file here; without it the app works, but
  the cover model is reported as missing.
- Source: [deepghs/anime_style_ages](https://huggingface.co/deepghs/anime_style_ages), file `mobilenetv3_v0_dist/model.onnx` at commit
  `9b4b51993bd5baab3c3c0ba8afe8752b080b3211`. Published there under the OpenRAIL licence, whose use restrictions apply to this copy as well.
- Modified: the classification layer and the softmax at the end were removed, the output `feat` is the 1280 values in front of them. The
  weights are unchanged.

## animetimm_mnv4s_384 and animetimm_mnv3l_384 (downloaded or imported by the user)

- Not distributed with the app, this repository or its releases: both are GPL-3.0 and access has to be requested on their pages. The app
  downloads them with the user's own Hugging Face token, or the user downloads the file and imports it.
- `animetimm_mnv4s_384` is the file `model.onnx` of
  [animetimm/mobilenetv4_conv_small.dbv4-full](https://huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full) at commit
  `c5708e3608a432795b58d77b697f3c8a3d02f450`, SHA-256 `5d04dada1d3b07ae91cc225307bb522a3137c2f18ca9fcd2b251692ca7ba0c4f`.
- `animetimm_mnv3l_384` is the file `model.onnx` of
  [animetimm/mobilenetv3_large_100.dbv4-full](https://huggingface.co/animetimm/mobilenetv3_large_100.dbv4-full) at commit
  `c78f5c46f7ce8ba0dab4d73fa6db08f0409cc031`, SHA-256 `4d461868c63855127eb3436f4f23c1fb213447cb7d4d91013467228f2ce952c1`.
- The app accepts exactly these files and only reads their output `embedding`.

## wd_vit_v3_224 (downloaded by the app)

- The file `wd_vit_tagger_v3_pooled_224_int8.onnx` of the release `fork-assets-1` of this repository (89 MB), SHA-256
  `44ef084c070a37072509612df491571daa53ac035a098de719896ac3863687f0`. Not in the repository and not in the app.
- Source: [SmilingWolf/wd-vit-tagger-v3](https://huggingface.co/SmilingWolf/wd-vit-tagger-v3), published there under the
  [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).
- Modified: the tag classifier was removed, the output `y` is the 768 pooled features in front of it; the input is 224 x 224 instead of
  448 x 448, with the position embedding resampled; the weights were quantized to 8 bit with ONNX Runtime's dynamic quantization. It takes
  blue first (BGR), like the original.

## Self-test files

- `self_test.png` (384 x 384) and `self_test_224.png` (224 x 224) are synthetic pictures, made by
  `test/fork/recommend/cover/make_self_test_assets.py`.
- `*_self_test.f32` hold what each model returns for the picture of its size in the offline reference (little-endian float32, normalized:
  1280 values, 768 for `wd_vit_v3_224`). The app compares its own result with them.
