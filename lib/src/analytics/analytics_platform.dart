import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'attribution.dart';
import 'models/analytics_event.dart';

/// App version and device block attached to every event.
class AnalyticsAppContext {
  final String? appVersion;
  final AnalyticsDeviceInfo deviceInfo;

  const AnalyticsAppContext({this.appVersion, required this.deviceInfo});
}

/// Where the platform name, app version and device info come from.
/// Injectable so tests run without a device.
abstract class AnalyticsPlatformInfo {
  /// `ios`, `android`, `web`, `macos`, `windows`, `linux`, or `flutter`.
  String get platform;

  /// Loaded once per launch and cached by the analytics service.
  Future<AnalyticsAppContext> load();
}

/// Install attribution sources. Injectable so tests run without a device;
/// every method may throw, the analytics service treats that as "try later".
abstract class AttributionProvider {
  /// Android only: the Google Play Install Referrer.
  Future<InstallReferrerDetails> installReferrer();

  /// iOS only: the AdServices attribution token, or `null` when AdServices
  /// is not available (iOS < 14.3). Throws when the token can't be generated
  /// right now.
  Future<String?> appleAdsToken();
}

/// Small key-value store for analytics state (first-open flag, attribution
/// progress, campaign). Injectable so tests can keep it in memory.
abstract class AnalyticsStateStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Default store: the platform keychain / encrypted prefs, same options as the
/// analytics anonymous id.
class SecureAnalyticsStateStore implements AnalyticsStateStore {
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
  );

  const SecureAnalyticsStateStore();

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// The OS name sent as `platform`.
String detectAnalyticsPlatform() {
  if (kIsWeb) return 'web';
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      return 'android';
    case TargetPlatform.iOS:
      return 'ios';
    case TargetPlatform.macOS:
      return 'macos';
    case TargetPlatform.windows:
      return 'windows';
    case TargetPlatform.linux:
      return 'linux';
    default:
      return 'flutter';
  }
}

/// Default implementation backed by the package's native plugin
/// (`nestcore_flutter/analytics` method channel) on Android and iOS, and by
/// `dart:ui` / `dart:io` everywhere else. Never throws.
class MethodChannelAnalyticsPlatform
    implements AnalyticsPlatformInfo, AttributionProvider {
  static const MethodChannel channel = MethodChannel('nestcore_flutter/analytics');

  const MethodChannelAnalyticsPlatform();

  @override
  String get platform => detectAnalyticsPlatform();

  bool get _hasNative => platform == 'android' || platform == 'ios';

  @override
  Future<AnalyticsAppContext> load() async {
    Map<String, dynamic>? native;
    if (_hasNative) {
      try {
        native = await channel
            .invokeMapMethod<String, dynamic>('getDeviceInfo')
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
    }

    String? str(String key) {
      final v = native?[key];
      return v is String && v.isNotEmpty ? v : null;
    }

    String? osVersion = str('os_version');
    if (osVersion == null && !kIsWeb) {
      try {
        osVersion = Platform.operatingSystemVersion;
      } catch (_) {}
    }

    String? locale;
    int? width;
    int? height;
    try {
      final dispatcher = ui.PlatformDispatcher.instance;
      locale = dispatcher.locale.toLanguageTag();
      if (dispatcher.views.isNotEmpty) {
        final view = dispatcher.views.first;
        final ratio = view.devicePixelRatio;
        if (ratio > 0 && !view.physicalSize.isEmpty) {
          width = (view.physicalSize.width / ratio).round();
          height = (view.physicalSize.height / ratio).round();
        }
      }
    } catch (_) {}

    bool? isTablet;
    final nativeTablet = native?['is_tablet'];
    if (nativeTablet is bool) {
      isTablet = nativeTablet;
    } else if (width != null && height != null && (platform == 'android' || platform == 'ios')) {
      isTablet = (width < height ? width : height) >= 600;
    }

    String? timezone = str('timezone');
    timezone ??= DateTime.now().timeZoneName;

    return AnalyticsAppContext(
      appVersion: str('app_version'),
      deviceInfo: AnalyticsDeviceInfo(
        model: str('model'),
        brand: str('brand'),
        os: platform,
        osVersion: osVersion,
        locale: locale,
        timezone: timezone,
        isTablet: isTablet,
        screenWidth: width,
        screenHeight: height,
      ),
    );
  }

  @override
  Future<InstallReferrerDetails> installReferrer() async {
    if (platform != 'android') return const InstallReferrerDetails.unsupported();
    final res = await channel
        .invokeMapMethod<String, dynamic>('getInstallReferrer')
        .timeout(const Duration(seconds: 15));
    switch (res?['status']) {
      case 'ok':
        return InstallReferrerDetails(
          status: InstallReferrerStatus.ok,
          referrer: res?['referrer'] as String?,
          referrerClickTimestampSeconds: (res?['referrer_click_ts'] as num?)?.toInt(),
          installBeginTimestampSeconds: (res?['install_begin_ts'] as num?)?.toInt(),
        );
      case 'unsupported':
        return const InstallReferrerDetails.unsupported();
      default:
        return const InstallReferrerDetails.unavailable();
    }
  }

  @override
  Future<String?> appleAdsToken() async {
    if (platform != 'ios') return null;
    return channel
        .invokeMethod<String>('getAppleAdsToken')
        .timeout(const Duration(seconds: 15));
  }
}
