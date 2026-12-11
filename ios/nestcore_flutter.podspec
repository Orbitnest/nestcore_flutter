#
# nestcore_flutter native side (analytics device info + Apple Search Ads token).
# Downloaded by pub, not CocoaPods.
#
Pod::Spec.new do |s|
  s.name             = 'nestcore_flutter'
  s.version          = '1.13.1'
  s.summary          = 'NestCore Flutter SDK native helpers.'
  s.description      = <<-DESC
Device and app info for NestCore analytics, and the AdServices attribution
token used for Apple Search Ads install attribution.
                       DESC
  s.homepage         = 'https://nestcore.io'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'NestCore'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '12.0'

  # AdServices exists from iOS 14.3; weak-link it so older iOS still launches.
  s.weak_frameworks = 'AdServices'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
