# Not the Objective-C API of ONNX Runtime, only what the app needs of that pod, see ../README.md.
#
# The Flutter plugin onnxruntime_v2 depends on onnxruntime-objc 1.23.0, but contains no native code and calls the C API through dart:ffi,
# which looks the functions up in the running app by their names. The original pod is there for one thing: its code refers to the library,
# so the linker keeps it. Here the linker is told directly.
Pod::Spec.new do |s|
  s.name             = 'onnxruntime-objc'
  # What onnxruntime_v2 asks for
  s.version          = '1.23.0'
  s.summary          = 'Keeps ONNX Runtime in the app'
  s.description      = 'Stands in for the Objective-C API of ONNX Runtime, which this app does not use.'
  s.homepage         = 'https://github.com/microsoft/onnxruntime'
  s.license          = { :type => 'MIT' }
  s.authors          = { 'JHenTai fork' => 'noreply@github.com' }
  s.source           = { :path => '.' }
  s.platform         = :ios, '15.1'
  s.static_framework = true
  s.dependency 'onnxruntime-c'

  # A static library only gets into the app as far as something refers to it. OrtGetApiBase leads to every function of the C API. If the
  # library is missing, the build fails here instead of the app when it first needs the cover model.
  s.user_target_xcconfig = { 'OTHER_LDFLAGS' => '$(inherited) -Wl,-u,_OrtGetApiBase' }
end
