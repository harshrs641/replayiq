// HTTP capture (Recording API v1.2 §3): method, full URL, status, duration,
// request/response headers and text bodies (truncated), sizes. Every value
// passes the always-masked rules (secret headers, card numbers, sensitive
// keys) before it is recorded.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../options.dart';
import '../privacy/redact.dart';
import 'navigation.dart' show AppEventSink;

/// Records one `network` event per HTTP request.
class HttpRecorder {
  HttpRecorder(
    this._sink, {
    required this.isOwnTraffic,
    Redactor? redactor,
    this.options = const NetworkOptions(),
    this.bodies = true,
  }) : redactor = redactor ?? Redactor();

  final AppEventSink _sink;

  /// ReplayIQ's own uploads, which are never recorded.
  final bool Function(Uri url) isOwnTraffic;
  final Redactor redactor;
  final NetworkOptions options;

  /// Capture request/response bodies.
  final bool bodies;

  bool capturingAll = false;
  HttpOverrides? _previous;

  /// Records every request made through dart:io's HttpClient: package:http,
  /// Dio, `Image.network` and most other HTTP libraries use it. Wraps any
  /// [HttpOverrides] already installed.
  void captureAll() {
    if (capturingAll) return;
    capturingAll = true;
    _previous = HttpOverrides.current;
    HttpOverrides.global = RecordingHttpOverrides(this, _previous);
  }

  /// Puts back the overrides that were installed before [captureAll].
  void release() {
    if (!capturingAll) return;
    capturingAll = false;
    HttpOverrides.global = _previous;
  }

  /// A package:http client that records its requests. With [captureAll]
  /// on, dart:io capture already sees them and this records nothing extra.
  http.Client client([http.Client? inner]) =>
      RecordingClient(inner ?? http.Client(), this);

  bool ignored(Uri url) {
    if (isOwnTraffic(url)) return true;
    final s = url.toString();
    for (final p in options.ignoreUrls) {
      if (p is String ? s.startsWith(p) : p.allMatches(s).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  /// Records one request (also `ReplayIQ.recordNetwork`). Bodies may be a
  /// `String` or bytes; binary bodies keep only their size.
  void record({
    required String method,
    required String url,
    int status = 0,
    int? duration,
    String? error,
    Map<String, String>? requestHeaders,
    Object? requestBody,
    int? requestSize,
    bool requestTruncated = false,
    Map<String, String>? responseHeaders,
    Object? responseBody,
    int? responseSize,
    bool responseTruncated = false,
    Map<String, num>? timing,
    String? protocol,
    bool? cached,
    String? initiator,
  }) {
    final uri = Uri.tryParse(url);
    if (uri != null && ignored(uri)) return;
    final rq = _side(
      requestHeaders,
      requestBody,
      requestSize,
      requestTruncated,
      response: false,
    );
    final rs = _side(
      responseHeaders,
      responseBody,
      responseSize,
      responseTruncated,
      response: true,
    );
    _sink('network', {
      'method': method.toUpperCase(),
      'url': redactor.url(url),
      'status': status,
      'duration': ?duration,
      if (error != null && error.isNotEmpty) 'error': redactor.cards(error),
      'protocol': ?protocol,
      'cached': ?cached,
      'initiator': ?initiator,
      'request': ?rq,
      'response': ?rs,
      if (timing != null && timing.isNotEmpty) 'timing': timing,
    });
  }

  Map<String, Object?>? _side(
    Map<String, String>? headers,
    Object? body,
    int? size,
    bool truncated, {
    required bool response,
  }) {
    if (headers == null && body == null && size == null) return null;
    final h = headers == null ? null : redactor.headers(headers);
    final type = h?['content-type'] ?? '';
    String? text;
    var cut = truncated;
    if (bodies && body != null && isTextual(type, body)) {
      final max = options.maxBodyBytes;
      if (body is String) {
        text = body;
        if (utf8.encode(body).length > max) {
          text = utf8.decode(
            utf8.encode(body).sublist(0, max),
            allowMalformed: true,
          );
          cut = true;
        }
      } else if (body is List<int>) {
        final bytes = body.length > max ? body.sublist(0, max) : body;
        if (body.length > max) cut = true;
        text = utf8.decode(bytes, allowMalformed: true);
      }
      if (text != null) text = redactor.body(text, type);
    }
    final bodyLength = body is String
        ? utf8.encode(body).length
        : body is List<int>
        ? body.length
        : null;
    return {
      'headers': ?h,
      'body': ?text,
      'size': ?(size ?? bodyLength),
      if (text != null || cut) 'truncated': cut,
      if (response && type.isNotEmpty) 'content_type': type.split(';').first,
    };
  }

  /// Text-like content only (spec §3): JSON, text/*, forms, XML, GraphQL.
  static bool isTextual(String contentType, Object body) {
    final t = contentType.toLowerCase();
    if (t.isEmpty) {
      // Unknown type: a String is text; bytes only if they decode cleanly.
      if (body is String) return true;
      if (body is List<int>) {
        try {
          utf8.decode(body.length > 512 ? body.sublist(0, 512) : body);
          return true;
        } catch (_) {
          return false;
        }
      }
      return false;
    }
    if (t.contains('multipart/')) return false;
    return t.startsWith('text/') ||
        t.contains('json') ||
        t.contains('x-www-form-urlencoded') ||
        t.contains('xml') ||
        t.contains('graphql') ||
        t.contains('javascript');
  }

  static Map<String, String> ioHeaders(HttpHeaders h) {
    final out = <String, String>{};
    h.forEach((name, values) => out[name.toLowerCase()] = values.join(', '));
    return out;
  }
}

/// Collects up to [max] bytes of a body while it streams past.
class _BodyTap {
  _BodyTap(this.max);
  final int max;
  final BytesBuilder _b = BytesBuilder(copy: true);
  int size = 0;

  void add(List<int> chunk) {
    size += chunk.length;
    final room = max - _b.length;
    if (room <= 0) return;
    _b.add(chunk.length <= room ? chunk : chunk.sublist(0, room));
  }

  Uint8List get bytes => _b.toBytes();
  bool get truncated => size > max;
}

// ── package:http ──

class RecordingClient extends http.BaseClient {
  RecordingClient(this._inner, this._rec);
  final http.Client _inner;
  final HttpRecorder _rec;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // captureAll records it already, at the dart:io level.
    if (_rec.capturingAll || _rec.ignored(request.url)) {
      return _inner.send(request);
    }
    final watch = Stopwatch()..start();
    final reqBody = request is http.Request ? request.bodyBytes : null;
    void done({
      int status = 0,
      String? error,
      Map<String, String>? headers,
      _BodyTap? tap,
      int? contentLength,
    }) {
      _rec.record(
        method: request.method,
        url: request.url.toString(),
        status: status,
        duration: watch.elapsedMilliseconds,
        error: error,
        requestHeaders: request.headers,
        requestBody: reqBody,
        requestSize: reqBody?.length ?? request.contentLength,
        responseHeaders: headers,
        responseBody: tap?.bytes,
        responseSize: tap?.size ?? contentLength,
        responseTruncated: tap?.truncated ?? false,
        protocol: 'http/1.1',
        initiator: 'package:http',
      );
    }

    final http.StreamedResponse res;
    try {
      res = await _inner.send(request);
    } catch (e) {
      done(error: '$e');
      rethrow;
    }
    final tap = _BodyTap(_rec.bodies ? _rec.options.maxBodyBytes : 0);
    var finished = false;
    void finish([Object? error]) {
      if (finished) return;
      finished = true;
      done(
        status: res.statusCode,
        error: error?.toString(),
        headers: res.headers,
        tap: tap,
        contentLength: res.contentLength,
      );
    }

    final stream = res.stream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          tap.add(chunk);
          sink.add(chunk);
        },
        handleError: (e, st, sink) {
          finish(e);
          sink.addError(e, st);
        },
        handleDone: (sink) {
          finish();
          sink.close();
        },
      ),
    );
    return http.StreamedResponse(
      http.ByteStream(stream),
      res.statusCode,
      contentLength: res.contentLength,
      request: res.request,
      headers: res.headers,
      isRedirect: res.isRedirect,
      persistentConnection: res.persistentConnection,
      reasonPhrase: res.reasonPhrase,
    );
  }

  @override
  void close() => _inner.close();
}

// ── dart:io ──

class RecordingHttpOverrides extends HttpOverrides {
  RecordingHttpOverrides(this._rec, this._previous);
  final HttpRecorder _rec;
  final HttpOverrides? _previous;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _RecordingHttpClient(
    _previous?.createHttpClient(context) ?? super.createHttpClient(context),
    _rec,
  );

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      _previous?.findProxyFromEnvironment(url, environment) ??
      super.findProxyFromEnvironment(url, environment);
}

/// One request in flight: its body is tapped as the app writes it and the
/// response body as the app reads it; the event goes out when the response
/// has been read (or cancelled, or failed).
class _Exchange {
  _Exchange(this.rec, this.method, this.url)
    : reqTap = _BodyTap(rec.bodies ? rec.options.maxBodyBytes : 0),
      resTap = _BodyTap(rec.bodies ? rec.options.maxBodyBytes : 0);

  final HttpRecorder rec;
  final String method;
  final Uri url;
  final Stopwatch watch = Stopwatch()..start();
  final _BodyTap reqTap;
  final _BodyTap resTap;
  Map<String, String>? reqHeaders;
  HttpClientResponse? response;
  Timer? _unread;
  bool _done = false;

  void finish({Object? error}) {
    if (_done) return;
    _done = true;
    _unread?.cancel();
    final res = response;
    rec.record(
      method: method,
      url: url.toString(),
      status: res?.statusCode ?? 0,
      duration: watch.elapsedMilliseconds,
      error: error?.toString(),
      requestHeaders: reqHeaders,
      requestBody: reqTap.size > 0 ? reqTap.bytes : null,
      requestSize: reqTap.size,
      requestTruncated: reqTap.truncated,
      responseHeaders: res == null ? null : HttpRecorder.ioHeaders(res.headers),
      responseBody: resTap.size > 0 ? resTap.bytes : null,
      responseSize: resTap.size > 0
          ? resTap.size
          : (res != null && res.contentLength >= 0 ? res.contentLength : null),
      responseTruncated: resTap.truncated,
      protocol: 'http/1.1', // dart:io speaks HTTP/1.1 only
      initiator: 'dart:io',
    );
  }

  /// A response nobody reads (rare): record it with what is known.
  void armUnreadTimeout() {
    _unread = Timer(const Duration(seconds: 30), finish);
  }
}

class _RecordingHttpClient implements HttpClient {
  _RecordingHttpClient(this._inner, this._rec);
  final HttpClient _inner;
  final HttpRecorder _rec;

  Future<HttpClientRequest> _track(
    String method,
    Uri url,
    Future<HttpClientRequest> opening,
  ) async {
    if (_rec.ignored(url)) return opening;
    final ex = _Exchange(_rec, method, url);
    final HttpClientRequest req;
    try {
      req = await opening;
    } catch (e) {
      ex.finish(error: e); // e.g. DNS, refused
      rethrow;
    }
    return _RecordingRequest(req, ex);
  }

  Uri _uri(String host, int port, String path) =>
      Uri(scheme: 'http', host: host, port: port, path: path);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _track(method, url, _inner.openUrl(method, url));
  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) => _track(
    method,
    _uri(host, port, path),
    _inner.open(method, host, port, path),
  );
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('PATCH', url);
  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('HEAD', url);
  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('GET', host, port, path);
  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      open('POST', host, port, path);
  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      open('PUT', host, port, path);
  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      open('DELETE', host, port, path);
  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      open('PATCH', host, port, path);
  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      open('HEAD', host, port, path);

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration v) => _inner.idleTimeout = v;
  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) => _inner.connectionTimeout = v;
  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) => _inner.maxConnectionsPerHost = v;
  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool v) => _inner.autoUncompress = v;
  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? v) => _inner.userAgent = v;

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) => _inner.authenticate = f;
  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addCredentials(url, realm, credentials);
  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    f,
  ) => _inner.connectionFactory = f;
  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;
  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) => _inner.authenticateProxy = f;
  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addProxyCredentials(host, port, realm, credentials);
  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => _inner.badCertificateCallback = callback;
  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;
  @override
  void close({bool force = false}) => _inner.close(force: force);
}

class _RecordingRequest implements HttpClientRequest {
  _RecordingRequest(this._inner, this._ex);
  final HttpClientRequest _inner;
  final _Exchange _ex;
  Future<HttpClientResponse>? _response;

  Future<HttpClientResponse> _wrap(Future<HttpClientResponse> f) =>
      _response ??= f.then(
        (res) {
          _ex.response = res;
          _ex.armUnreadTimeout();
          return _RecordingResponse(res, _ex);
        },
        onError: (Object e, StackTrace st) {
          _ex.finish(error: e);
          return Future<HttpClientResponse>.error(e, st);
        },
      );

  @override
  Future<HttpClientResponse> close() {
    _ex.reqHeaders = HttpRecorder.ioHeaders(_inner.headers);
    return _wrap(_inner.close());
  }

  @override
  Future<HttpClientResponse> get done => _wrap(_inner.done);

  void _tap(List<int> data) => _ex.reqTap.add(data);

  @override
  void add(List<int> data) {
    _tap(data);
    _inner.add(data);
  }

  @override
  Future addStream(Stream<List<int>> stream) => _inner.addStream(
    stream.map((chunk) {
      _tap(chunk);
      return chunk;
    }),
  );

  @override
  void write(Object? object) {
    final s = '$object';
    _tap(encoding.encode(s));
    _inner.write(s);
  }

  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future flush() => _inner.flush();

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    _ex.finish(error: exception ?? 'aborted');
    _inner.abort(exception, stackTrace);
  }

  @override
  bool get bufferOutput => _inner.bufferOutput;
  @override
  set bufferOutput(bool v) => _inner.bufferOutput = v;
  @override
  int get contentLength => _inner.contentLength;
  @override
  set contentLength(int v) => _inner.contentLength = v;
  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding v) => _inner.encoding = v;
  @override
  bool get followRedirects => _inner.followRedirects;
  @override
  set followRedirects(bool v) => _inner.followRedirects = v;
  @override
  int get maxRedirects => _inner.maxRedirects;
  @override
  set maxRedirects(int v) => _inner.maxRedirects = v;
  @override
  bool get persistentConnection => _inner.persistentConnection;
  @override
  set persistentConnection(bool v) => _inner.persistentConnection = v;
  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;
  @override
  List<Cookie> get cookies => _inner.cookies;
  @override
  HttpHeaders get headers => _inner.headers;
  @override
  String get method => _inner.method;
  @override
  Uri get uri => _inner.uri;
}

class _RecordingResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _RecordingResponse(this._inner, this._ex);
  final HttpClientResponse _inner;
  final _Exchange _ex;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    _ex._unread?.cancel();
    final sub = _inner.listen(
      (chunk) {
        _ex.resTap.add(chunk);
        onData?.call(chunk);
      },
      onError: (Object e, StackTrace st) {
        _ex.finish(error: e);
        if (onError is void Function(Object, StackTrace)) {
          onError(e, st);
        } else if (onError is void Function(Object)) {
          onError(e);
        }
      },
      onDone: () {
        _ex.finish();
        onDone?.call();
      },
      cancelOnError: cancelOnError,
    );
    return _Sub(sub, _ex);
  }

  @override
  X509Certificate? get certificate => _inner.certificate;
  @override
  HttpClientResponseCompressionState get compressionState =>
      _inner.compressionState;
  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;
  @override
  int get contentLength => _inner.contentLength;
  @override
  List<Cookie> get cookies => _inner.cookies;
  @override
  Future<Socket> detachSocket() => _inner.detachSocket();
  @override
  HttpHeaders get headers => _inner.headers;
  @override
  bool get isRedirect => _inner.isRedirect;
  @override
  bool get persistentConnection => _inner.persistentConnection;
  @override
  String get reasonPhrase => _inner.reasonPhrase;
  @override
  Future<HttpClientResponse> redirect([
    String? method,
    Uri? url,
    bool? followLoops,
  ]) => _inner.redirect(method, url, followLoops);
  @override
  List<RedirectInfo> get redirects => _inner.redirects;
  @override
  int get statusCode => _inner.statusCode;
}

/// Records the exchange when the app stops reading early.
class _Sub implements StreamSubscription<List<int>> {
  _Sub(this._inner, this._ex);
  final StreamSubscription<List<int>> _inner;
  final _Exchange _ex;

  @override
  Future<void> cancel() {
    _ex.finish();
    return _inner.cancel();
  }

  @override
  Future<E> asFuture<E>([E? futureValue]) {
    // Not delegated: the inner asFuture would replace the handlers that
    // record the exchange.
    final done = Completer<E>();
    onError((Object e, StackTrace st) {
      if (!done.isCompleted) done.completeError(e, st);
    });
    onDone(() {
      if (!done.isCompleted) done.complete(futureValue as E);
    });
    return done.future;
  }
  @override
  bool get isPaused => _inner.isPaused;
  @override
  void onData(void Function(List<int> data)? handleData) =>
      _inner.onData((chunk) {
        _ex.resTap.add(chunk);
        handleData?.call(chunk);
      });
  @override
  void onDone(void Function()? handleDone) => _inner.onDone(() {
    _ex.finish();
    handleDone?.call();
  });
  @override
  void onError(Function? handleError) =>
      _inner.onError((Object e, StackTrace st) {
        _ex.finish(error: e);
        if (handleError is void Function(Object, StackTrace)) {
          handleError(e, st);
        } else if (handleError is void Function(Object)) {
          handleError(e);
        }
      });
  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);
  @override
  void resume() => _inner.resume();
}
