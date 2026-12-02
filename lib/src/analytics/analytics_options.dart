/// How `client.analytics` collects events automatically.
///
/// Pass it to [NestCoreClient.create]:
///
/// ```dart
/// final nestcore = NestCoreClient.create(
///   analyticsOptions: const AnalyticsOptions(captureErrors: true, debug: kDebugMode),
/// );
/// ```
class AnalyticsOptions {
  /// Send lifecycle events automatically: `first_open` (once per install),
  /// `app_open` (cold start and every return to the foreground) and
  /// `session_start` / `session_end`. Default `true`.
  ///
  /// `false` turns off every automatic event, including install attribution.
  /// Manual calls (`track`, `screen`, `identify`, `crash`, `setCampaign`)
  /// keep working.
  final bool autoTrack;

  /// Read install attribution once per install: the Google Play Install
  /// Referrer on Android and the Apple Search Ads (AdServices) token on iOS.
  /// Only used when [autoTrack] is on. Default `true`.
  final bool attribution;

  /// Report uncaught Flutter and platform errors as `crash` events by chaining
  /// `FlutterError.onError` and `PlatformDispatcher.instance.onError`. Any
  /// handler already installed still runs. Default `false`.
  final bool captureErrors;

  /// Print each batch result (accepted / rejected / per-event errors) and
  /// transport failures with `debugPrint`. Default `false`: analytics stays
  /// silent and never throws into the app.
  final bool debug;

  /// Overrides the app version sent as `app_version`. Normally read from the
  /// app bundle on Android and iOS; set it on web and desktop.
  final String? appVersion;

  /// A session is one foreground period. Coming back after more than this
  /// long in the background starts a new session. Default 30 minutes.
  final Duration sessionTimeout;

  const AnalyticsOptions({
    this.autoTrack = true,
    this.attribution = true,
    this.captureErrors = false,
    this.debug = false,
    this.appVersion,
    this.sessionTimeout = const Duration(minutes: 30),
  });
}
