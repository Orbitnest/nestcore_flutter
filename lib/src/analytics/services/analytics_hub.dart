import 'package:flutter/foundation.dart';

import '../../client/http_client.dart';
import '../analytics_options.dart';
import 'analytics_service.dart';

/// Makes a service for a project the first time a client of it asks.
typedef AnalyticsServiceFactory = AnalyticsService Function(
  NestCoreHttpClient httpClient,
  String baseUrl,
  AnalyticsOptions options,
);

/// One [AnalyticsService] per project per process.
///
/// Apps often create several `NestCoreClient`s for the same project (a getter
/// that creates one on every access, a new client after sign-in). They all
/// share one analytics queue, session, lifecycle observer and install flow,
/// so `app_open` / `session_start` are sent once and `first_open` can't race.
///
/// - The first client with `autoTrack: true` turns automatic tracking on;
///   clients with `autoTrack: false` don't turn it off.
/// - Tracking stops only when the last client of the project is disposed.
///   Until then, a disposed client's HTTP client is replaced by a live one.
class AnalyticsHub {
  AnalyticsHub._();

  static final Map<String, _HubEntry> _entries = {};

  static String _key(String baseUrl, String projectSlug) => '$baseUrl|$projectSlug';

  /// The project's shared service, created and started on first use.
  static AnalyticsService acquire({
    required String baseUrl,
    required String projectSlug,
    required Object owner,
    required NestCoreHttpClient httpClient,
    AnalyticsOptions options = const AnalyticsOptions(),
    AnalyticsServiceFactory? create,
  }) {
    final key = _key(baseUrl, projectSlug);
    final existing = _entries[key];
    if (existing != null && !existing.service.isDisposed) {
      existing.owners[owner] = httpClient;
      existing.service.adopt(options);
      return existing.service;
    }
    final service = (create ?? _defaultFactory)(httpClient, baseUrl, options);
    _entries[key] = _HubEntry(service)..owners[owner] = httpClient;
    service.start();
    return service;
  }

  /// [owner] no longer uses the project's service. The last owner disposes
  /// it (flushing what is queued); the future completes when that is done.
  static Future<void> release({
    required String baseUrl,
    required String projectSlug,
    required Object owner,
  }) {
    final key = _key(baseUrl, projectSlug);
    final entry = _entries[key];
    if (entry == null) return Future.value();
    final http = entry.owners.remove(owner);
    if (http == null) return Future.value();
    if (entry.owners.isEmpty) {
      _entries.remove(key);
      return entry.service.dispose();
    }
    // Sends go through the newest live client from now on. A batch already
    // in flight on the old one finishes (its Dio closes gracefully) or is
    // retried.
    if (identical(entry.service.httpClient, http)) {
      entry.service.httpClient = entry.owners.values.last;
    }
    return Future.value();
  }

  /// Number of projects with a live shared service.
  @visibleForTesting
  static int get liveProjects => _entries.length;

  /// Forgets every shared service without disposing it (tests only).
  @visibleForTesting
  static void resetForTesting() => _entries.clear();

  static AnalyticsService _defaultFactory(
    NestCoreHttpClient httpClient,
    String baseUrl,
    AnalyticsOptions options,
  ) =>
      AnalyticsService(httpClient: httpClient, baseUrl: baseUrl, options: options);
}

class _HubEntry {
  final AnalyticsService service;

  /// Owners in the order they joined, with the HTTP client each brought.
  final Map<Object, NestCoreHttpClient> owners = {};

  _HubEntry(this.service);
}
