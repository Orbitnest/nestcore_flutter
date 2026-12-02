import 'package:flutter/widgets.dart';

import 'nestcore_analytics.dart';

/// Returns the screen name to report for [route], or `null` to skip it.
typedef ScreenNameExtractor = String? Function(Route<dynamic> route);

/// Sends a `screen_view` (with `screen_name`) whenever the visible page
/// changes: on push, on pop (the page underneath is visible again) and on
/// replace.
///
/// ```dart
/// MaterialApp(
///   navigatorObservers: [NestCoreNavigatorObserver(nestcore.analytics)],
///   routes: {...},
/// );
/// ```
///
/// The name comes from `route.settings.name`; unnamed routes are skipped
/// unless you pass a [nameExtractor]. Only [PageRoute]s are reported by
/// default (not dialogs or bottom sheets); change that with [routeFilter].
/// It is also a [RouteObserver], so widgets can still subscribe as
/// [RouteAware].
class NestCoreNavigatorObserver extends RouteObserver<ModalRoute<dynamic>> {
  NestCoreNavigatorObserver(
    this.analytics, {
    this.nameExtractor,
    this.routeFilter = defaultRouteFilter,
  });

  final NestCoreAnalytics analytics;

  /// Custom screen name for a route (e.g. for routes built without a name).
  /// Return `null` to skip the route.
  final ScreenNameExtractor? nameExtractor;

  /// Which routes count as screens. Default: [PageRoute]s only.
  final bool Function(Route<dynamic> route) routeFilter;

  static bool defaultRouteFilter(Route<dynamic> route) => route is PageRoute;

  bool _passes(Route<dynamic> route) {
    try {
      return routeFilter(route);
    } catch (_) {
      return false;
    }
  }

  void _report(Route<dynamic>? route) {
    if (route == null) return;
    try {
      if (!routeFilter(route)) return;
      final extractor = nameExtractor;
      final name = extractor != null ? extractor(route) : route.settings.name;
      if (name == null || name.isEmpty) return;
      analytics.screen(name);
    } catch (_) {
      // Analytics must never break navigation.
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _report(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    // Closing a dialog or sheet doesn't change the screen.
    if (_passes(route)) _report(previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    _report(newRoute);
  }
}
