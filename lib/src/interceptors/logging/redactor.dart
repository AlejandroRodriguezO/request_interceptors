import 'dart:convert';
import 'dart:typed_data';

/// Removes secrets from requests and responses before they are logged.
///
/// Names are compared without regard to case, and body and query names also
/// without regard to separators: `accessToken` matches `access_token`.
///
/// Only whole values are recognized. A secret inside free text, such as an
/// argument written directly into a GraphQL document, is not removed. Pass such
/// arguments as GraphQL variables instead.
final class Redactor {
  /// Creates a redactor that hides the values with the given names.
  ///
  /// The [headers] are names of HTTP headers.
  ///
  /// The [fields] are names of query parameters, form fields, and members of
  /// JSON objects at any depth.
  ///
  /// Each argument replaces the default. To extend it, include the default:
  ///
  /// ```dart
  /// const Redactor(fields: {...Redactor.defaultFields, 'national_id'})
  /// ```
  const Redactor({
    this.headers = defaultHeaders,
    this.fields = defaultFields,
    this.allowTextBodies = false,
  });

  /// The text that replaces a secret.
  static const String mask = 'REDACTED';

  /// The headers that are hidden by default.
  static const Set<String> defaultHeaders = {
    'authorization',
    'cookie',
    'proxy-authorization',
    'set-cookie',
    'x-api-key',
    'x-auth-token',
    'x-csrf-token',
    'x-hasura-admin-secret',
  };

  /// The query parameters and body fields that are hidden by default.
  static const Set<String> defaultFields = {
    'access_token',
    'api_key',
    'card_number',
    'client_secret',
    'credit_card',
    'cvc',
    'cvv',
    'id_token',
    'new_password',
    'old_password',
    'otp',
    'passwd',
    'password',
    'pin',
    'private_key',
    'pwd',
    'refresh_token',
    'secret',
    'token',
  };

  /// The names of the headers to hide.
  final Set<String> headers;

  /// The names of the query parameters and body fields to hide.
  final Set<String> fields;

  /// Includes free-text bodies, whose contents cannot be reliably redacted.
  final bool allowTextBodies;

  static String _normalize(String name) =>
      name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');

  bool _isSecretField(String name) {
    final normalized = _normalize(name);
    return fields.any((field) => _normalize(field) == normalized);
  }

  /// Returns the [value] of the header called [name], or [mask] if it is
  /// secret.
  String header(String name, String value) {
    final lowerCase = name.toLowerCase();
    return headers.any((header) => header.toLowerCase() == lowerCase)
        ? mask
        : value;
  }

  /// Returns [url] as text, without the secrets in its query and without user
  /// information.
  String url(Uri url) {
    final address = url.removeFragment();
    final visible =
        address.userInfo.isEmpty ? address : address.replace(userInfo: mask);
    return visible.hasQuery
        ? visible.replace(query: _form(visible.query)).toString()
        : visible.toString();
  }

  /// Returns [bytes] as text, without the secrets that it contains.
  ///
  /// The [contentType] determines how the body is read. JSON and form data
  /// are redacted. Other bodies are described by size unless [allowTextBodies]
  /// is enabled for free text.
  String body(Uint8List bytes, String? contentType) {
    if (bytes.isEmpty) return '';
    final type = contentType?.toLowerCase() ?? '';
    try {
      if (type.contains('json')) {
        return jsonEncode(_json(jsonDecode(utf8.decode(bytes))));
      }
      if (type.startsWith('application/x-www-form-urlencoded')) {
        return _form(utf8.decode(bytes));
      }
      if (allowTextBodies && type.startsWith('text/')) {
        return utf8.decode(bytes);
      }
    } on FormatException {
      // Malformed content cannot be searched for secrets, so do not show it.
    }
    return '<${bytes.length} bytes>';
  }

  Object? _json(Object? value) => switch (value) {
        final Map<String, Object?> map => {
            for (final MapEntry(:key, :value) in map.entries)
              key: _isSecretField(key) ? mask : _json(value),
          },
        final List<Object?> list => [for (final item in list) _json(item)],
        _ => value,
      };

  /// Replaces secrets in text of the form `a=1&b=2`.
  String _form(String form) => form.split('&').map((pair) {
        final separator = pair.indexOf('=');
        if (separator < 0) return pair;
        final name = pair.substring(0, separator);
        String decoded;
        try {
          decoded = Uri.decodeQueryComponent(name);
        } on ArgumentError {
          decoded = name;
        } on FormatException {
          decoded = name;
        }
        return _isSecretField(decoded) ? '$name=$mask' : pair;
      }).join('&');
}
