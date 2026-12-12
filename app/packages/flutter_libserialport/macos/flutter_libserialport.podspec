#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint flutter_libserialport.podspec' to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'flutter_libserialport'
  s.version          = '0.0.1'
  s.summary          = 'A new flutter plugin project.'
  s.description      = <<-DESC
A new flutter plugin project.
                       DESC
  s.homepage         = 'http://example.com'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Your Company' => 'email@example.com' }
  s.source           = { :path => '.' }
  # libserialport is compiled into this framework from the copy in
  # libserialport/ (the upstream pod clones a git server at install time).
  s.source_files     = 'Classes/**/*', 'libserialport/*.{c,h}'
  s.private_header_files = 'libserialport/*.h'
  s.frameworks       = 'IOKit', 'CoreFoundation'
  s.compiler_flags   = '-DLIBSERIALPORT_ATBUILD', '-std=c99'
  s.dependency 'FlutterMacOS'

  s.platform = :osx, '10.11'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'HEADER_SEARCH_PATHS' => '"${PODS_TARGET_SRCROOT}/libserialport"' }
  s.swift_version = '5.0'
end
