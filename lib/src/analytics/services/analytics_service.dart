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

/// Events per request (the server takes up to 500).
const int _kMaxRequestSize = 100;

/// Undelivered events kept while offline. Past this, the oldest non-critical
/// events are dropped first.
const int _kMaxPending = 500;

/// Backoff after a failed send. Once these are used up, the next try is when
/// the app comes back to the foreground (or every last delay without
/// lifecycle tracking).
const List<Duration> _kRetryDelays = [
  Duration(seconds: 5),
  Duration(seconds: 30),
  Duration(minutes: 2),
];

/// Never dropped from the retry queue while it is over [_kMaxPending].
const Set<String> _kCriticalEvents = {'first_open', 'install_attribution'};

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

/// Built events not yet delivered: written after a failed send and when the
/// app goes to the background, sent first on the next launch.
const String _kOutboxKey = 'nestcore_analytics_outbox';

/// `first_open` marker: a plain ISO time once delivered (also what 1.13.0
/// wrote), or `{"at": iso, "pending": <event>}` until the server settles it.
class _FirstOpenState {
  final String at;
  final Map<String, dynamic>? pending;
  const _FirstOpenState(this.at, this.pending);

  static _FirstOpenState? parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    if (!raw.startsWith('{')) return _FirstOpenState(raw, null);
    final m = jsonDecode(raw);
    final at = m is Map ? m['at'] : null;
    if (at is! String) return null;
    final pending = m['pending'];
    return _FirstOpenState(
        at, pending is Map ? Map<String, dynamic>.from(pending) : null);
  }
}

/// Install referrer marker: `done`, a failed-attempt count, or
/// `{"pending": <install_attribution event>}` until the server settles it.
Map<String, dynamic>? _pendingReferrerEvent(String? raw) {
  if (raw == null || !raw.startsWith('{')) return null;
  try {
    final p = (jsonDecode(raw) as Map)['pending'];
    return p is Map ? Map<String, dynamic>.from(p) : null;
  } catch (_) {
    return null;
  }
}

enum _SendOutcome { delivered, retry, dropped }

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
  /// The HTTP client batches are sent with. Swapped by [AnalyticsHub] when
  /// the client that owned it is disposed while others still share this
  /// service.
  NestCoreHttpClient httpClient;
  final String _baseUrl;
  AnalyticsOptions _options;
  AnalyticsOptions get options => _options;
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

  /// New events, built into JSON when they are sent.
  final List<_Pending> _queue = [];

  /// Built events waiting to be sent, oldest first: failed batches, the
  /// outbox from the last launch, first_open / install_attribution.
  final List<Map<String, dynamic>> _ready = [];

  /// The batch being sent right now.
  List<Map<String, dynamic>> _inflight = const [];

  /// Storage writes to run once the server has answered for an event
  /// (first_open / install_attribution markers), by event_id.
  final Map<String, Future<void> Function()> _onSettled = {};

  late final Future<void> _outboxReady;
  bool _outboxDirty = false;
  Future<void>? _draining;
  int _failures = 0;
  Timer? _retryTimer;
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
  bool _autoStarted = false;
  bool _disposed = false;
  bool get isDisposed => _disposed;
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
    required this.httpClient,
    required String baseUrl,
    AnonymousIdStore idStore = const SecureAnonymousIdStore(),
    AnalyticsOptions options = const AnalyticsOptions(),
    AnalyticsStateStore stateStore = const SecureAnalyticsStateStore(),
    AnalyticsPlatformInfo? platformInfo,
    AttributionProvider? attributionProvider,
    DateTime Function()? clock,
  })  : _baseUrl = baseUrl,
        _options = options,
        _stateStore = stateStore,
        _platformInfo = platformInfo ?? const MethodChannelAnalyticsPlatform(),
        _attribution = attributionProvider ?? const MethodChannelAnalyticsPlatform(),
        _now = clock ?? DateTime.now,
        _anonymousId = const Uuid().v4(),
        _sessionId = const Uuid().v4() {
    _anonymousIdReady = _loadAnonymousId(idStore);
    _stateReady = _loadState();
    _outboxReady = _loadUndelivered();
  }

  /// Puts back what the last launch could not deliver: the outbox, and a
  /// first_open / install_attribution the server never answered for.
  Future<void> _loadUndelivered() async {
    try {
      final raw = await _stateStore.read(_kOutboxKey);
      if (raw != null) {
        _outboxDirty = true;
        final list = jsonDecode(raw);
        if (list is List) {
          for (final e in list) {
            if (e is Map && e['event_id'] is String) {
              _addReady(Map<String, dynamic>.from(e));
            }
          }
        }
      }
    } catch (e) {
      _log('analytics outbox unreadable: $e');
    }
    try {
      final fo = _FirstOpenState.parse(await _stateStore.read(_kFirstOpenKey));
      final event = fo?.pending;
      if (fo != null && event != null) {
        _addCritical(event, () => _stateStore.write(_kFirstOpenKey, fo.at));
      }
    } catch (_) {}
    try {
      final event = _pendingReferrerEvent(await _stateStore.read(_kReferrerKey));
      if (event != null) {
        _addCritical(event, () => _stateStore.write(_kReferrerKey, 'done'));
      }
    } catch (_) {}
    if (_ready.isNotEmpty) _scheduleFlush();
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
  /// and error hooks. Safe to call again: what is already running is kept.
  void start() {
    if (_disposed) return;
    if (_options.captureErrors && _ourFlutterOnError == null) _installErrorHooks();
    if (!_options.autoTrack || _autoStarted) return;
    _autoStarted = true;
    _launchedAt = _now();
    _attachLifecycle(retry: true);
    _installFlow = _runInstallFlows();
  }

  /// Another client of the same project joined this shared service.
  ///
  /// The first client that asks for [AnalyticsOptions.autoTrack] turns
  /// automatic tracking on with its options; later clients can only add
  /// [AnalyticsOptions.captureErrors] and [AnalyticsOptions.debug].
  void adopt(AnalyticsOptions incoming) {
    if (_disposed) return;
    final cur = _options;
    final owner = !_autoStarted && !cur.autoTrack && incoming.autoTrack ? incoming : cur;
    _options = AnalyticsOptions(
      autoTrack: owner.autoTrack,
      attribution: owner.attribution,
      captureErrors: cur.captureErrors || incoming.captureErrors,
      debug: cur.debug || incoming.debug,
      appVersion: owner.appVersion ?? cur.appVersion ?? incoming.appVersion,
      sessionTimeout: owner.sessionTimeout,
    );
    start();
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
    if (!_options.autoTrack || _disposed) return;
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

    // Back in the foreground after failed sends: start the backoff over (the
    // app_open below schedules the next try).
    if (_failures > 0) {
      _failures = 0;
      _retryTimer?.cancel();
      _retryTimer = null;
    }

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
    // The app may be killed in the background: keep what is queued until the
    // server has it. A send that finishes clears the outbox again.
    if (_queue.isNotEmpty || _ready.isNotEmpty || _inflight.isNotEmpty) _persistOutbox();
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
      await _outboxReady;
      if (_disposed) return;
      final launchedAt = _launchedAt ?? _now();
      final platform = _platformInfo.platform;

      String? firstOpen;
      try {
        firstOpen = _FirstOpenState.parse(await _stateStore.read(_kFirstOpenKey))?.at;
      } catch (e) {
        _log('analytics storage unavailable, skipping first_open: $e');
        return;
      }

      final wantReferrer =
          _options.attribution && platform == 'android' && !await _referrerDone();
      final Future<InstallReferrerDetails>? referrer =
          wantReferrer ? _fetchReferrer() : null;

      if (firstOpen == null && !_anonymousIdStorageFailed) {
        final at = firstOpen = launchedAt.toUtc().toIso8601String();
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
          // Kept in the marker until the server answers for it, so a failed
          // send or a kill before the retry sends it again on the next launch.
          final event = await _build(
              _makePending('first_open', properties: campaign.values, at: launchedAt));
          await _tryWrite(_kFirstOpenKey, jsonEncode({'at': at, 'pending': event}));
          _addCritical(event, () => _stateStore.write(_kFirstOpenKey, at));
          _scheduleFlush();
        } else {
          // An id stored by an earlier SDK version means an existing install
          // updated to this one: mark it without sending first_open.
          await _stateStore.write(_kFirstOpenKey, at);
        }
      }

      if (referrer != null) await _handleReferrer(await referrer);

      if (_options.attribution && platform == 'ios' && firstOpen != null) {
        await _resolveAppleAds(DateTime.tryParse(firstOpen) ?? launchedAt);
      }
    } catch (e) {
      _log('analytics install flow failed: $e');
    }
  }

  /// Read already, or read and waiting for the server (sent from the marker).
  Future<bool> _referrerDone() async {
    try {
      final raw = await _stateStore.read(_kReferrerKey);
      return raw == 'done' || (raw != null && raw.startsWith('{'));
    } catch (_) {
      return true;
    }
  }

  /// A write whose failure must not stop the event from being sent.
  Future<void> _tryWrite(String key, String value) async {
    try {
      await _stateStore.write(key, value);
    } catch (e) {
      _log('analytics storage failed: $e');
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
        final event = await _build(_makePending('install_attribution', properties: props));
        if (_disposed) return;
        await _tryWrite(_kReferrerKey, jsonEncode({'pending': event}));
        _addCritical(event, () => _stateStore.write(_kReferrerKey, 'done'));
        _scheduleFlush();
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
      final res = await httpClient.post<dynamic>(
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

  _Pending _makePending(
    String event, {
    Map<String, dynamic>? properties,
    DateTime? at,
    String? sessionIdOverride,
    Object? userIdOverride = _unset,
  }) {
    final campaign = _activeCampaign();
    return _Pending(
      eventId: const Uuid().v4(),
      event: event,
      timestamp: (at ?? _now()).toUtc().toIso8601String(),
      sessionId: sessionIdOverride ?? _sessionId,
      userId: identical(userIdOverride, _unset) ? _userId : userIdOverride as String?,
      properties: {...?campaign, ...?properties},
      beforeState: !_stateLoaded,
    );
  }

  void _enqueue(
    String event, {
    Map<String, dynamic>? properties,
    DateTime? at,
    String? sessionIdOverride,
    Object? userIdOverride = _unset,
  }) {
    if (_disposed) return;
    _queue.add(_makePending(
      event,
      properties: properties,
      at: at,
      sessionIdOverride: sessionIdOverride,
      userIdOverride: userIdOverride,
    ));

    if (_failures > 0) {
      // Backing off after a failed send: hold events for the retry.
      _trim();
      return;
    }
    if (_queue.length >= _kBatchSize) {
      unawaited(flush());
      return;
    }
    _scheduleFlush();
  }

  void _scheduleFlush() {
    if (_disposed || _failures > 0) return;
    _flushTimer ??= Timer(_kFlushDelay, () {
      unawaited(flush());
    });
  }

  /// Builds one event with its context, once everything it needs has loaded.
  Future<Map<String, dynamic>> _build(_Pending p) async {
    await _stateReady;
    return _toJson(p, await _appContext());
  }

  void _addReady(Map<String, dynamic> event) {
    final id = event['event_id'];
    for (final e in [..._inflight, ..._ready]) {
      if (e['event_id'] == id) return;
    }
    _ready.add(event);
  }

  /// [onSettled] runs once the server has answered for this event (accepted,
  /// a duplicate, or rejected as invalid), never after a failed send.
  void _addCritical(Map<String, dynamic> event, Future<void> Function() onSettled) {
    final id = event['event_id'];
    if (id is String) _onSettled[id] = onSettled;
    _addReady(event);
  }

  /// Keeps the undelivered events under [_kMaxPending]: the oldest
  /// non-critical ones go first.
  void _trim() {
    var excess = _ready.length + _queue.length - _kMaxPending;
    if (excess <= 0) return;
    var dropped = 0;
    for (var i = 0; i < _ready.length && excess > 0;) {
      if (_kCriticalEvents.contains(_ready[i]['event'])) {
        i++;
        continue;
      }
      _ready.removeAt(i);
      excess--;
      dropped++;
    }
    while (excess > 0 && _queue.isNotEmpty) {
      _queue.removeAt(0);
      excess--;
      dropped++;
    }
    if (dropped > 0) _log('analytics: dropped $dropped oldest undelivered events');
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
      appVersion: _options.appVersion ?? ctx.appVersion,
      properties: props,
      deviceInfo: ctx.deviceInfo,
    ).toJson();
  }

  /// Sends everything waiting, including events kept from failed sends, and
  /// completes when that is done (or has failed and been kept for a retry).
  /// Never throws.
  Future<void> flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    // One send loop at a time. Its first await always yields, so _draining is
    // set here before the loop can clear it.
    return _draining ??= _drain();
  }

  Future<void> _drain() async {
    try {
      await _anonymousIdReady;
      await _stateReady;
      await _outboxReady;
      while (true) {
        if (_queue.isNotEmpty) {
          final ctx = await _appContext();
          final items = List<_Pending>.of(_queue);
          _queue.clear();
          for (final p in items) {
            _ready.add(_toJson(p, ctx));
          }
        }
        if (_ready.isEmpty) {
          if (_outboxDirty) _persistOutbox();
          // Markers and the outbox are written before flush() completes.
          await _storageChain;
          if (_queue.isEmpty && _ready.isEmpty) break;
          continue;
        }

        final n = _ready.length < _kMaxRequestSize ? _ready.length : _kMaxRequestSize;
        final batch = _ready.sublist(0, n);
        _ready.removeRange(0, n);
        _inflight = batch;
        final outcome = await _post(batch);
        _inflight = const [];

        if (outcome == _SendOutcome.retry) {
          _ready.insertAll(0, batch);
          _trim();
          _backOff();
          _persistOutbox();
          await _storageChain;
          break;
        }
        _failures = 0;
        _retryTimer?.cancel();
        _retryTimer = null;
      }
    } catch (e) {
      _log('analytics flush failed: $e');
    } finally {
      _draining = null;
    }
  }

  /// Posts one batch and says what to do with it.
  Future<_SendOutcome> _post(List<Map<String, dynamic>> batch) async {
    final Response<dynamic> res;
    try {
      res = await httpClient.post<dynamic>(
        '$_baseUrl/api/analytics/events',
        data: {'events': batch},
      );
    } catch (e) {
      final retry = _isRetryable(e);
      _log('analytics batch of ${batch.length} failed: ${_describe(e)}'
          '${retry ? ' (kept, will retry)' : ' (dropped)'}');
      return retry ? _SendOutcome.retry : _SendOutcome.dropped;
    }
    final status = res.statusCode ?? 200;
    if (status >= 300) {
      final retry = status == 408 || status == 429 || status >= 500;
      _log('analytics batch of ${batch.length} failed: HTTP $status'
          '${retry ? ' (kept, will retry)' : ' (dropped)'}');
      return retry ? _SendOutcome.retry : _SendOutcome.dropped;
    }
    if (_options.debug) _logBatch(batch, res);
    // The server has answered for every event in the batch: per-event
    // rejections (invalid, duplicate) are final, so they are settled too.
    for (final e in batch) {
      final settle = _onSettled.remove(e['event_id']);
      if (settle != null) _serialStorage(settle);
    }
    return _SendOutcome.delivered;
  }

  /// No answer (offline, DNS, timeout, TLS), a timeout status, rate limiting
  /// or a server error: worth sending again. Any other 4xx is final.
  static bool _isRetryable(Object e) {
    if (e is DioException) {
      final status = e.response?.statusCode;
      if (status == null) return true;
      return status == 408 || status == 429 || status >= 500;
    }
    return true;
  }

  void _backOff() {
    _failures++;
    _flushTimer?.cancel();
    _flushTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    if (_disposed) return;
    final Duration delay;
    if (_failures <= _kRetryDelays.length) {
      delay = _kRetryDelays[_failures - 1];
    } else if (_observer == null) {
      // No lifecycle tracking to wake us on the next foreground.
      delay = _kRetryDelays.last;
    } else {
      return;
    }
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(flush());
    });
  }

  /// Writes every undelivered event (in flight, waiting, queued) to the
  /// outbox, or clears it when there are none. Runs on the storage chain, so
  /// the last call wins.
  void _persistOutbox() {
    _outboxDirty = true;
    _serialStorage(_writeOutbox);
  }

  Future<void> _writeOutbox() async {
    await _anonymousIdReady;
    await _stateReady;
    await _outboxReady;
    final ctx = await _appContext();
    final seen = <String>{};
    var events = <Map<String, dynamic>>[];
    for (final e in [..._inflight, ..._ready, for (final p in _queue) _toJson(p, ctx)]) {
      final id = e['event_id'];
      if (id is String && seen.add(id)) events.add(e);
    }
    if (events.isEmpty) {
      await _stateStore.delete(_kOutboxKey);
      _outboxDirty = false;
      return;
    }
    if (events.length > _kMaxPending) {
      final critical = events.where((e) => _kCriticalEvents.contains(e['event'])).toList();
      final rest = events.where((e) => !_kCriticalEvents.contains(e['event'])).toList();
      final keep = _kMaxPending - critical.length;
      events = [...critical, ...rest.sublist(rest.length - (keep < 0 ? 0 : keep))];
    }
    await _stateStore.write(_kOutboxKey, jsonEncode(events));
  }

  void _logBatch(List<Map<String, dynamic>> batch, Response<dynamic> res) {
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
              ? ' ${batch[index]['event']}'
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
    if (_options.debug) debugPrint('[NestCore] $message');
  }

  /// Sends any queued events, then stops automatic tracking and restores the
  /// error handlers it chained. What cannot be delivered stays in the outbox
  /// for the next launch.
  Future<void> dispose() async {
    final observer = _observer;
    if (observer != null) {
      try {
        WidgetsBinding.instance.removeObserver(observer);
      } catch (_) {}
      _observer = null;
    }
    _removeErrorHooks();
    _retryTimer?.cancel();
    _retryTimer = null;
    final done = flush();
    _disposed = true;
    await done;
    await _storageChain;
  }
}

const Object _unset = Object();
