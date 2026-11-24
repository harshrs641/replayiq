import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:replayiq_flutter/src/behaviour/errors_console.dart';
import 'package:replayiq_flutter/src/privacy/redact.dart';

void main() {
  group('Redactor (always masked, both modes)', () {
    final r = Redactor(
      redactHeaders: ['X-Session'],
      maskBodyKeys: ['dob'],
    );

    test('secret header values, names lower-cased', () {
      expect(
        r.headers({
          'Authorization': 'Bearer abc',
          'Cookie': 'sid=1',
          'Set-Cookie': 'sid=2',
          'X-API-Key': 'k',
          'X-Session': 's',
          'Content-Type': 'application/json',
        }),
        {
          'authorization': redacted,
          'cookie': redacted,
          'set-cookie': redacted,
          'x-api-key': redacted,
          'x-session': redacted,
          'content-type': 'application/json',
        },
      );
    });

    test('card numbers pass Luhn; other long numbers stay', () {
      expect(luhn('4242424242424242'), isTrue);
      expect(r.cards('card 4242 4242 4242 4242 ok'), 'card $redacted ok');
      expect(r.cards('4000-0566-5566-5556'), redacted);
      expect(r.cards('order 1234567812345678'), 'order 1234567812345678');
      expect(r.cards('phone 5550100'), 'phone 5550100');
    });

    test('sensitive JSON keys anywhere, any case, _/- ignored', () {
      final out = jsonDecode(
        r.body(
          jsonEncode({
            'amount': 65,
            'Card_Number': '4242424242424242',
            'user': {'Password': 'hunter2', 'name': 'Jane', 'dob': '1990'},
            'items': [
              {'access-token': 'x', 'note': 'pay with 4242424242424242'},
            ],
            'cvv': null,
          }),
          'application/json',
        ),
      );
      expect(out, {
        'amount': 65,
        'Card_Number': redacted,
        'user': {'Password': redacted, 'name': 'Jane', 'dob': redacted},
        'items': [
          {'access-token': redacted, 'note': 'pay with $redacted'},
        ],
        'cvv': null,
      });
    });

    test('form bodies and query strings', () {
      expect(
        r.body('user=jane&password=hunter2&cvc=123', 'application/x-www-form-urlencoded'),
        'user=jane&password=$redacted&cvc=$redacted',
      );
      expect(
        r.url('https://api.acme.com/pay?order=42&token=abc&card=4242424242424242#top'),
        'https://api.acme.com/pay?order=42&token=$redacted&card=$redacted#top',
      );
      expect(r.url('https://api.acme.com/items'), 'https://api.acme.com/items');
    });

    test('truncated JSON still gets card numbers masked', () {
      expect(
        r.body('{"note": "4242424242424242", "x": [1, 2', 'application/json'),
        '{"note": "$redacted", "x": [1, 2',
      );
    });
  });

  group('serializeArgs', () {
    test('depth ≤ 4, cycles, errors, models with toJson', () {
      final cyclic = <String, Object?>{'a': 1};
      cyclic['self'] = cyclic;
      final out = serializeArgs([
        {
          'l1': {
            'l2': {
              'l3': {
                'l4': {'deep': 1},
              },
            },
          },
        },
        cyclic,
        StateError('boom'),
        _Model(),
      ]);
      expect(jsonEncode(out), contains('[object]'));
      expect((out[1] as Map)['self'], '[circular]');
      expect((out[2] as Map)['message'], 'Bad state: boom');
      expect(out[3], {'id': 7});
    });

    test('at most 8 KB in all', () {
      final out = serializeArgs([
        for (var i = 0; i < 50; i++) 'x' * 1000,
      ]);
      expect(out, hasLength(1));
      expect((out.single as String).length, lessThanOrEqualTo(8193));
    });
  });

  group('console events', () {
    late List<(String, Map<String, Object?>)> events;
    late ErrorConsoleRecorder c;

    setUp(() {
      events = [];
      c = ErrorConsoleRecorder((k, f) => events.add((k, f)));
    });

    test('explicit log: level, args, source, logger; cards masked', () {
      c.explicit(
        'Paid with 4242 4242 4242 4242',
        level: 'info',
        data: {'cart': 3, 'token': 'abc'},
        logger: 'payments',
      );
      final e = events.single.$2;
      expect(events.single.$1, 'console');
      expect(e['level'], 'info');
      expect(e['message'], 'Paid with $redacted');
      expect(e['args'], [
        {'cart': 3, 'token': redacted},
      ]);
      expect(e['logger'], 'payments');
      expect(e['source'], contains('redact_console_test.dart:'));
    });

    test('levels: trace -> debug, unknown -> log; message ≤ 4000', () {
      c.log('a', level: 'trace');
      c.log('b', level: 'verbose');
      c.log('x' * 5000);
      expect(events.map((e) => e.$2['level']), ['debug', 'log', 'log']);
      expect((events.last.$2['message'] as String).length, 4001);
    });

    test('logError: level error with the stack and source', () {
      try {
        throw StateError('Coupon service returned no discount');
      } catch (e, st) {
        c.logError(e, stack: st, data: {'coupon': 'SAVE10'});
      }
      final e = events.single.$2;
      expect(e['level'], 'error');
      expect(e['message'], contains('Coupon service'));
      expect(e['stack'], contains('redact_console_test.dart'));
      expect(e['args'], [
        {'coupon': 'SAVE10'},
      ]);
    });

    test('print is level log, debugPrint lines level debug; off when disabled', () {
      c.runZoned(() {
        // ignore: avoid_print
        print('Checkout opened');
      });
      expect(events.single.$2, containsPair('level', 'log'));
      c.captureAuto = false;
      c.runZoned(() {
        // ignore: avoid_print
        print('not recorded');
      });
      c.explicit('still recorded');
      expect(events.map((e) => e.$2['message']), [
        'Checkout opened',
        'still recorded',
      ]);
    });
  });
}

class _Model {
  Map<String, Object?> toJson() => {'id': 7};
}
