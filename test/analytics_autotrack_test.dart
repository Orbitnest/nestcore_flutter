// Automatic analytics (1.13.0): lifecycle events, sessions, screen views,
// event context, debug logging, install attribution, campaigns and error
// hooks. Everything native is faked through the injectable interfaces.
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nestcore_flutter/nestcore_flutter.dart';
import 'package:nestcore_flutter/src/analytics/analytics_platform.dart';
import 'package:nestcore_flutter/src/analytics/attribution.dart';
import 'package:nestcore_flutter/src/analytics/models/analytics_event.dart';
import 'package:nestcore_flutter/src/analytics/services/analytics_service.dart';
import 'package:nestcore_flutter/src/client/http_client.dart';

class _Post {
  final String path;
  final dynamic data;
  _Post(this.path, this.data);
}

class _FakeHttp implements NestCoreHttpClient {
  final posts = <_Post>[];
  dynamic Function(String path, dynamic data)? respond;
  Object? throwOnEvents;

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
    posts.add(_Post(path, data));
    if (throwOnEvents != null && path.endsWith('/events')) throw throwOnEvents!;
    return Response<T>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: respond?.call(path, data) as T?,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  List<Map<String, dynamic>> get events => [
        for (final p in posts)
          if (p.path.endsWith('/api/analytics/events'))
            for (final e in (p.data as Map)['events'] as List)
              Map<String, dynamic>.from(e as Map),
      ];

  List<_Post> get appleAdsPosts =>
      posts.where((p) => p.path.endsWith('/api/analytics/attribution/apple-ads')).toList();

  List<String> get names => events.map((e) => e['event'] as String).toList();

  Map<String, dynamic> single(String name) => events.singleWhere((e) => e['event'] == name);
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
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _FakePlatform implements AnalyticsPlatformInfo, AttributionProvider {
  _FakePlatform(this.platform);

  @override
  final String platform;

  InstallReferrerDetails referrer = const InstallReferrerDetails.unsupported();
  Duration referrerDelay = Duration.zero;
  int referrerCalls = 0;

  String? appleToken = 'apple-token';
  Object? appleError;
  int appleCalls = 0;

  @override
  Future<AnalyticsAppContext> load() async => AnalyticsAppContext(
        appVersion: '2.3.4',
        deviceInfo: AnalyticsDeviceInfo(
          model: 'Pixel 9',
          os: platform,
          osVersion: '16',
          brand: 'Google',
          locale: 'en-US',
          timezone: 'Europe/Berlin',
          isTablet: false,
          screenWidth: 412,
          screenHeight: 915,
        ),
      );

  @override
  Future<InstallReferrerDetails> installReferrer() async {
    referrerCalls++;
    if (referrerDelay > Duration.zero) await Future<void>.delayed(referrerDelay);
    return referrer;
  }

  @override
  Future<String?> appleAdsToken() async {
    appleCalls++;
    if (appleError != null) throw appleError!;
    return appleToken;
  }
}

/// One device: storage that survives "launches", a fake clock and platform.
class _Device {
  _Device({String platform = 'android'}) : native = _FakePlatform(platform);

  final idStore = _MemoryIdStore();
  final state = _MemoryStateStore();
  final _FakePlatform native;
  DateTime now = DateTime.utc(2026, 12, 1, 10);

  final _services = <AnalyticsService>[];

  /// Creates a service the way NestCoreClient does (constructor + start()).
  AnalyticsService launch(_FakeHttp http,
      {AnalyticsOptions options = const AnalyticsOptions(), bool start = true}) {
    final svc = AnalyticsService(
      httpClient: http,
      baseUrl: 'https://api.test',
      idStore: idStore,
      options: options,
      stateStore: state,
      platformInfo: native,
      attributionProvider: native,
      clock: () => now,
    );
    _services.add(svc);
    if (start) svc.start();
    return svc;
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
  tearDown(() => device.disposeAll());

  group('lifecycle', () {
    test('first launch: session_start, app_open and first_open', () async {
      final http = _FakeHttp();
      final svc = device.launch(http);
      await _settle(svc);

      expect(http.names, containsAll(['session_start', 'app_open', 'first_open']));
      expect(http.names.where((n) => n == 'first_open'), hasLength(1));
      final open = http.single('app_open');
      expect(open['properties']['cold_start'], true);
      expect(open['session_id'], http.single('session_start')['session_id']);
      expect(open['session_id'], svc.sessionId);
    });

    test('first_open fires once across two launches', () async {
      final http1 = _FakeHttp();
      await _settle(device.launch(http1));
      final http2 = _FakeHttp();
      final second = device.launch(http2);
      await _settle(second);

      expect(http1.names.where((n) => n == 'first_open'), hasLength(1));
      expect(http2.names, isNot(contains('first_open')));
      // Every cold start still opens the app and starts a session.
      expect(http2.names, containsAll(['app_open', 'session_start']));
    });

    test('an install updated from an older SDK (stored id) gets no first_open', () async {
      device.idStore.value = 'id-from-1.12';
      final http = _FakeHttp();
      await _settle(device.launch(http));
      expect(http.names, isNot(contains('first_open')));
      expect(device.state.values['nestcore_analytics_first_open'], isNotNull);
    });

    test('short background keeps the session; >30 min starts a new one', () async {
      final http = _FakeHttp();
      final svc = device.launch(http);
      await svc.installFlowDone;
      final first = svc.sessionId;
      final t0 = device.now;

      device.now = t0.add(const Duration(minutes: 1));
      svc.handleAppLifecycleState(AppLifecycleState.paused);
      device.now = t0.add(const Duration(minutes: 10));
      svc.handleAppLifecycleState(AppLifecycleState.resumed);
      expect(svc.sessionId, first);

      device.now = t0.add(const Duration(minutes: 11));
      svc.handleAppLifecycleState(AppLifecycleState.paused);
      device.now = t0.add(const Duration(minutes: 50));
      svc.handleAppLifecycleState(AppLifecycleState.resumed);
      await svc.flush();

      expect(svc.sessionId, isNot(first));
      expect(http.names.where((n) => n == 'app_open'), hasLength(3));
      expect(http.names.where((n) => n == 'session_start'), hasLength(2));

      final end = http.single('session_end');
      expect(end['session_id'], first);
      expect(end['properties']['duration_ms'], const Duration(minutes: 11).inMilliseconds);
      expect(end['timestamp'], t0.add(const Duration(minutes: 11)).toIso8601String());

      final starts = http.events.where((e) => e['event'] == 'session_start').toList();
      expect(starts.last['session_id'], svc.sessionId);
      final opens = http.events.where((e) => e['event'] == 'app_open').toList();
      expect(opens.last['properties']['cold_start'], false);
      expect(opens.last['session_id'], svc.sessionId);
    });

    test('lifecycle changes from the binding are observed and pausing flushes', () async {
      final http = _FakeHttp();
      final svc = device.launch(http);
      await svc.installFlowDone;
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await Future<void>.delayed(Duration.zero);
      expect(http.posts, isNotEmpty, reason: 'pause flushes the queue');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await svc.flush();
      expect(http.names.where((n) => n == 'app_open'), hasLength(2));
    });

    test('a session killed in the background is ended on the next launch', () async {
      final http1 = _FakeHttp();
      final launch1 = device.launch(http1);
      await launch1.installFlowDone;
      final oldSession = launch1.sessionId;
      device.now = device.now.add(const Duration(minutes: 4));
      launch1.handleAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(Duration.zero);
      await launch1.dispose(); // process killed

      final http2 = _FakeHttp();
      device.now = device.now.add(const Duration(hours: 2));
      await _settle(device.launch(http2));
      final end = http2.single('session_end');
      expect(end['session_id'], oldSession);
      expect(end['properties']['duration_ms'], const Duration(minutes: 4).inMilliseconds);
    });

    test('autoTrack: false sends no automatic events; manual calls still work', () async {
      final http = _FakeHttp();
      final svc = device.launch(http, options: const AnalyticsOptions(autoTrack: false));
      svc.handleAppLifecycleState(AppLifecycleState.paused);
      svc.handleAppLifecycleState(AppLifecycleState.resumed);
      await _settle(svc);
      expect(http.posts, isEmpty);
      expect(device.native.referrerCalls, 0);

      svc.track('purchase');
      await svc.flush();
      expect(http.names, ['purchase']);
    });

    test('attribution: false keeps lifecycle events but skips attribution', () async {
      device.native.referrer = const InstallReferrerDetails(
          status: InstallReferrerStatus.ok, referrer: 'utm_source=reddit');
      final http = _FakeHttp();
      await _settle(device.launch(http, options: const AnalyticsOptions(attribution: false)));
      expect(http.names, containsAll(['first_open', 'app_open']));
      expect(http.names, isNot(contains('install_attribution')));
      expect(device.native.referrerCalls, 0);
    });
  });

  group('event context', () {
    test('every event has platform, sdk_version, app_version and device_info', () async {
      final http = _FakeHttp();
      final svc = device.launch(http);
      await svc.installFlowDone;
      svc.track('custom', properties: {'a': 1});
      svc.identify('user-1');
      await svc.flush();

      expect(http.events, isNotEmpty);
      for (final e in http.events) {
        expect(e['platform'], 'android');
        expect(e['sdk_version'], 'nestcore_flutter/${NestCoreConstants.version}');
        expect(e['app_version'], '2.3.4');
        expect(e['device_info'], containsPair('model', 'Pixel 9'));
        expect(e['device_info'], containsPair('os', 'android'));
        expect(e['device_info'], containsPair('screen_width', 412));
        expect(e['anonymous_id'], svc.anonymousId);
        expect(e['event_id'], isNotEmpty);
        expect(DateTime.parse(e['timestamp'] as String).isUtc, isTrue);
      }
      expect(NestCoreConstants.version, '1.13.1');
    });

    test('appVersion option overrides the bundle version', () async {
      final http = _FakeHttp();
      final svc = device.launch(http,
          options: const AnalyticsOptions(autoTrack: false, appVersion: '9.9.9'));
      svc.track('x');
      await svc.flush();
      expect(http.single('x')['app_version'], '9.9.9');
    });

    test('screen() sends screen_name and screen', () async {
      final http = _FakeHttp();
      final svc = device.launch(http, options: const AnalyticsOptions(autoTrack: false));
      NestCoreAnalytics(svc).screen('Settings', properties: {'tab': 'billing'});
      await svc.flush();
      expect(http.single('screen_view')['properties'],
          {'screen_name': 'Settings', 'screen': 'Settings', 'tab': 'billing'});
    });
  });

  group('NestCoreNavigatorObserver', () {
    late _FakeHttp http;
    late AnalyticsService svc;

    setUp(() {
      http = _FakeHttp();
      svc = device.launch(http, options: const AnalyticsOptions(autoTrack: false));
    });

    Route<void> page(String? name) =>
        MaterialPageRoute<void>(builder: (_) => const SizedBox(), settings: RouteSettings(name: name));

    test('push, pop and replace emit screen_view with screen_name', () async {
      final observer = NestCoreNavigatorObserver(NestCoreAnalytics(svc));
      final home = page('/home');
      final details = page('/details');
      observer.didPush(home, null);
      observer.didPush(details, home);
      observer.didPop(details, home);
      observer.didReplace(newRoute: page('/settings'), oldRoute: home);
      await svc.flush();

      expect(http.events.map((e) => e['properties']['screen_name']),
          ['/home', '/details', '/home', '/settings']);
      expect(http.events.every((e) => e['event'] == 'screen_view'), isTrue);
      expect(http.events.first['properties']['screen'], '/home');
    });

    test('unnamed routes and dialogs are skipped; nameExtractor names them', () async {
      final observer = NestCoreNavigatorObserver(NestCoreAnalytics(svc));
      final home = page('/home');
      observer.didPush(page(null), null);
      final dialog = RawDialogRoute<void>(
        pageBuilder: (_, __, ___) => const SizedBox(),
        settings: const RouteSettings(name: 'dialog'),
      );
      observer.didPush(dialog, home);
      observer.didPop(dialog, home);
      await svc.flush();
      expect(http.posts, isEmpty);

      final named = NestCoreNavigatorObserver(NestCoreAnalytics(svc),
          nameExtractor: (route) => 'Screen ${route.runtimeType}'.split('<').first);
      named.didPush(page(null), null);
      await svc.flush();
      expect(http.single('screen_view')['properties']['screen_name'], 'Screen MaterialPageRoute');
    });
  });

  group('debug mode', () {
    late List<String> logs;
    late DebugPrintCallback original;

    setUp(() {
      logs = [];
      original = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => logs.add(message ?? '');
    });
    tearDown(() => debugPrint = original);

    test('logs accepted / rejected / per-event errors', () async {
      final http = _FakeHttp()
        ..respond = (path, data) {
          final events = (data as Map)['events'] as List;
          return {
            'accepted': 1,
            'rejected': 1,
            'errors': [
              {'event_id': (events[1] as Map)['event_id'], 'index': 1, 'reason': 'event: too long'},
            ],
          };
        };
      final svc = device.launch(http,
          options: const AnalyticsOptions(autoTrack: false, debug: true));
      svc.track('ok');
      svc.track('x' * 300);
      await svc.flush();

      expect(logs.join('\n'), contains('accepted=1 rejected=1'));
      expect(logs.join('\n'), contains('event: too long'));
    });

    test('logs transport failures instead of swallowing them', () async {
      final http = _FakeHttp()
        ..throwOnEvents = DioException(
          requestOptions: RequestOptions(path: '/api/analytics/events'),
          response: Response(
            requestOptions: RequestOptions(path: '/api/analytics/events'),
            statusCode: 400,
            data: {'message': 'events must be an array'},
          ),
        );
      final svc = device.launch(http,
          options: const AnalyticsOptions(autoTrack: false, debug: true));
      svc.track('e');
      await svc.flush(); // never throws
      expect(logs.join('\n'), contains('HTTP 400'));
      expect(logs.join('\n'), contains('events must be an array'));
    });

    test('non-debug stays silent', () async {
      final http = _FakeHttp()..throwOnEvents = Exception('offline');
      final svc = device.launch(http, options: const AnalyticsOptions(autoTrack: false));
      svc.track('e');
      await svc.flush();
      expect(logs, isEmpty);
    });
  });

  group('install referrer parsing', () {
    test('utm values and gclid', () {
      final c = parseInstallReferrer(
          'utm_source=reddit&utm_medium=social&utm_campaign=launch%20week'
          '&utm_content=banner&utm_term=split+bills&gclid=Cj0abc&other=1');
      expect(c.values, {
        'utm_source': 'reddit',
        'utm_medium': 'social',
        'utm_campaign': 'launch week',
        'utm_content': 'banner',
        'utm_term': 'split bills',
        'gclid': 'Cj0abc',
      });
      expect(c.utm.containsKey('gclid'), isFalse);
    });

    test('organic Play installs parse too (the server decides)', () {
      final c = parseInstallReferrer('utm_source=google-play&utm_medium=organic');
      expect(c.source, 'google-play');
      expect(c.medium, 'organic');
    });

    test('double-encoded referrer', () {
      final c = parseInstallReferrer('utm_source%3Dtiktok%26utm_campaign%3Dfall');
      expect(c.source, 'tiktok');
      expect(c.campaign, 'fall');
    });

    test('malformed input never throws', () {
      expect(parseInstallReferrer(null).isEmpty, isTrue);
      expect(parseInstallReferrer('').isEmpty, isTrue);
      expect(parseInstallReferrer('not a query').isEmpty, isTrue);
      expect(parseInstallReferrer('&&=x&utm_source=&utm_medium').isEmpty, isTrue);
      final bad = parseInstallReferrer('utm_source=%E0%A4%A&utm_campaign=ok');
      expect(bad.source, '%E0%A4%A');
      expect(bad.campaign, 'ok');
    });

    test('deep link campaign', () {
      final c = parseCampaignUri(Uri.parse('https://x.io/i?utm_source=ig&gclid=G1&foo=bar'));
      expect(c.values, {'utm_source': 'ig', 'gclid': 'G1'});
      expect(parseCampaignUri(Uri.parse('myapp://home?foo=bar')).isEmpty, isTrue);
    });
  });

  group('Android install referrer', () {
    test('install_attribution is sent once; first_open carries utm props', () async {
      device.native.referrer = const InstallReferrerDetails(
        status: InstallReferrerStatus.ok,
        referrer: 'utm_source=reddit&utm_medium=cpc&utm_campaign=launch&gclid=G123',
        installBeginTimestampSeconds: 1764583200,
        referrerClickTimestampSeconds: 1764583100,
      );
      final http1 = _FakeHttp();
      await _settle(device.launch(http1));

      final first = http1.single('first_open')['properties'] as Map;
      expect(first['utm_source'], 'reddit');
      expect(first['utm_medium'], 'cpc');
      expect(first['utm_campaign'], 'launch');
      expect(first['gclid'], 'G123');

      final attribution = http1.single('install_attribution')['properties'] as Map;
      expect(attribution, {
        'network': 'play_install_referrer',
        'source': 'reddit',
        'medium': 'cpc',
        'campaign': 'launch',
        'gclid': 'G123',
        'referrer': 'utm_source=reddit&utm_medium=cpc&utm_campaign=launch&gclid=G123',
        'install_begin_ts': 1764583200,
        'referrer_click_ts': 1764583100,
      });

      final http2 = _FakeHttp();
      await _settle(device.launch(http2));
      expect(http2.names, isNot(contains('install_attribution')));
      expect(device.native.referrerCalls, 1);
    });

    test('raw referrer is capped at 1000 chars', () async {
      device.native.referrer = InstallReferrerDetails(
          status: InstallReferrerStatus.ok, referrer: 'utm_source=a&x=${'y' * 2000}');
      final http = _FakeHttp();
      await _settle(device.launch(http));
      expect((http.single('install_attribution')['properties']['referrer'] as String).length, 1000);
    });

    test('unavailable referrer is retried on later launches, at most 3 times', () async {
      device.native.referrer = const InstallReferrerDetails.unavailable();
      for (var i = 0; i < 5; i++) {
        await _settle(device.launch(_FakeHttp()));
      }
      expect(device.native.referrerCalls, 3);
    });

    test('a slow referrer does not hold first_open past ~3s', () async {
      device.native
        ..referrer = const InstallReferrerDetails(
            status: InstallReferrerStatus.ok, referrer: 'utm_source=slow')
        ..referrerDelay = const Duration(seconds: 4);
      final http = _FakeHttp();
      final svc = device.launch(http);
      await Future<void>.delayed(const Duration(milliseconds: 3300));
      await svc.flush();
      expect(http.names, contains('first_open'));
      expect(http.single('first_open')['properties'], isNot(contains('utm_source')));
      expect(http.names, isNot(contains('install_attribution')));

      await _settle(svc);
      expect(http.single('install_attribution')['properties']['source'], 'slow');
    });

    test('not attempted on iOS', () async {
      device = _Device(platform: 'ios');
      await _settle(device.launch(_FakeHttp()));
      expect(device.native.referrerCalls, 0);
    });
  });

  group('Apple Search Ads', () {
    setUp(() => device = _Device(platform: 'ios'));

    test('posts anonymous_id + token and stops once attributed', () async {
      final http = _FakeHttp()
        ..respond = (path, data) => path.endsWith('apple-ads')
            ? {'attributed': true, 'retry': false, 'attribution': {'campaign_id': 1}}
            : null;
      final svc = device.launch(http);
      await _settle(svc);

      final body = http.appleAdsPosts.single.data as Map;
      expect(body, {'anonymous_id': svc.anonymousId, 'token': 'apple-token'});
      expect(http.appleAdsPosts.single.path,
          'https://api.test/api/analytics/attribution/apple-ads');

      final http2 = _FakeHttp();
      await _settle(device.launch(http2));
      expect(http2.appleAdsPosts, isEmpty);
      expect(device.native.appleCalls, 1);
    });

    test('includes user_id when identified', () async {
      final http = _FakeHttp()..respond = (p, d) => {'attributed': false, 'retry': false};
      final svc = device.launch(http, start: false);
      svc.identify('user-7');
      svc.start();
      await _settle(svc);
      expect((http.appleAdsPosts.single.data as Map)['user_id'], 'user-7');
    });

    test('retry: true is retried on later launches, max 3 attempts', () async {
      for (var i = 0; i < 5; i++) {
        final http = _FakeHttp()..respond = (p, d) => {'attributed': false, 'retry': true};
        await _settle(device.launch(http));
        device.now = device.now.add(const Duration(hours: 1));
      }
      expect(device.native.appleCalls, 3);
    });

    test('retry: false is final', () async {
      for (var i = 0; i < 3; i++) {
        final http = _FakeHttp()..respond = (p, d) => {'attributed': false, 'retry': false};
        await _settle(device.launch(http));
      }
      expect(device.native.appleCalls, 1);
    });

    test('nothing is attempted more than 24h after first_open', () async {
      final http1 = _FakeHttp()..respond = (p, d) => {'attributed': false, 'retry': true};
      await _settle(device.launch(http1));
      device.now = device.now.add(const Duration(hours: 25));
      final http2 = _FakeHttp()..respond = (p, d) => {'attributed': false, 'retry': true};
      await _settle(device.launch(http2));
      expect(http2.appleAdsPosts, isEmpty);
      expect(device.native.appleCalls, 1);
    });

    test('no AdServices (token null) is final and posts nothing', () async {
      device.native.appleToken = null;
      final http = _FakeHttp();
      await _settle(device.launch(http));
      await _settle(device.launch(_FakeHttp()));
      expect(http.appleAdsPosts, isEmpty);
      expect(device.native.appleCalls, 1);
    });

    test('a failed request counts as an attempt and never throws', () async {
      final http = _FakeHttp()..respond = (p, d) => throw Exception('offline');
      await _settle(device.launch(http));
      expect(http.appleAdsPosts, hasLength(1));
      expect(device.state.values['nestcore_analytics_apple_ads'], contains('"attempts":1'));
    });
  });

  group('campaigns', () {
    test('setCampaign adds utm super-properties and sends campaign_open', () async {
      final http = _FakeHttp();
      final svc = device.launch(http, options: const AnalyticsOptions(autoTrack: false));
      final analytics = NestCoreAnalytics(svc);
      svc.track('before');
      analytics.setCampaign(source: 'newsletter', medium: 'email', campaign: 'dec', term: ' ');
      svc.track('after', properties: {'utm_campaign': 'explicit wins'});
      await svc.flush();

      expect(http.single('before')['properties'], isEmpty);
      expect(http.single('campaign_open')['properties'],
          {'utm_source': 'newsletter', 'utm_medium': 'email', 'utm_campaign': 'dec'});
      expect(http.single('after')['properties'],
          {'utm_source': 'newsletter', 'utm_medium': 'email', 'utm_campaign': 'explicit wins'});
    });

    test('setCampaignFromUri reads utm_* and gclid; persists 30 days', () async {
      final http = _FakeHttp();
      final svc = device.launch(http, options: const AnalyticsOptions(autoTrack: false));
      final analytics = NestCoreAnalytics(svc);
      expect(analytics.setCampaignFromUri(Uri.parse('myapp://open?foo=1')), isFalse);
      expect(
          analytics.setCampaignFromUri(Uri.parse(
              'https://link.app/x?utm_source=tiktok&utm_campaign=winter&gclid=G9')),
          isTrue);
      await svc.flush();
      expect(http.names, ['campaign_open']);
      expect(http.single('campaign_open')['properties'],
          {'utm_source': 'tiktok', 'utm_campaign': 'winter', 'gclid': 'G9'});

      // Next launch, 10 days later: still attached (gclid is not a super-property).
      device.now = device.now.add(const Duration(days: 10));
      final http2 = _FakeHttp();
      final next = device.launch(http2, options: const AnalyticsOptions(autoTrack: false));
      next.track('purchase');
      await next.flush();
      expect(http2.single('purchase')['properties'],
          {'utm_source': 'tiktok', 'utm_campaign': 'winter'});

      // 31 days after the link: expired.
      device.now = device.now.add(const Duration(days: 21));
      final http3 = _FakeHttp();
      final later = device.launch(http3, options: const AnalyticsOptions(autoTrack: false));
      later.track('purchase');
      await later.flush();
      expect(http3.single('purchase')['properties'], isEmpty);
      expect(device.state.values.containsKey('nestcore_analytics_campaign'), isFalse);
    });
  });

  group('captureErrors', () {
    late FlutterExceptionHandler? savedFlutter;
    late ui.ErrorCallback? savedPlatform;

    setUp(() {
      savedFlutter = FlutterError.onError;
      savedPlatform = ui.PlatformDispatcher.instance.onError;
    });
    tearDown(() {
      FlutterError.onError = savedFlutter;
      ui.PlatformDispatcher.instance.onError = savedPlatform;
    });

    test('chains the previous handlers and reports crashes', () async {
      final seenFlutter = <FlutterErrorDetails>[];
      final seenPlatform = <Object>[];
      void appFlutterHandler(FlutterErrorDetails d) => seenFlutter.add(d);
      bool appPlatformHandler(Object e, StackTrace s) {
        seenPlatform.add(e);
        return true;
      }

      FlutterError.onError = appFlutterHandler;
      ui.PlatformDispatcher.instance.onError = appPlatformHandler;

      final http = _FakeHttp();
      final svc = device.launch(http,
          options: const AnalyticsOptions(autoTrack: false, captureErrors: true));

      FlutterError.onError!(FlutterErrorDetails(
          exception: StateError('build failed'), library: 'widgets library'));
      final handled = ui.PlatformDispatcher.instance.onError!(
          ArgumentError('async boom'), StackTrace.current);
      await svc.flush();

      expect(seenFlutter, hasLength(1));
      expect(seenPlatform, hasLength(1));
      expect(handled, isTrue, reason: "the app's own handler result is kept");

      final crashes = http.events.where((e) => e['event'] == 'crash').toList();
      expect(crashes, hasLength(2));
      expect(crashes[0]['properties']['error_type'], 'StateError');
      expect(crashes[0]['properties']['source'], 'flutter_error');
      expect(crashes[1]['properties']['error_message'], contains('async boom'));
      expect(crashes[1]['properties']['source'], 'platform_dispatcher');

      await svc.dispose();
      expect(FlutterError.onError, appFlutterHandler);
      expect(ui.PlatformDispatcher.instance.onError, appPlatformHandler);
    });

    test('without a previous platform handler it reports "not handled"', () async {
      ui.PlatformDispatcher.instance.onError = null;
      final svc = device.launch(_FakeHttp(),
          options: const AnalyticsOptions(autoTrack: false, captureErrors: true));
      expect(ui.PlatformDispatcher.instance.onError!(Exception('x'), StackTrace.current), isFalse);
      await svc.dispose();
    });

    test('off by default', () async {
      final before = FlutterError.onError;
      device.launch(_FakeHttp());
      expect(FlutterError.onError, before);
    });
  });
}
