// The analytics anonymous_id must survive app restarts: the server counts
// anonymous people by it (DAU/MAU, retention, funnels), so a fresh id per
// launch would count every launch as a new person.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nestcore_flutter/src/analytics/services/analytics_service.dart';
import 'package:nestcore_flutter/src/client/http_client.dart';

class _FakeHttp implements NestCoreHttpClient {
  final posts = <dynamic>[];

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
    posts.add(data);
    return Response<T>(requestOptions: RequestOptions(path: path));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// In-memory stand-in for the keychain, shared across "launches".
class _MemoryStore implements AnonymousIdStore {
  String? value;
  bool fail = false;
  int writes = 0;

  @override
  Future<String?> read() async {
    if (fail) throw Exception('keychain locked');
    return value;
  }

  @override
  Future<void> write(String id) async {
    if (fail) throw Exception('keychain locked');
    writes++;
    value = id;
  }
}

List<String> _sentAnonIds(_FakeHttp http) => [
      for (final batch in http.posts)
        for (final e in (batch as Map)['events'] as List)
          (e as Map)['anonymous_id'] as String,
    ];

void main() {
  test('first launch persists the id; the next launch reuses it', () async {
    final store = _MemoryStore();

    final http1 = _FakeHttp();
    final launch1 = AnalyticsService(httpClient: http1, baseUrl: '', idStore: store);
    launch1.track('app_open');
    await launch1.flush();

    final http2 = _FakeHttp();
    final launch2 = AnalyticsService(httpClient: http2, baseUrl: '', idStore: store);
    launch2.track('app_open');
    await launch2.flush();

    expect(store.writes, 1);
    expect(_sentAnonIds(http1).single, store.value);
    expect(_sentAnonIds(http2).single, store.value);
    expect(launch2.anonymousId, store.value);
    // Sessions are still per launch.
    expect(launch1.sessionId, isNot(launch2.sessionId));
  });

  test('events queued before the stored id loads are sent with the stored id', () async {
    final store = _MemoryStore()..value = 'device-from-last-launch';
    final http = _FakeHttp();
    final svc = AnalyticsService(httpClient: http, baseUrl: '', idStore: store);
    svc.track('early_event'); // enqueued synchronously, before read() resolves
    await svc.flush();
    expect(_sentAnonIds(http), ['device-from-last-launch']);
  });

  test('storage failure falls back to an in-memory id and still sends', () async {
    final store = _MemoryStore()..fail = true;
    final http = _FakeHttp();
    final svc = AnalyticsService(httpClient: http, baseUrl: '', idStore: store);
    svc.track('e');
    await svc.flush();
    expect(_sentAnonIds(http).single, svc.anonymousId);
    expect(svc.anonymousId, isNotEmpty);
  });
}
