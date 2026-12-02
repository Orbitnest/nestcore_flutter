import 'services/analytics_service.dart';

/// Product analytics: `client.analytics`.
///
/// Lifecycle events (`first_open`, `app_open`, `session_start`,
/// `session_end`) and install attribution are sent automatically; see
/// [AnalyticsOptions] to turn them off. Add `NestCoreNavigatorObserver` for
/// automatic `screen_view`s.
class NestCoreAnalytics {
  final AnalyticsService _service;

  NestCoreAnalytics(AnalyticsService service) : _service = service;

  /// Links this install's events to a signed-in user.
  void identify(String userId, {Map<String, dynamic>? traits}) =>
      _service.identify(userId, traits: traits);

  void track(String event, {Map<String, dynamic>? properties}) =>
      _service.track(event, properties: properties);

  /// Sends `screen_view` with `screen_name` (and `screen`, for older
  /// dashboards).
  void screen(String screenName, {Map<String, dynamic>? properties}) =>
      _service.screen(screenName, properties: properties);

  void crash(Object error, {StackTrace? stackTrace, Map<String, dynamic>? properties}) =>
      _service.crash(error, stackTrace: stackTrace, properties: properties);

  /// Records the campaign that brought the user in (e.g. from a deep link).
  /// The `utm_*` values are added to every event for the next 30 days, and a
  /// `campaign_open` event is sent. Empty values are ignored.
  void setCampaign({
    String? source,
    String? medium,
    String? campaign,
    String? content,
    String? term,
    String? gclid,
  }) =>
      _service.setCampaign(
        source: source,
        medium: medium,
        campaign: campaign,
        content: content,
        term: term,
        gclid: gclid,
      );

  /// [setCampaign] from a link's `utm_source`, `utm_medium`, `utm_campaign`,
  /// `utm_content`, `utm_term` and `gclid` query parameters. Returns `false`
  /// and does nothing when the link has none of them.
  bool setCampaignFromUri(Uri uri) => _service.setCampaignFromUri(uri);

  /// This install's anonymous id (stable across launches).
  String get anonymousId => _service.anonymousId;

  /// The current session id.
  String get sessionId => _service.sessionId;

  Future<void> flush() => _service.flush();
}
