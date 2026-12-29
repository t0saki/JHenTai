# ONNX Runtime for iOS, from the files that ../fetch_onnxruntime.sh puts next to this one. Stands in for the pod of the same name, whose
# archive can't be downloaded any more, see ../README.md. Apart from the source it says what the original says.
Pod::Spec.new do |s|
  s.name                = 'onnxruntime-c'
  s.version             = '1.23.2'
  s.summary             = 'ONNX Runtime C/C++ library'
  s.description         = 'The static library of ONNX Runtime for iOS, as published in the NuGet package Microsoft.ML.OnnxRuntime.'
  s.homepage            = 'https://github.com/microsoft/onnxruntime'
  s.license             = { :type => 'MIT', :file => 'LICENSE' }
  s.authors             = { 'ONNX Runtime' => 'onnxruntime@microsoft.com' }
  s.source              = { :path => '.' }
  s.platform            = :ios, '15.1'
  s.vendored_frameworks = 'onnxruntime.xcframework'
  s.static_framework    = true
  s.weak_frameworks     = 'CoreML'
  s.libraries           = 'c++'
  s.preserve_paths      = 'LICENSE'
end
