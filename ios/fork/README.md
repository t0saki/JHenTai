# ONNX Runtime for iOS

The recommender's cover model runs on ONNX Runtime, through the Flutter plugin `onnxruntime_v2`. On iOS that plugin gets the library from
the CocoaPods `onnxruntime-objc` and `onnxruntime-c`, version 1.23.0.

Those pods can't be installed any more: their podspecs download the files from `download.onnxruntime.ai`, and since December 2026 that
host answers with a certificate for another name and has none of the archives (the same goes for every other version of the two pods).

So `ios/Podfile` replaces both by the local pods in this directory:

- `onnxruntime-c`: the same kind of static `onnxruntime.xcframework`, taken from the NuGet package
  [Microsoft.ML.OnnxRuntime](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.23.2) 1.23.2, which Microsoft publishes for .NET on
  iOS. It is the version the Android build uses as well. `fetch_onnxruntime.sh` downloads the package from nuget.org, checks its SHA-256 and
  unpacks the framework and the licence (MIT). The files are not kept in the repository.
- `onnxruntime-objc`: an empty stand-in. The plugin has no native code and calls the C API through `dart:ffi`, so the Objective-C API of the
  original pod was never used; it only made the linker keep the library. The stand-in does that with a linker flag.

Before `pod install` or `flutter build ios`:

```sh
ios/fork/fetch_onnxruntime.sh
```

If the official pods work again, the two `pod` lines in `ios/Podfile` and this directory can go.
