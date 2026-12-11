// Delivery (1.13.1): failed batches are kept and retried, undelivered events
// survive a kill, first_open / install_attribution are marked done only once
// the server has answered for them (F1), and every client of a project shares
// one analytics service (F2).
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nestcore_flutter/nestcore_flutter.dart';
import 'package:nestcore_flutter/src/analytics/analytics_platform.dart';
import 'package:nestcore_flutter/src/analytics/attribution.dart';
import 'package:nestcore_flutter/src/analytics/models/analytics_event.dart';
import 'package:nestcore_flutter/src/analytics/services/analytics_hub.dart';
import 'package:nestcore_flutter/src/analytics/services/analytics_service.dart';
import 'package:nestcore_flutter/src/client/http_client.dart';

const _outboxKey = 'nestcore_analytics_outbox';
const _firstOpenKey = 'nestcore_analytics_first_open';
const _referrerKey = 'nestcore_analytics_install_referrer';

DioException _offline(String path) => DioException(
      requestOptions: RequestOptions(path: path),
      type: DioExceptionType.connectionError,
      error: "Failed host lookup: 'api.nestcore.io'",
    );

DioException _status(String path, int code) => DioException(
      requestOptions: RequestOptions(path: path),
      type: DioExceptionType.badResponse,
      response: Response(requestOptions: RequestOptions(path: path), statusCode: code),
    );

/// A network that can be offline, answer with an HTTP error, hang, or accept.
class _Net implements NestCoreHttpClient {
  bool offline = false;
  int? failWith;
  Completer<void>? hang;
  dynamic Function(List<Map<String, dynamic>> events)? respond;

  /// Every events request, delivered or not.
  final attempts = <List<Map<String, dynamic>>>[];

  /// Events the server got (requests that returned 2xx).
  final delivered = <Map<String, dynamic>>[];

  @override
  Future<Response<T>> post<T>(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
  }) async {
    if (!path.endsWith('/api/analytics/events')) {
      return Response<T>(requestOptions: RequestOptions(path: path), statusCode: 200);
    }
    final events = [
      for (final e in (data as Map)['events'] as List) Map<String, dynamic>.from(e as Map),
    ];
    attempts.add(events);
    if (hang != null) await hang!.future;
    if (offline) throw _offline(path);
    if (failWith != null) throw _status(path, failWith!);
    delivered.addAll(events);
    return Response<T>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: respond?.call(events) as T?,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  List<String> get names => delivered.map((e) => e['event'] as String).toList();
  int count(String name) => names.where((n) => n == name).length;
}

class _MemoryIdStore implements AnonymousIdStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String id) async => value = id;
}

class _MemoryStateStore implements AnalyticsStateStore {
  final values = <String, String>{};
  int writes = 0;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _FakePlatform implements AnalyticsPlatformInfo, AttributionProvider {
  _FakePlatform(this.platform);
  @override
  final String platform;
  InstallReferrerDetails referrer = const InstallReferrerDetails.unsupported();
  int referrerCalls = 0;

  @override
  Future<AnalyticsAppContext> load() async =>
      AnalyticsAppContext(appVersion: '1.0.0', deviceInfo: AnalyticsDeviceInfo(os: platform));

  @override
  Future<InstallReferrerDetails> installReferrer() async {
    referrerCalls++;
    return referrer;
  }

  @override
  Future<String?> appleAdsToken() async => null;
}

/// One device: storage that survives launches.
class _Device {
  final idStore = _MemoryIdStore();
  final state = _MemoryStateStore();
  final native = _FakePlatform('android');
  final _services = <AnalyticsService>[];

  AnalyticsService create(NestCoreHttpClient net, AnalyticsOptions options) {
    final svc = AnalyticsService(
      httpClient: net,
      baseUrl: 'https://api.test',
      idStore: idStore,
      options: options,
      stateStore: state,
      platformInfo: native,
      attributionProvider: native,
    );
    _services.add(svc);
    return svc;
  }

  AnalyticsService launch(_Net net, {AnalyticsOptions options = const AnalyticsOptions()}) =>
      create(net, options)..start();

  List<Map<String, dynamic>> get outbox {
    final raw = state.values[_outboxKey];
    if (raw == null) return const [];
    return [for (final e in jsonDecode(raw) as List) Map<String, dynamic>.from(e as Map)];
  }

  Future<void> disposeAll() async {
    for (final s in _services) {
      await s.dispose();
    }
    _services.clear();
  }
}

Future<void> _settle(AnalyticsService svc) async {
  await svc.installFlowDone;
  await svc.flush();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Device device;
  setUp(() => device = _Device());
  tearDown(() async {
    await device.disposeAll();
    AnalyticsHub.resetForTesting();
  });

  group('F1: failed sends are kept and retried', () {
    test('first launch offline, then online: first_open is delivered exactly once', () async {
      final net = _Net()..offline = true;
      final svc = device.launch(net);
      await _settle(svc);

      expect(net.attempts, isNotEmpty);
      expect(net.delivered, isEmpty);
      final marker = jsonDecode(device.state.values[_firstOpenKey]!) as Map;
      expect(marker['pending']['event'], 'first_open', reason: 'not done until delivered');
      expect(device.outbox.map((e) => e['event']), contains('first_open'));

      net.offline = false;
      await svc.flush();
      await svc.flush();
      expect(net.count('first_open'), 1);
      expect(net.names, containsAll(['session_start', 'app_open']));
      expect(device.state.values[_firstOpenKey], isNot(startsWith('{')),
          reason: 'marked done once the server answered');
      expect(device.state.values.containsKey(_outboxKey), isFalse, reason: 'outbox cleared');

      // The next launch sends no first_open.
      final net2 = _Net();
      await _settle(device.launch(net2));
      expect(net2.names, isNot(contains('first_open')));
    });

    test('retries on its own after the first backoff (5 s)', () async {
      final net = _Net()..offline = true;
      final svc = device.launch(net);
      await _settle(svc);
      expect(net.attempts, hasLength(1));

      net.offline = false;
      await Future<void>.delayed(const Duration(milliseconds: 5300));
      await svc.flush();
      expect(net.count('first_open'), 1);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a kill between the failure and the retry still delivers on the next launch', () async {
      final net1 = _Net()..offline = true;
      final launch1 = device.launch(net1);
      await _settle(launch1);
      final firstOpenId =
          net1.attempts.expand((b) => b).singleWhere((e) => e['event'] == 'first_open')['event_id'];
      // Killed: never disposed, nothing more runs in that process.

      final net2 = _Net();
      final launch2 = device.launch(net2);
      await _settle(launch2);
      await launch2.flush();

      final firstOpens = net2.delivered.where((e) => e['event'] == 'first_open').toList();
      expect(firstOpens, hasLength(1));
      expect(firstOpens.single['event_id'], firstOpenId, reason: 'the same event, not a new one');
      // launch 1's lifecycle events came back from the outbox too.
      expect(net2.count('app_open'), 2);
      expect(device.state.values[_firstOpenKey], isNot(startsWith('{')));
    });

    test('the first_open marker alone is enough when the outbox was lost', () async {
      final net1 = _Net()..offline = true;
      await _settle(device.launch(net1));
      device.state.values.remove(_outboxKey);

      final net2 = _Net();
      await _settle(device.launch(net2));
      expect(net2.count('first_open'), 1);
    });

    test('install_attribution is kept the same way and the referrer is not re-read', () async {
      device.native.referrer = const InstallReferrerDetails(
          status: InstallReferrerStatus.ok, referrer: 'utm_source=reddit&utm_campaign=launch');
      final net1 = _Net()..offline = true;
      await _settle(device.launch(net1));
      expect(device.state.values[_referrerKey], startsWith('{'));

      final net2 = _Net();
      await _settle(device.launch(net2));
      expect(net2.count('install_attribution'), 1);
      expect(net2.delivered.singleWhere((e) => e['event'] == 'first_open')['properties'],
          containsPair('utm_source', 'reddit'));
      expect(device.native.referrerCalls, 1);
      expect(device.state.values[_referrerKey], 'done');
    });

    test('backgrounding persists what is in flight, so a kill mid-send loses nothing', () async {
      final net1 = _Net()..hang = Completer<void>();
      final launch1 = device.launch(net1);
      await launch1.installFlowDone;
      launch1.track('purchase');
      unawaited(launch1.flush()); // request starts and never returns
      await Future<void>.delayed(Duration.zero);
      launch1.track('after_send_started');
      launch1.handleAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final saved = device.outbox.map((e) => e['event']).toList();
      expect(saved, containsAll(['purchase', 'first_open', 'after_send_started']));

      final net2 = _Net();
      await _settle(device.launch(net2));
      expect(net2.count('purchase'), 1);
      expect(net2.count('after_send_started'), 1);
      expect(net2.count('first_open'), 1);

      // Let launch 1's request end so teardown can dispose it.
      net1.offline = true;
      net1.hang!.complete();
    });

    test('5xx and 429 are retried', () async {
      for (final code in [503, 429]) {
        final net = _Net()..failWith = code;
        final svc = device.launch(net, options: const AnalyticsOptions(autoTrack: false));
        svc.track('e$code');
        await svc.flush();
        expect(net.delivered, isEmpty);
        net.failWith = null;
        await svc.flush();
        expect(net.names, ['e$code']);
      }
    });

    test('a 4xx is final: the batch is not sent again', () async {
      final net = _Net()..failWith = 400;
      final svc = device.launch(net, options: const AnalyticsOptions(autoTrack: false));
      svc.track('bad');
      await svc.flush();
      net.failWith = null;
      await svc.flush();
      expect(net.attempts, hasLength(1));
      expect(net.delivered, isEmpty);
      expect(device.state.values.containsKey(_outboxKey), isFalse);
    });

    test('a per-event rejection settles first_open (no endless resend)', () async {
      final net = _Net()
        ..respond = (events) => {
              'accepted': events.length - 1,
              'rejected': 1,
              'errors': [
                {
                  'index': events.indexWhere((e) => e['event'] == 'first_open'),
                  'reason': 'invalid_timestamp',
                },
              ],
            };
      await _settle(device.launch(net));
      expect(device.state.values[_firstOpenKey], isNot(startsWith('{')));

      final net2 = _Net();
      await _settle(device.launch(net2));
      expect(net2.attempts.expand((b) => b).map((e) => e['event']), isNot(contains('first_open')));
    });

    test('offline queue is capped at 500, dropping oldest non-critical events first', () async {
      final net = _Net()..offline = true;
      final svc = device.launch(net);
      await _settle(svc);
      for (var i = 0; i < 700; i++) {
        svc.track('e$i');
      }
      await svc.flush();

      final saved = device.outbox;
      expect(saved.length, lessThanOrEqualTo(500));
      expect(saved.map((e) => e['event']), contains('first_open'));
      expect(saved.map((e) => e['event']), contains('e699'), reason: 'newest kept');
      expect(saved.map((e) => e['event']), isNot(contains('e0')), reason: 'oldest dropped');
    });

    test('online sends write no outbox', () async {
      final net = _Net();
      final svc = device.launch(net);
      await _settle(svc);
      svc.track('x');
      await svc.flush();
      expect(device.state.values.containsKey(_outboxKey), isFalse);
      expect(net.count('first_open'), 1);
    });

    test('dispose while offline keeps the events for the next launch', () async {
      final net = _Net()..offline = true;
      final svc = device.launch(net, options: const AnalyticsOptions(autoTrack: false));
      svc.track('late');
      await svc.dispose();
      expect(device.outbox.map((e) => e['event']), ['late']);

      final net2 = _Net();
      final next = device.launch(net2, options: const AnalyticsOptions(autoTrack: false));
      await next.flush();
      expect(net2.names, ['late']);
    });
  });

  group('F2: one analytics service per project', () {
    AnalyticsServiceFactory factory() =>
        (http, baseUrl, options) => device.create(http, options);

    AnalyticsService acquire(Object owner, _Net net,
            {String project = 'app', AnalyticsOptions options = const AnalyticsOptions()}) =>
        AnalyticsHub.acquire(
          baseUrl: 'https://api.test',
          projectSlug: project,
          owner: owner,
          httpClient: net,
          options: options,
          create: factory(),
        );

    Future<void> release(Object owner, {String project = 'app'}) =>
        AnalyticsHub.release(baseUrl: 'https://api.test', projectSlug: project, owner: owner);

    test('many clients: one session, one app_open / session_start / first_open', () async {
      final net = _Net();
      final a = acquire(Object(), net);
      final b = acquire(Object(), net);
      final c = acquire(Object(), net);
      expect(identical(a, b) && identical(b, c), isTrue);
      await _settle(a);

      expect(net.count('app_open'), 1);
      expect(net.count('session_start'), 1);
      expect(net.count('first_open'), 1);
      expect(AnalyticsHub.liveProjects, 1);
    });

    test('framework clients with autoTrack: false, then one with autoTrack: true', () async {
      final net = _Net();
      final framework = acquire(Object(), net, options: const AnalyticsOptions(autoTrack: false));
      await framework.flush();
      expect(net.delivered, isEmpty);

      final owner = acquire(Object(), net);
      expect(identical(owner, framework), isTrue);
      await _settle(owner);
      expect(net.count('app_open'), 1);

      // Another autoTrack: false client doesn't turn it off or start it again.
      acquire(Object(), net, options: const AnalyticsOptions(autoTrack: false));
      expect(owner.options.autoTrack, isTrue);
      framework.track('from_framework');
      await owner.flush();
      expect(net.count('app_open'), 1);
      expect(net.delivered.singleWhere((e) => e['event'] == 'from_framework')['session_id'],
          owner.sessionId);
    });

    test('disposing one client keeps tracking and moves sends to a live client', () async {
      final net1 = _Net();
      final net2 = _Net();
      final first = Object();
      final second = Object();
      final svc = acquire(first, net1);
      acquire(second, net2);
      await _settle(svc);

      await release(first);
      expect(svc.isDisposed, isFalse);
      expect(identical(svc.httpClient, net2), isTrue);
      svc.track('after_release');
      await svc.flush();
      expect(net2.names, ['after_release']);

      await release(second);
      expect(svc.isDisposed, isTrue);
      expect(AnalyticsHub.liveProjects, 0);
    });

    test('the last release flushes; a later client gets a fresh service', () async {
      final net = _Net();
      final owner = Object();
      final svc = acquire(owner, net, options: const AnalyticsOptions(autoTrack: false));
      svc.track('queued');
      await release(owner);
      expect(net.names, ['queued']);

      final again = acquire(Object(), net, options: const AnalyticsOptions(autoTrack: false));
      expect(identical(again, svc), isFalse);
    });

    test('different projects do not share', () {
      final net = _Net();
      final a = acquire(Object(), net, project: 'one', options: const AnalyticsOptions(autoTrack: false));
      final b = acquire(Object(), net, project: 'two', options: const AnalyticsOptions(autoTrack: false));
      expect(identical(a, b), isFalse);
      expect(AnalyticsHub.liveProjects, 2);
    });

    test('later clients can add captureErrors / debug but not change the owner', () {
      final net = _Net();
      final svc = acquire(Object(), net,
          options: const AnalyticsOptions(sessionTimeout: Duration(minutes: 5), captureErrors: false));
      acquire(Object(), net,
          options: const AnalyticsOptions(sessionTimeout: Duration(minutes: 60), debug: true));
      expect(svc.options.sessionTimeout, const Duration(minutes: 5));
      expect(svc.options.debug, isTrue);
    });

    test('NestCoreClient.create() twice shares client.analytics', () async {
      await EnvConfig.initialize();
      // {"role":"anon","project_slug":"hub-test"}
      const key = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9'
          '.eyJyb2xlIjoiYW5vbiIsInByb2plY3Rfc2x1ZyI6Imh1Yi10ZXN0In0'
          '.sig';
      final a = NestCoreClient.create(
          anonKey: key, analyticsOptions: const AnalyticsOptions(autoTrack: false));
      final b = NestCoreClient.create(
          anonKey: key, analyticsOptions: const AnalyticsOptions(autoTrack: false));
      expect(b.analytics.sessionId, a.analytics.sessionId);
      expect(b.analytics.anonymousId, a.analytics.anonymousId);
      expect(AnalyticsHub.liveProjects, 1);
      a.dispose();
      b.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(AnalyticsHub.liveProjects, 0);
    });
  });
}
