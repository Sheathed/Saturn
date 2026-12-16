import 'web_nav_history_stub.dart'
    if (dart.library.js_interop) 'web_nav_history_web.dart'
    as impl;

/// Per-tab navigation history stored in `sessionStorage` on Web so in-app
/// back navigation after a page refresh returns to the actual previous route
/// rather than guessing a parent route. No-op on native platforms.
class WebNavHistory {
  WebNavHistory._();

  static void record(String location) => impl.record(location);
  static String? peekPrevious(String currentLocation) =>
      impl.peekPrevious(currentLocation);
  static String? popPrevious(String currentLocation) =>
      impl.popPrevious(currentLocation);
}
