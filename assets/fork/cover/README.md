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

## animetimm_mnv4s_384 (imported by the user)

- Not distributed with the app or this repository. It is the file `model.onnx` of
  [animetimm/mobilenetv4_conv_small.dbv4-full](https://huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full) (GPL-3.0, access has to be
  requested on that page), SHA-256 `5d04dada1d3b07ae91cc225307bb522a3137c2f18ca9fcd2b251692ca7ba0c4f`.
- The app accepts exactly this file in the settings of the recommender and only reads its output `embedding`.

## Self-test files

- `self_test.png` is a synthetic picture of 384 x 384, made by `test/fork/recommend/cover/make_self_test_assets.py`.
- `*_self_test.f32` hold what each model returns for it in the offline reference (1280 little-endian float32, normalized). The app compares
  its own result with them.
