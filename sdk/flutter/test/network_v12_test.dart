import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:replayiq_flutter/replayiq_flutter.dart';
import 'package:replayiq_flutter/src/behaviour/http_capture.dart';
import 'package:replayiq_flutter/src/privacy/redact.dart';

// Plain tests: the widget-test binding replaces dart:io HTTP with a mock.
void main() {
  late HttpServer server;
  late Uri base;
  late List<Map<String, Object?>> events;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      switch (req.uri.path) {
        case '/pay':
          res
            ..statusCode = 502
            ..headers.contentType = ContentType.json
            ..headers.add('set-cookie', 'sid=secret')
            ..write(jsonEncode({'error': 'gateway timeout', 'echo': jsonDecode(body)}));
        case '/big':
          res
            ..headers.contentType = ContentType.text
            ..write('a' * 5000);
        case '/png':
          res
            ..headers.contentType = ContentType('image', 'png')
            ..add(List.filled(300, 0x89));
        default:
          res.write('ok');
      }
      await res.close();
    });
    base = Uri.parse('http://127.0.0.1:${server.port}');
    events = [];
  });

  tearDown(() => server.close(force: true));

  HttpRecorder recorder({NetworkOptions options = const NetworkOptions(), bool bodies = true}) =>
      HttpRecorder(
        (_, f) => events.add(f),
        isOwnTraffic: (u) => u.path.startsWith('/api/v1/'),
        options: options,
        bodies: bodies,
        redactor: Redactor(
          redactHeaders: options.redactHeaders,
          maskBodyKeys: options.maskBodyKeys,
        ),
      );

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

  test('dart:io: headers and bodies both ways, secrets redacted', () async {
    final rec = recorder()..captureAll();
    addTearDown(rec.release);
    final res = await http.post(
      base.replace(path: '/pay', query: 'order=42&token=abc'),
      headers: {'Authorization': 'Bearer abc', 'Content-Type': 'application/json'},
      body: jsonEncode({'amount': 65, 'card': '4242424242424242', 'cvv': '123'}),
    );
    expect(res.statusCode, 502);
    expect(jsonDecode(res.body)['error'], 'gateway timeout'); // app unaffected
    await settle();

    final e = events.single;
    expect(e['method'], 'POST');
    expect(e['url'], endsWith('/pay?order=42&token=[redacted]'));
    expect(e['status'], 502);
    expect(e['initiator'], 'dart:io');
    expect(e['protocol'], 'http/1.1');
    final rq = e['request']! as Map;
    expect((rq['headers'] as Map)['authorization'], '[redacted]');
    expect(jsonDecode(rq['body'] as String), {
      'amount': 65,
      'card': '[redacted]',
      'cvv': '[redacted]',
    });
    expect(rq['size'], greaterThan(0));
    expect(rq['truncated'], false);
    final rs = e['response']! as Map;
    expect((rs['headers'] as Map)['set-cookie'], '[redacted]');
    expect(rs['content_type'], 'application/json');
    expect(jsonDecode(rs['body'] as String)['error'], 'gateway timeout');
    expect(jsonEncode(e), isNot(contains('4242424242424242')));
  });

  test('bodies are cut at maxBodyBytes; binary bodies keep only size', () async {
    final rec = recorder(options: const NetworkOptions(maxBodyBytes: 100))
      ..captureAll();
    addTearDown(rec.release);
    await http.get(base.replace(path: '/big'));
    await http.get(base.replace(path: '/png'));
    await settle();
    final big = events[0]['response']! as Map;
    expect((big['body'] as String).length, 100);
    expect(big['truncated'], true);
    expect(big['size'], 5000);
    final png = events[1]['response']! as Map;
    expect(png.containsKey('body'), isFalse);
    expect(png['size'], 300);
  });

  test('ignoreUrls, own routes, and networkBodies off', () async {
    final rec = recorder(
      options: NetworkOptions(ignoreUrls: ['$base/health', RegExp(r'/metrics$')]),
      bodies: false,
    )..captureAll();
    addTearDown(rec.release);
    await http.get(base.replace(path: '/health'));
    await http.get(base.replace(path: '/x/metrics'));
    await http.post(base.replace(path: '/api/v1/events'));
    await http.post(base.replace(path: '/pay'), body: '{"a":1}');
    await settle();
    expect(events, hasLength(1));
    final e = events.single;
    expect((e['request']! as Map).containsKey('body'), isFalse);
    expect((e['response']! as Map).containsKey('body'), isFalse);
  });

  test('httpClient() records bodies itself when dart:io capture is off', () async {
    final rec = recorder();
    final client = rec.client();
    await client.post(
      base.replace(path: '/pay'),
      headers: {'content-type': 'application/json'},
      body: '{"password":"x"}',
    );
    client.close();
    await settle();
    final e = events.single;
    expect(e['initiator'], 'package:http');
    expect((e['request']! as Map)['body'], '{"password":"[redacted]"}');
    expect((e['response']! as Map)['body'], contains('gateway timeout'));
  });

  test('recordNetwork applies the same rules', () {
    recorder().record(
      method: 'post',
      url: 'https://api.acme.com/pay?api_key=k',
      status: 200,
      duration: 12,
      requestHeaders: {'X-Api-Key': 'k', 'Content-Type': 'application/json'},
      requestBody: '{"token":"t","amount":1}',
      responseBody: 'ok',
      timing: {'ttfb': 10},
      initiator: 'dio',
    );
    final e = events.single;
    expect(e['method'], 'POST');
    expect(e['url'], 'https://api.acme.com/pay?api_key=[redacted]');
    expect((e['request']! as Map)['headers'], {
      'x-api-key': '[redacted]',
      'content-type': 'application/json',
    });
    expect((e['request']! as Map)['body'], '{"token":"[redacted]","amount":1}');
    expect(e['timing'], {'ttfb': 10});
    expect(e['initiator'], 'dio');
  });
}
