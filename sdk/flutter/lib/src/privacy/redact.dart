// Always-masked data (Recording API v1.2 §4), applied on the device in both
// data modes: secret header values, card numbers (Luhn) and values of
// sensitive keys in JSON / form bodies and query strings. Ported from the
// web SDK (sdk/web/src/redact.js); the server applies the same rules again.
import 'dart:convert';

const String redacted = '[redacted]';

const Set<String> _secretHeaders = {
  'authorization',
  'proxy-authorization',
  'cookie',
  'set-cookie',
  'x-api-key',
  'x-auth-token',
  'x-csrf-token',
  'x-xsrf-token',
};

const Set<String> _sensitiveKeys = {
  'password', 'passwd', 'pwd', 'secret', 'clientsecret', 'token', //
  'accesstoken', 'refreshtoken', 'idtoken', 'authtoken', 'apikey',
  'privatekey', 'otp', 'pin', 'cvv', 'cvc', 'cvv2', 'cardnumber', 'pan',
  'securitycode', 'ssn',
};

final RegExp _keyNoise = RegExp(r'[_\-\s]');
final RegExp _cardLike = RegExp(r'\b\d(?:[ -]?\d){12,18}\b');
final RegExp _nonDigit = RegExp(r'\D');
final RegExp _formLike = RegExp(r'^[^\s{<]+=');

String _norm(String key) => key.toLowerCase().replaceAll(_keyNoise, '');

/// Applies the always-masked rules.
class Redactor {
  Redactor({
    Iterable<String> redactHeaders = const [],
    Iterable<String> maskBodyKeys = const [],
  }) : _headers = {
         ..._secretHeaders,
         for (final h in redactHeaders) h.toLowerCase(),
       },
       _keys = {..._sensitiveKeys, for (final k in maskBodyKeys) _norm(k)};

  final Set<String> _headers;
  final Set<String> _keys;

  bool isSensitiveKey(String key) => _keys.contains(_norm(key));

  /// Card numbers (13–19 digits, spaces/dashes allowed, passing Luhn).
  String cards(String s) {
    if (s.length < 13) return s;
    return s.replaceAllMapped(_cardLike, (m) {
      final d = m[0]!.replaceAll(_nonDigit, '');
      return d.length >= 13 && d.length <= 19 && luhn(d) ? redacted : m[0]!;
    });
  }

  /// A decoded JSON value with sensitive keys' values and card numbers
  /// redacted.
  Object? json(Object? v, [int depth = 0]) {
    if (depth > 20) return v;
    if (v is List) return [for (final x in v) json(x, depth + 1)];
    if (v is Map) {
      return {
        for (final e in v.entries)
          '${e.key}': isSensitiveKey('${e.key}') && e.value != null
              ? redacted
              : json(e.value, depth + 1),
      };
    }
    return v is String ? cards(v) : v;
  }

  /// A query string / form body (`a=1&b=2`).
  String params(String qs) {
    if (qs.isEmpty) return qs;
    final parts = qs.split('&').map((pair) {
      final i = pair.indexOf('=');
      if (i < 0) return cards(pair);
      final key = pair.substring(0, i);
      var name = key;
      try {
        name = Uri.decodeQueryComponent(key);
      } catch (_) {}
      if (isSensitiveKey(name)) return '$key=$redacted';
      return '$key=${cards(pair.substring(i + 1))}';
    });
    return parts.join('&');
  }

  String url(String u) {
    if (u.isEmpty) return u;
    final q = u.indexOf('?');
    if (q < 0) return cards(u);
    final hash = u.indexOf('#', q);
    final query = hash < 0 ? u.substring(q + 1) : u.substring(q + 1, hash);
    final fragment = hash < 0 ? '' : u.substring(hash);
    return cards('${u.substring(0, q + 1)}${params(query)}$fragment');
  }

  /// Lower-cased names; secret headers' values become `[redacted]`.
  Map<String, String> headers(Map<String, String> h) => {
    for (final e in h.entries)
      e.key.toLowerCase(): _headers.contains(e.key.toLowerCase())
          ? redacted
          : cards(e.value),
  };

  String body(String text, [String contentType = '']) {
    if (text.isEmpty) return text;
    final t = text.trim();
    if (t.startsWith('{') || t.startsWith('[')) {
      try {
        return jsonEncode(json(jsonDecode(t)));
      } catch (_) {
        // not JSON (or truncated): fall through
      }
    }
    if (contentType.contains('x-www-form-urlencoded') ||
        (_formLike.hasMatch(t) && !t.contains(' '))) {
      return params(t);
    }
    return cards(text);
  }
}

bool luhn(String digits) {
  var sum = 0;
  var dbl = false;
  for (var i = digits.length - 1; i >= 0; i--) {
    var n = digits.codeUnitAt(i) - 48;
    if (dbl) {
      n *= 2;
      if (n > 9) n -= 9;
    }
    sum += n;
    dbl = !dbl;
  }
  return sum % 10 == 0;
}

/// Console arguments as JSON values: depth ≤ 4, ≤ 8 KB in all.
List<Object?> serializeArgs(List<Object?> args) {
  final seen = Set<Object>.identity();
  Object? conv(Object? v, int depth) {
    if (v == null || v is num || v is bool) return v;
    if (v is String) return v.length > 2000 ? '${v.substring(0, 2000)}…' : v;
    if (v is Enum) return v.name;
    if (v is DateTime) return v.toIso8601String();
    if (v is Uri) return v.toString();
    if (v is Error || v is Exception) {
      final st = v is Error ? v.stackTrace?.toString() : null;
      return {
        'name': v.runtimeType.toString(),
        'message': '$v',
        if (st != null) 'stack': st.length > 2000 ? st.substring(0, 2000) : st,
      };
    }
    if (v is Map || v is Iterable) {
      if (seen.contains(v)) return '[circular]';
      if (depth >= 4) {
        return v is Map ? '[object]' : '[array ${(v as Iterable).length}]';
      }
      seen.add(v);
      if (v is Map) {
        return {
          for (final e in v.entries.take(50)) '${e.key}': conv(e.value, depth + 1),
        };
      }
      return [for (final x in (v as Iterable).take(50)) conv(x, depth + 1)];
    }
    // Objects with toJson (models) serialize like jsonEncode would.
    try {
      final j = (v as dynamic).toJson();
      return conv(j, depth);
    } catch (_) {
      final s = '$v';
      return s.length > 2000 ? '${s.substring(0, 2000)}…' : s;
    }
  }

  final out = [for (final a in args) conv(a, 0)];
  final s = jsonEncode(out);
  return s.length > 8192 ? ['${s.substring(0, 8192)}…'] : out;
}
