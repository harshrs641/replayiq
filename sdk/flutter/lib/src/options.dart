/// What leaves the device (Recording API v1.2 §4).
enum DataMode {
  /// Default. Nothing sensitive leaves the device: inputs empty, masked
  /// views as blocks, screenshots painted over; console and network with
  /// the always-masked rules. The server keeps one, masked, copy.
  masked,

  /// The SDK sends what it sees, except the always-masked list (password
  /// fields, secret headers, card numbers, sensitive keys), and marks what
  /// masked mode would hide. The server keeps a raw and a masked copy. Use
  /// only where your data policy allows it.
  raw,
}

/// Which streams are recorded (Recording API v1.2 §1).
class CaptureOptions {
  const CaptureOptions({
    this.replay = true,
    this.console = true,
    this.network = true,
    this.networkBodies = true,
  });

  /// The screen (Native DOM or screenshots), touches and gestures.
  final bool replay;

  /// `print`, `debugPrint` and the app's errors-as-logs (explicit
  /// `ReplayIQ.log` calls are always recorded).
  final bool console;

  /// Every dart:io HTTP request (explicit `recordNetwork` is always
  /// recorded).
  final bool network;

  /// Request and response bodies (text content only, truncated).
  final bool networkBodies;
}

/// Network capture settings (Recording API v1.2 §1).
class NetworkOptions {
  const NetworkOptions({
    this.maxBodyBytes = 65536,
    this.ignoreUrls = const [],
    this.redactHeaders = const [],
    this.maskBodyKeys = const [],
  });

  /// Body bytes kept per request and per response; the rest is cut and
  /// `truncated: true` is set.
  final int maxBodyBytes;

  /// URLs never recorded: a `String` is a prefix, a `RegExp` a pattern.
  /// ReplayIQ's own ingest routes are always ignored.
  final List<Pattern> ignoreUrls;

  /// Header names whose values are sent as `[redacted]`, besides
  /// `authorization`, `cookie`, `set-cookie`, `x-api-key` and the like.
  final List<String> redactHeaders;

  /// JSON / form / query keys whose values are sent as `[redacted]`,
  /// besides `password`, `token`, `cvv`, `card_number` and the like.
  final List<String> maskBodyKeys;
}
