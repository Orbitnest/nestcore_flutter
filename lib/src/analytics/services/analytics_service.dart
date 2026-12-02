import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

import '../../client/http_client.dart';
import '../../constants/constants.dart';
import '../analytics_options.dart';
import '../analytics_platform.dart';
import '../attribution.dart';
import '../models/analytics_event.dart';

const int _kBatchSize = 50;
const Duration _kFlushDelay = Duration(seconds: 5);

/// How long `first_open` waits for the Play install referrer.
const Duration _kReferrerWait = Duration(seconds: 3);

/// Attribution sources are asked at most this many times per install.
const int _kMaxAttributionAttempts = 3;

/// Apple Search Ads is only resolved within this window after `first_open`.
const Duration _kAppleAdsWindow = Duration(hours: 24);

/// Campaign super-properties expire after this long.
const Duration _kCampaignTtl = Duration(days: 30);

// Analytics state keys (same secure storage as the anonymous id).
const String _kFirstOpenKey = 'nestcore_analytics_first_open';
const String _kReferrerKey = 'nestcore_analytics_install_referrer';
const String _kAppleAdsKey = 'nestcore_analytics_apple_ads';
const String _kCampaignKey = 'nestcore_analytics_campaign';
const String _kLastSessionKey = 'nestcore_analytics_last_session';

/// `sdk_version` sent with every event.
const String kAnalyticsSdkVersion = 'nestcore_flutter/${NestCoreConstants.version}';

/// Where the analytics anonymous id is kept between app launches.
abstract class AnonymousIdStore {
  Future<String?> read();
  Future<void> write(String id);
}

/// Default store: the platform keychain / encrypted prefs, same options as the
/// SDK's session tokens. One id per device install, reused on every launch, so
/// a returning anonymous user counts once in DAU/MAU, retention and funnels.
class SecureAnonymousIdStore implements AnonymousIdStore {
  static const String _key = 'nestcore_analytics_anonymous_id';
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
  );

  const SecureAnonymousIdStore();

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> write(String id) => _storage.write(key: _key, value: id);
}

/// An event waiting in the queue. Context (anonymous id, app version, device
/// info) is attached when the batch is sent, once it has loaded.
class _Pending {
  final String eventId;
  final String event;
  final String timestamp;
  final String sessionId;
  final String? userId;
  final Map<String, dynamic> properties;

  /// Queued before the stored campaign loaded: it gets the campaign
  /// super-properties at send time.
  final bool beforeState;

  _Pending({
    required this.eventId,
    required this.event,
    required this.timestamp,
    required this.sessionId,
    required this.userId,
    required this.properties,
    required this.beforeState,
  });
}

class _LifecycleObserver extends WidgetsBindingObserver {
  final void Function(AppLifecycleState state) onChange;
  _LifecycleObserver(this.onChange);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => onChange(state);
}

class AnalyticsService {
  final NestCoreHttpClient _httpClient;
  final String _baseUrl;
  final AnalyticsOptions options;
  final AnalyticsStateStore _stateStore;
  final AnalyticsPlatformInfo _platformInfo;
  final AttributionProvider _attribution;
  final DateTime Function() _now;

  /// Stable per-install id. Starts as a fresh UUID and is replaced by the
  /// stored one once it loads; queued events are sent with the final value.
  String get anonymousId => _anonymousId;
  String _anonymousId;
  late final Future<void> _anonymousIdReady;
  bool _anonymousIdWasStored = false;
  bool _anonymousIdStorageFailed = false;

  /// Current session. New per launch, and again after the app was in the
  /// background longer than [AnalyticsOptions.sessionTimeout].
  String get sessionId => _sessionId;
  String _sessionId;

  String? _userId;
  final List<_Pending> _queue = [];
  final Set<Future<void>> _inFlight = {};
  Timer? _flushTimer;

  // Campaign super-properties.
  late final Future<void> _stateReady;
  bool _stateLoaded = false;
  bool _campaignSetThisLaunch = false;
  Map<String, String>? _campaign;
  DateTime? _campaignExpiresAt;

  /// The campaign found in storage at launch; only this one is added to
  /// events queued before storage was read.
  Map<String, String>? _storedCampaign;

  // App version / device info, loaded once.
  Future<AnalyticsAppContext>? _contextFuture;

  // Lifecycle.
  bool _started = false;
  bool _disposed = false;
  _LifecycleObserver? _observer;
  bool _hadForeground = false;
  bool _inForeground = false;
  DateTime? _sessionStartedAt;
  DateTime? _backgroundedAt;
  DateTime? _launchedAt;
  Future<void>? _installFlow;
  Future<void> _storageChain = Future.value();

  // Error hooks.
  FlutterExceptionHandler? _prevFlutterOnError;
  FlutterExceptionHandler? _ourFlutterOnError;
  ui.ErrorCallback? _prevPlatformOnError;
  ui.ErrorCallback? _ourPlatformOnError;

  AnalyticsService({
    required NestCoreHttpClient httpClient,
    required String baseUrl,
    AnonymousIdStore idStore = const SecureAnonymousIdStore(),
    this.options = const AnalyticsOptions(),
    AnalyticsStateStore stateStore = const SecureAnalyticsStateStore(),
    AnalyticsPlatformInfo? platformInfo,
    AttributionProvider? attributionProvider,
    DateTime Function()? clock,
  })  : _httpClient = httpClient,
        _baseUrl = baseUrl,
        _stateStore = stateStore,
        _platformInfo = platformInfo ?? const MethodChannelAnalyticsPlatform(),
        _attribution = attributionProvider ?? const MethodChannelAnalyticsPlatform(),
        _now = clock ?? DateTime.now,
        _anonymousId = const Uuid().v4(),
        _sessionId = const Uuid().v4() {
    _anonymousIdReady = _loadAnonymousId(idStore);
    _stateReady = _loadState();
  }

  /// Reuse the stored id, or persist the fresh one. Storage failures (e.g. a
  /// locked keychain) keep the in-memory id for this launch: analytics must
  /// never throw into the app.
  Future<void> _loadAnonymousId(AnonymousIdStore store) async {
    try {
      final stored = await store.read();
      if (stored != null && stored.isNotEmpty && stored.length <= 256) {
        _anonymousId = stored;
        _anonymousIdWasStored = true;
      } else {
        await store.write(_anonymousId);
      }
    } catch (_) {
      _anonymousIdStorageFailed = true;
    }
  }

  Future<void> _loadState() async {
    try {
      final raw = await _stateStore.read(_kCampaignKey);
      if (raw != null && !_campaignSetThisLaunch) {
        final decoded = jsonDecode(raw);
        final expires = DateTime.tryParse('${decoded['expires_at']}');
        final values = decoded['values'];
        if (expires != null && values is Map && _now().isBefore(expires)) {
          _campaign = _storedCampaign = values.map((k, v) => MapEntry('$k', '$v'));
          _campaignExpiresAt = expires;
        } else {
          await _stateStore.delete(_kCampaignKey);
        }
      }
    } catch (_) {}
    _stateLoaded = true;
  }

  // ---------------------------------------------------------------------------
  // Automatic tracking
  // ---------------------------------------------------------------------------

  /// Turns on what [options] asks for: lifecycle events, install attribution
  /// and error hooks. Called once by the client; a no-op afterwards.
  void start() {
    if (_started || _disposed) return;
    _started = true;
    if (options.captureErrors) _installErrorHooks();
    if (!options.autoTrack) return;
    _launchedAt = _now();
    _attachLifecycle(retry: true);
    _installFlow = _runInstallFlows();
  }

  /// Completes when the first-open / attribution work of this launch is done.
  @visibleForTesting
  Future<void> get installFlowDone => _installFlow ?? Future.value();

  void _attachLifecycle({required bool retry}) {
    if (_disposed || _observer != null) return;
    WidgetsBinding? binding;
    try {
      binding = WidgetsBinding.instance;
    } catch (_) {}
    if (binding == null) {
      // Client created before the binding (no ensureInitialized): try again
      // once runApp has had a chance to create it.
      if (retry) Timer.run(() => _attachLifecycle(retry: false));
      return;
    }
    final observer = _LifecycleObserver(handleAppLifecycleState);
    binding.addObserver(observer);
    _observer = observer;
    final state = binding.lifecycleState;
    if (state == null ||
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive) {
      _enterForeground();
    }
  }

  /// Lifecycle hook (called by the binding observer; exposed for tests).
  @visibleForTesting
  void handleAppLifecycleState(AppLifecycleState state) {
    if (!options.autoTrack || _disposed) return;
    if (state == AppLifecycleState.resumed) {
      _enterForeground();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        // `hidden` (Flutter 3.13+): the only background signal on web and
        // desktop; on mobile it comes right before `paused`.
        state.name == 'hidden') {
      _enterBackground();
    }
  }

  void _enterForeground() {
    if (_inForeground || _disposed) return;
    final now = _now();
    final coldStart = !_hadForeground;
    _hadForeground = true;
    _inForeground = true;
    final backgroundedAt = _backgroundedAt;
    _backgroundedAt = null;

    if (coldStart) {
      _serialStorage(_emitPreviousLaunchSessionEnd);
      _sessionStartedAt = now;
      _enqueue('session_start', at: now);
    } else if (backgroundedAt == null ||
        now.difference(backgroundedAt) > options.sessionTimeout) {
      final ended = backgroundedAt ?? now;
      _emitSessionEnd(_sessionId, _sessionStartedAt ?? ended, ended, _userId);
      _serialStorage(() => _stateStore.delete(_kLastSessionKey));
      _sessionId = const Uuid().v4();
      _sessionStartedAt = now;
      _enqueue('session_start', at: now);
    }
    _enqueue('app_open', properties: {'cold_start': coldStart}, at: now);
  }

  void _enterBackground() {
    if (!_inForeground || _disposed) return;
    _inForeground = false;
    final now = _now();
    _backgroundedAt = now;
    // If the app is killed in the background, the next launch sends this
    // session's session_end.
    final record = jsonEncode({
      'session_id': _sessionId,
      'started_at': (_sessionStartedAt ?? now).toUtc().toIso8601String(),
      'ended_at': now.toUtc().toIso8601String(),
    });
    _serialStorage(() => _stateStore.write(_kLastSessionKey, record));
    unawaited(flush());
  }

  Future<void> _emitPreviousLaunchSessionEnd() async {
    final raw = await _stateStore.read(_kLastSessionKey);
    if (raw == null) return;
    final m = jsonDecode(raw);
    final id = m['session_id'];
    final started = DateTime.tryParse('${m['started_at']}');
    final ended = DateTime.tryParse('${m['ended_at']}');
    if (id is! String || id == _sessionId) return;
    await _stateStore.delete(_kLastSessionKey);
    if (started == null || ended == null) return;
    _emitSessionEnd(id, started, ended, null);
  }

  void _emitSessionEnd(String id, DateTime started, DateTime ended, String? userId) {
    final ms = ended.difference(started).inMilliseconds;
    _enqueue(
      'session_end',
      properties: {'duration_ms': ms < 0 ? 0 : ms},
      at: ended,
      sessionIdOverride: id,
      userIdOverride: userId,
    );
  }

  /// Runs storage work one after another so a read-then-delete can't remove
  /// a record written in between. Errors are swallowed.
  void _serialStorage(Future<void> Function() op) {
    _storageChain = _storageChain.then((_) => op()).catchError((Object e) {
      _log('analytics storage failed: $e');
    });
  }

  Future<void> _runInstallFlows() async {
    try {
      await _anonymousIdReady;
      if (_disposed) return;
      final launchedAt = _launchedAt ?? _now();
      final platform = _platformInfo.platform;

      String? firstOpen;
      try {
        firstOpen = await _stateStore.read(_kFirstOpenKey);
      } catch (e) {
        _log('analytics storage unavailable, skipping first_open: $e');
        return;
      }

      final wantReferrer =
          options.attribution && platform == 'android' && !await _referrerDone();
      final Future<InstallReferrerDetails>? referrer =
          wantReferrer ? _fetchReferrer() : null;

      if (firstOpen == null && !_anonymousIdStorageFailed) {
        firstOpen = launchedAt.toUtc().toIso8601String();
        if (!_anonymousIdWasStored) {
          var campaign = const ParsedCampaign({});
          if (referrer != null) {
            final r = await referrer.timeout(_kReferrerWait,
                onTimeout: () => const InstallReferrerDetails.unavailable());
            if (r.status == InstallReferrerStatus.ok) {
              campaign = parseInstallReferrer(r.referrer);
            }
          }
          if (_disposed) return;
          _enqueue('first_open', properties: campaign.values, at: launchedAt);
        }
        // An id stored by an earlier SDK version means an existing install
        // updated to this one: mark it without sending first_open.
        await _stateStore.write(_kFirstOpenKey, firstOpen);
      }

      if (referrer != null) await _handleReferrer(await referrer);

      if (options.attribution && platform == 'ios' && firstOpen != null) {
        await _resolveAppleAds(DateTime.tryParse(firstOpen) ?? launchedAt);
      }
    } catch (e) {
      _log('analytics install flow failed: $e');
    }
  }

  Future<bool> _referrerDone() async {
    try {
      return await _stateStore.read(_kReferrerKey) == 'done';
    } catch (_) {
      return true;
    }
  }

  Future<InstallReferrerDetails> _fetchReferrer() async {
    try {
      return await _attribution.installReferrer();
    } catch (e) {
      _log('install referrer unavailable: $e');
      return const InstallReferrerDetails.unavailable();
    }
  }

  Future<void> _handleReferrer(InstallReferrerDetails r) async {
    if (_disposed) return;
    switch (r.status) {
      case InstallReferrerStatus.ok:
        final c = parseInstallReferrer(r.referrer);
        final raw = r.referrer ?? '';
        final props = <String, dynamic>{
          'network': 'play_install_referrer',
          'source': c.source,
          'medium': c.medium,
          'campaign': c.campaign,
          'content': c.content,
          'term': c.term,
          'gclid': c.gclid,
          'referrer': raw.length > kMaxReferrerLength
              ? raw.substring(0, kMaxReferrerLength)
              : raw,
          if ((r.installBeginTimestampSeconds ?? 0) > 0)
            'install_begin_ts': r.installBeginTimestampSeconds,
          if ((r.referrerClickTimestampSeconds ?? 0) > 0)
            'referrer_click_ts': r.referrerClickTimestampSeconds,
        }..removeWhere((_, v) => v == null);
        _enqueue('install_attribution', properties: props);
        await _stateStore.write(_kReferrerKey, 'done');
      case InstallReferrerStatus.unsupported:
        await _stateStore.write(_kReferrerKey, 'done');
      case InstallReferrerStatus.unavailable:
        final attempts = (int.tryParse(await _stateStore.read(_kReferrerKey) ?? '') ?? 0) + 1;
        await _stateStore.write(_kReferrerKey,
            attempts >= _kMaxAttributionAttempts ? 'done' : '$attempts');
    }
  }

  Future<void> _resolveAppleAds(DateTime firstOpenAt) async {
    var attempts = 0;
    final raw = await _stateStore.read(_kAppleAdsKey);
    if (raw != null) {
      try {
        final m = jsonDecode(raw);
        if (m['done'] == true) return;
        attempts = (m['attempts'] as num?)?.toInt() ?? 0;
      } catch (_) {}
    }

    Future<void> save({required bool done}) => _stateStore.write(
        _kAppleAdsKey, jsonEncode({'attempts': attempts, 'done': done}));

    if (attempts >= _kMaxAttributionAttempts ||
        _now().difference(firstOpenAt) > _kAppleAdsWindow) {
      return save(done: true);
    }

    String? token;
    try {
      token = await _attribution.appleAdsToken();
    } catch (e) {
      attempts++;
      _log('Apple Ads token unavailable (attempt $attempts): $e');
      return save(done: attempts >= _kMaxAttributionAttempts);
    }
    // No AdServices (iOS < 14.3): nothing to resolve, ever.
    if (token == null || token.isEmpty) return save(done: true);

    attempts++;
    var done = false;
    try {
      final res = await _httpClient.post<dynamic>(
        '$_baseUrl/api/analytics/attribution/apple-ads',
        data: {
          'anonymous_id': _anonymousId,
          'token': token,
          if (_userId != null) 'user_id': _userId,
        },
      );
      final data = res.data;
      final attributed = data is Map && data['attributed'] == true;
      final retry = data is Map && data['retry'] == true;
      done = attributed || !retry;
      _log('Apple Ads attribution: attributed=$attributed retry=$retry');
    } catch (e) {
      _log('Apple Ads attribution request failed: ${_describe(e)}');
    }
    await save(done: done || attempts >= _kMaxAttributionAttempts);
  }

  // ---------------------------------------------------------------------------
  // Error hooks
  // ---------------------------------------------------------------------------

  void _installErrorHooks() {
    _prevFlutterOnError = FlutterError.onError;
    _ourFlutterOnError = (FlutterErrorDetails details) {
      try {
        crash(details.exception, stackTrace: details.stack, properties: {
          'source': 'flutter_error',
          if (details.library != null) 'library': details.library,
        });
        unawaited(flush());
      } catch (_) {}
      _prevFlutterOnError?.call(details);
    };
    FlutterError.onError = _ourFlutterOnError;

    try {
      final dispatcher = ui.PlatformDispatcher.instance;
      _prevPlatformOnError = dispatcher.onError;
      _ourPlatformOnError = (Object error, StackTrace stack) {
        try {
          crash(error, stackTrace: stack, properties: {'source': 'platform_dispatcher'});
          unawaited(flush());
        } catch (_) {}
        final prev = _prevPlatformOnError;
        // false = not handled: the engine's default reporting still runs.
        return prev != null ? prev(error, stack) : false;
      };
      dispatcher.onError = _ourPlatformOnError;
    } catch (_) {}
  }

  void _removeErrorHooks() {
    if (_ourFlutterOnError != null && FlutterError.onError == _ourFlutterOnError) {
      FlutterError.onError = _prevFlutterOnError;
    }
    try {
      final dispatcher = ui.PlatformDispatcher.instance;
      if (_ourPlatformOnError != null && dispatcher.onError == _ourPlatformOnError) {
        dispatcher.onError = _prevPlatformOnError;
      }
    } catch (_) {}
    _ourFlutterOnError = null;
    _ourPlatformOnError = null;
  }

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  void identify(String userId, {Map<String, dynamic>? traits}) {
    _userId = userId;
    _enqueue('identify', properties: traits);
  }

  void track(String event, {Map<String, dynamic>? properties}) {
    _enqueue(event, properties: properties);
  }

  void screen(String screenName, {Map<String, dynamic>? properties}) {
    // `screen_name` is the standard key; `screen` is kept for older dashboards.
    _enqueue('screen_view', properties: {
      'screen_name': screenName,
      'screen': screenName,
      ...?properties,
    });
  }

  void crash(Object error, {StackTrace? stackTrace, Map<String, dynamic>? properties}) {
    // Field names the server's crash grouping reads.
    _enqueue('crash', properties: {
      'error_type': error.runtimeType.toString(),
      'error_message': error.toString(),
      if (stackTrace != null) 'stack_trace': stackTrace.toString(),
      ...?properties,
    });
  }

  /// Stores campaign super-properties (`utm_*`) for 30 days and sends
  /// `campaign_open`.
  void setCampaign({
    String? source,
    String? medium,
    String? campaign,
    String? content,
    String? term,
    String? gclid,
  }) {
    final values = <String, String>{};
    void put(String key, String? value) {
      final v = value?.trim();
      if (v != null && v.isNotEmpty) values[key] = v;
    }

    put('utm_source', source);
    put('utm_medium', medium);
    put('utm_campaign', campaign);
    put('utm_content', content);
    put('utm_term', term);
    put('gclid', gclid);
    _applyCampaign(ParsedCampaign(values));
  }

  /// [setCampaign] from a link's `utm_*` / `gclid` query parameters. Returns
  /// `false` (and does nothing) when the link has none.
  bool setCampaignFromUri(Uri uri) {
    final parsed = parseCampaignUri(uri);
    if (parsed.isEmpty) return false;
    _applyCampaign(parsed);
    return true;
  }

  void _applyCampaign(ParsedCampaign c) {
    if (c.isEmpty || _disposed) return;
    final utm = c.utm;
    if (utm.isNotEmpty) {
      final expires = _now().add(_kCampaignTtl);
      _campaign = utm;
      _campaignExpiresAt = expires;
      _campaignSetThisLaunch = true;
      final record = jsonEncode({
        'values': utm,
        'expires_at': expires.toUtc().toIso8601String(),
      });
      _serialStorage(() => _stateStore.write(_kCampaignKey, record));
    }
    _enqueue('campaign_open', properties: c.values);
  }

  Map<String, String>? _activeCampaign() {
    final campaign = _campaign;
    final expires = _campaignExpiresAt;
    if (campaign == null || expires == null) return null;
    if (_now().isAfter(expires)) {
      _campaign = null;
      _campaignExpiresAt = null;
      _serialStorage(() => _stateStore.delete(_kCampaignKey));
      return null;
    }
    return campaign;
  }

  // ---------------------------------------------------------------------------
  // Queue
  // ---------------------------------------------------------------------------

  void _enqueue(
    String event, {
    Map<String, dynamic>? properties,
    DateTime? at,
    String? sessionIdOverride,
    Object? userIdOverride = _unset,
  }) {
    if (_disposed) return;
    final campaign = _activeCampaign();
    _queue.add(_Pending(
      eventId: const Uuid().v4(),
      event: event,
      timestamp: (at ?? _now()).toUtc().toIso8601String(),
      sessionId: sessionIdOverride ?? _sessionId,
      userId: identical(userIdOverride, _unset) ? _userId : userIdOverride as String?,
      properties: {...?campaign, ...?properties},
      beforeState: !_stateLoaded,
    ));

    if (_queue.length >= _kBatchSize) {
      unawaited(flush());
      return;
    }

    _flushTimer ??= Timer(_kFlushDelay, () {
      unawaited(flush());
    });
  }

  Future<AnalyticsAppContext> _appContext() {
    return _contextFuture ??= _platformInfo.load().catchError((Object _) {
      return AnalyticsAppContext(
          deviceInfo: AnalyticsDeviceInfo(os: _platformInfo.platform));
    });
  }

  Map<String, dynamic> _toJson(_Pending p, AnalyticsAppContext ctx) {
    var props = p.properties;
    final stored = _storedCampaign;
    if (p.beforeState && stored != null && identical(_activeCampaign(), stored)) {
      props = {...stored, ...props};
    }
    return AnalyticsEvent(
      eventId: p.eventId,
      event: p.event,
      // Events queued before the stored id loaded carry the final one too:
      // every event of this instance belongs to the same install.
      anonymousId: _anonymousId,
      platform: _platformInfo.platform,
      timestamp: p.timestamp,
      sessionId: p.sessionId,
      userId: p.userId,
      sdkVersion: kAnalyticsSdkVersion,
      appVersion: options.appVersion ?? ctx.appVersion,
      properties: props,
      deviceInfo: ctx.deviceInfo,
    ).toJson();
  }

  /// Sends the queued events, and waits for batches already being sent.
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;

    if (_queue.isNotEmpty) {
      final batch = List<_Pending>.from(_queue);
      _queue.clear();
      final sending = _send(batch);
      _inFlight.add(sending);
      unawaited(sending.whenComplete(() => _inFlight.remove(sending)));
    }
    if (_inFlight.isNotEmpty) await Future.wait(_inFlight.toList());
  }

  /// Posts one batch. Never throws.
  Future<void> _send(List<_Pending> batch) async {
    try {
      await _anonymousIdReady;
      await _stateReady;
      final ctx = await _appContext();
      final res = await _httpClient.post<dynamic>(
        '$_baseUrl/api/analytics/events',
        data: {'events': batch.map((p) => _toJson(p, ctx)).toList()},
      );
      if (options.debug) _logBatch(batch, res);
    } catch (e) {
      // Analytics must never crash the app: the batch is dropped.
      _log('analytics batch of ${batch.length} failed: ${_describe(e)}');
    }
  }

  void _logBatch(List<_Pending> batch, Response<dynamic> res) {
    final data = res.data;
    if (data is! Map) {
      _log('analytics batch of ${batch.length}: HTTP ${res.statusCode}');
      return;
    }
    _log('analytics batch of ${batch.length}: '
        'accepted=${data['accepted']} rejected=${data['rejected']}');
    final errors = data['errors'];
    if (errors is List) {
      for (final err in errors) {
        if (err is Map) {
          final index = err['index'];
          final name = index is int && index >= 0 && index < batch.length
              ? ' ${batch[index].event}'
              : '';
          _log('  rejected$name (#$index, ${err['event_id']}): ${err['reason']}');
        } else {
          _log('  rejected: $err');
        }
      }
    }
  }

  String _describe(Object e) {
    if (e is DioException) {
      final res = e.response;
      if (res != null) return 'HTTP ${res.statusCode}: ${res.data}';
      return '${e.type.name}: ${e.error ?? e.message}';
    }
    return '$e';
  }

  void _log(String message) {
    if (options.debug) debugPrint('[NestCore] $message');
  }

  /// Sends any queued events, then stops automatic tracking and restores the
  /// error handlers it chained.
  Future<void> dispose() {
    final observer = _observer;
    if (observer != null) {
      try {
        WidgetsBinding.instance.removeObserver(observer);
      } catch (_) {}
      _observer = null;
    }
    _removeErrorHooks();
    final done = flush();
    _disposed = true;
    return done;
  }
}

const Object _unset = Object();
