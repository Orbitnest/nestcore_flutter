import 'dart:async';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';
import '../../client/http_client.dart';
import '../models/analytics_event.dart';

const int _kBatchSize = 50;
const Duration _kFlushDelay = Duration(seconds: 5);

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

class AnalyticsService {
  final NestCoreHttpClient _httpClient;
  final String _baseUrl;

  /// Stable per-install id. Starts as a fresh UUID and is replaced by the
  /// stored one once it loads; queued events are sent with the final value.
  String get anonymousId => _anonymousId;
  String _anonymousId;
  late final Future<void> _anonymousIdReady;
  final String sessionId;

  String? _userId;
  final List<AnalyticsEvent> _queue = [];
  Timer? _flushTimer;

  AnalyticsService({
    required NestCoreHttpClient httpClient,
    required String baseUrl,
    AnonymousIdStore idStore = const SecureAnonymousIdStore(),
  })  : _httpClient = httpClient,
        _baseUrl = baseUrl,
        _anonymousId = const Uuid().v4(),
        sessionId = const Uuid().v4() {
    _anonymousIdReady = _loadAnonymousId(idStore);
  }

  /// Reuse the stored id, or persist the fresh one. Storage failures (e.g. a
  /// locked keychain) keep the in-memory id for this launch: analytics must
  /// never throw into the app.
  Future<void> _loadAnonymousId(AnonymousIdStore store) async {
    try {
      final stored = await store.read();
      if (stored != null && stored.isNotEmpty && stored.length <= 256) {
        _anonymousId = stored;
      } else {
        await store.write(_anonymousId);
      }
    } catch (_) {}
  }

  void identify(String userId, {Map<String, dynamic>? traits}) {
    _userId = userId;
    _enqueue('identify', properties: traits);
  }

  void track(String event, {Map<String, dynamic>? properties}) {
    _enqueue(event, properties: properties);
  }

  void screen(String screenName, {Map<String, dynamic>? properties}) {
    _enqueue('screen_view', properties: {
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

  void _enqueue(String event, {Map<String, dynamic>? properties}) {
    final analyticsEvent = AnalyticsEvent(
      eventId: const Uuid().v4(),
      event: event,
      anonymousId: anonymousId,
      platform: 'flutter',
      timestamp: DateTime.now().toUtc().toIso8601String(),
      sessionId: sessionId,
      userId: _userId,
      properties: properties,
    );

    _queue.add(analyticsEvent);

    if (_queue.length >= _kBatchSize) {
      unawaited(flush());
      return;
    }

    _flushTimer ??= Timer(_kFlushDelay, () {
      unawaited(flush());
    });
  }

  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;

    if (_queue.isEmpty) return;

    final batch = List<AnalyticsEvent>.from(_queue);
    _queue.clear();

    try {
      await _anonymousIdReady;
      await _httpClient.post(
        '$_baseUrl/api/analytics/events',
        data: {
          // Events queued before the stored id loaded carry the provisional
          // one; every event of this instance belongs to the same install.
          'events': batch
              .map((e) => {...e.toJson(), 'anonymous_id': _anonymousId})
              .toList(),
        },
      );
    } catch (_) {
      // Silently discard failed batches — analytics must never crash the app.
    }
  }

  /// Sends any queued events, then stops the flush timer.
  Future<void> dispose() => flush();
}
