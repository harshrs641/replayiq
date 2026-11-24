import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:replayiq_flutter/replayiq_flutter.dart';
import 'package:replayiq_flutter/src/capture/mask_detector.dart';
import 'package:replayiq_flutter/src/capture/screen_capturer.dart';
import 'package:replayiq_flutter/src/nativedom/node.dart';
import 'package:replayiq_flutter/src/nativedom/walker.dart';
import 'package:replayiq_flutter/src/session/recorder.dart';
import 'package:replayiq_flutter/src/session/state_store.dart';
import 'package:replayiq_flutter/src/transport/outbox.dart';
import 'package:replayiq_flutter/src/transport/uploader.dart';

class _NoAssets implements AssetHashes {
  @override
  String? imageHash(ui.Image image, Size logicalSize) => 'h';
  @override
  String? islandHash(int nodeId) => null;
}

List<UiNode> _all(UiNode root) {
  final out = <UiNode>[];
  root.visit((n, _) => out.add(n));
  return out;
}

Widget _form() => MaterialApp(
  home: Scaffold(
    body: Column(
      children: [
        TextField(controller: TextEditingController(text: 'Jane Doe')),
        TextField(
          controller: TextEditingController(text: '4242 4242 4242 4242'),
        ),
        TextField(
          obscureText: true,
          controller: TextEditingController(text: 'hunter2'),
        ),
        const ReplayIQMask(child: Text('jane@example.com')),
        const Text('Order total'),
      ],
    ),
  ),
);

void main() {
  group('Native DOM', () {
    testWidgets('masked: no values, mask blocks', (tester) async {
      await tester.pumpWidget(_form());
      final root = UiWalker(
        assets: _NoAssets(),
      ).walk(tester.binding.renderViews.first.child!).root;
      final json = jsonEncode(root.toJson());
      expect(json, isNot(contains('Jane Doe')));
      expect(json, isNot(contains('jane@example.com')));
      expect(json, isNot(contains('hunter2')));
      expect(_all(root).where((n) => n.k == 'mask'), hasLength(1));
      expect(json, isNot(contains('"masked"')));
    });

    testWidgets('masked inputs: length, password filled, text style', (
      tester,
    ) async {
      await tester.pumpWidget(_form());
      final root = UiWalker(
        assets: _NoAssets(),
      ).walk(tester.binding.renderViews.first.child!).root;
      final inputs = _all(root).where((n) => n.k == 'input').toList();
      expect(inputs.map((n) => n.input!['len']), [8, 19, null]);
      // A password has content, but its length is never sent.
      expect(inputs.last.input!['filled'], isTrue);
      for (final i in inputs) {
        final tx = i.input!['tx'] as Map;
        expect(tx['size'], greaterThan(0));
        expect(tx['col'], isA<String>());
        expect(i.input!['pad'], [0.0, 0.0]);
      }
    });

    testWidgets('raw: in.v (never passwords, cards redacted), masked: true', (
      tester,
    ) async {
      await tester.pumpWidget(_form());
      final root = UiWalker(
        assets: _NoAssets(),
        raw: true,
        maskAllText: true,
      ).walk(tester.binding.renderViews.first.child!).root;
      final inputs = _all(root).where((n) => n.k == 'input').toList();
      expect(inputs.map((n) => n.input!['v']), [
        'Jane Doe',
        '[redacted]',
        null,
      ]);
      expect(inputs.last.input!['type'], 'password');
      expect(jsonEncode(root.toJson()), isNot(contains('hunter2')));

      // ReplayIQMask: sent with its content, flagged.
      final maskView = _all(root).firstWhere(
        (n) => n.masked && n.k == 'view',
      );
      expect(_all(maskView).any((n) => n.tx?['v'] == 'jane@example.com'), isTrue);
      expect(_all(root).where((n) => n.k == 'mask'), isEmpty);
      // maskAllText would hide plain text: sent, flagged.
      final total = _all(root).firstWhere((n) => n.tx?['v'] == 'Order total');
      expect(total.masked, isTrue);
      expect(total.own()['masked'], true);
    });
  });

  testWidgets('screenshots: raw paints only passwords and sends mask_rects', (
    tester,
  ) async {
    await tester.pumpWidget(_form());
    await tester.pumpAndSettle();
    final rgba = <bool, List<int>>{};
    Future<CaptureOutcome> shot(bool raw) async {
      final c = ScreenCapturer(
        detector: MaskDetector(),
        raw: raw,
        encode: (px, w, h, q) async {
          rgba[raw] = px;
          return px.sublist(0, 4);
        },
      );
      return (await tester.runAsync(c.capture))!;
    }

    final masked = (await shot(false)) as CaptureOk;
    final raw = (await shot(true)) as CaptureOk;
    expect(masked.frame.maskRects, isEmpty);
    // 3 inputs + the ReplayIQMask subtree.
    expect(masked.frame.maskCount, greaterThanOrEqualTo(4));
    expect(raw.frame.maskCount, 1); // the password field only
    expect(raw.frame.maskRects, hasLength(masked.frame.maskCount - 1));
    expect(raw.frame.maskRects.first, hasLength(4));
  });

  group('batches', () {
    Future<List<Map<String, Object?>>> run(String mode) async {
      final dir = await Directory.systemTemp.createTemp('riq_mode');
      final bodies = <Map<String, Object?>>[];
      final outbox = Outbox(Directory('${dir.path}/o'));
      await outbox.load();
      late Recorder rec;
      final up = Uploader(
        outbox: outbox,
        endpoint: Uri.parse('http://ingest.test'),
        key: 'k',
        sdk: 't',
        client: MockClient((r) async {
          bodies.add(
            (jsonDecode(utf8.decode(gzip.decode(r.bodyBytes))) as Map).cast(),
          );
          return http.Response('{}', 202);
        }),
        delay: (_) async {},
      );
      rec = Recorder(
        outbox: outbox,
        uploader: up,
        store: StateStore(null),
        device: const DeviceInfo(os: 'ios'),
        sdk: 't',
        flushInterval: const Duration(hours: 1),
        dataMode: mode,
      );
      await rec.start();
      rec.recordApp('click', {'selector': 'button'});
      await rec.flush();
      await up.drain();
      rec.dispose();
      return bodies;
    }

    test('masked: data_mode and device_masked on session and batch', () async {
      final b = await run('masked');
      expect(b.first['data_mode'], 'masked');
      expect(b.last['data_mode'], 'masked');
      expect(b.last['device_masked'], true);
    });

    test('raw: data_mode raw, no device_masked', () async {
      final b = await run('raw');
      expect(b.first['data_mode'], 'raw');
      expect(b.last['data_mode'], 'raw');
      expect(b.last.containsKey('device_masked'), isFalse);
    });
  });

  test('public options default to masked with every stream on', () {
    const c = CaptureOptions();
    const n = NetworkOptions();
    expect(DataMode.values.first, DataMode.masked);
    expect([c.replay, c.console, c.network, c.networkBodies], everyElement(true));
    expect(n.maxBodyBytes, 65536);
  });
}
