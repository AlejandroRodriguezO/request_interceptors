import 'dart:convert';
import 'dart:typed_data';

import 'graphql_document.dart';
import 'intercepted_request.dart';
import 'intercepted_response.dart';
import 'request_semantics.dart';

// These functions tell REST and GraphQL apart, so that interceptors do not have
// to. GraphQL sends queries and mutations alike as POST requests, and reports
// most errors with status code 200, so the bodies have to be looked at.

const _safeMethods = {'GET', 'HEAD', 'OPTIONS', 'TRACE', 'QUERY'};
const _idempotentMethods = {'PUT', 'DELETE'};

/// Whether [request] contains GraphQL operations.
bool isGraphQL(InterceptedRequest request) => _payloadOf(request) != null;

/// Returns the name of the GraphQL operation in [request].
///
/// Returns `null` if it is not GraphQL, if the operation is anonymous, or if
/// there are several operations.
String? operationNameOf(InterceptedRequest request) =>
    _payloadOf(request)?.name;

/// Returns the effect that sending [request] has on the server.
RequestSemantics semanticsOf(InterceptedRequest request) {
  final operations = _payloadOf(request)?.operations;
  // A persisted operation sent without its document is of unknown type. Trust
  // the method in that case: a GET must not change data, but a POST may.
  if (operations != null && !operations.contains(null)) {
    return operations.every(
      (operation) => operation!.type == GraphQLOperationType.query,
    )
        ? RequestSemantics.safe
        : RequestSemantics.unsafe;
  }
  final method = request.method.toUpperCase();
  if (_safeMethods.contains(method)) return RequestSemantics.safe;
  if (_idempotentMethods.contains(method)) return RequestSemantics.idempotent;
  return RequestSemantics.unsafe;
}

/// Whether the server fulfilled [request] with [response], which must be
/// buffered.
bool isSuccess(InterceptedRequest request, InterceptedResponse response) {
  if (response.statusCode < 200 || response.statusCode >= 300) return false;
  if (!isGraphQL(request)) return true;
  // Anything else may be the page of a proxy or a captive portal, which must
  // not be mistaken for data.
  final results = _resultsOf(response);
  return results != null &&
      results.isNotEmpty &&
      results.every(
        (result) =>
            result['data'] is Map<Object?, Object?> &&
            (!result.containsKey('errors') ||
                result['errors'] == null ||
                (result['errors'] is List<Object?> &&
                    (result['errors']! as List<Object?>).isEmpty)),
      );
}

/// Whether the server rejected the credentials of [request], and sending it
/// again is safe.
///
/// That is the case if the status code of [response] is one of [statusCodes],
/// or if it contains a GraphQL error whose code is one of [errorCodes]. The
/// latter is recognized only if [response] is buffered.
bool isUnauthenticated(
  InterceptedRequest request,
  InterceptedResponse response, {
  required Set<int> statusCodes,
  required Set<String> errorCodes,
}) {
  if (statusCodes.contains(response.statusCode)) return true;
  if (!response.isBuffered || !isGraphQL(request)) return false;
  final results = _resultsOf(response);
  if (results == null) return false;
  final isRejected = _errorsOf(results).any(
    (error) => switch (error) {
      {'extensions': {'code': final String code}} => errorCodes.contains(code),
      _ => false,
    },
  );
  // Part of a mutation may have been executed before its credentials were
  // rejected. Repeat it only if there is no sign of that.
  return isRejected &&
      (request.semantics == RequestSemantics.safe || results.every(_hasNoData));
}

List<Map<Object?, Object?>>? _resultsOf(InterceptedResponse response) =>
    switch (_tryDecodeJson(response.bodyBytes!)) {
      final Map<Object?, Object?> result => [result],
      final List<Object?> batch
          when batch.every((result) => result is Map<Object?, Object?>) =>
        batch.cast(),
      _ => null,
    };

List<Object?> _errorsOf(List<Map<Object?, Object?>> results) => [
      for (final result in results)
        if (result['errors'] case final List<Object?> errors) ...errors,
    ];

bool _hasNoData(Map<Object?, Object?> result) => switch (result['data']) {
      null => true,
      final Map<Object?, Object?> data => data.values.every(
          (value) => value == null,
        ),
      _ => false,
    };

Object? _tryDecodeJson(Uint8List bytes) {
  try {
    return jsonDecode(utf8.decode(bytes));
  } on FormatException {
    return null;
  }
}

/// The payloads by request body. Bodies are shared between copies of a request,
/// so each is parsed only once.
final Expando<_GraphQLPayload> _parsedBodies = Expando();

_GraphQLPayload? _payloadOf(InterceptedRequest request) {
  switch (request.method.toUpperCase()) {
    case 'GET':
      final Map<String, String> parameters;
      try {
        parameters = request.url.queryParameters;
      } on FormatException {
        return null;
      }
      if (!parameters.containsKey('query') &&
          !parameters.containsKey('extensions')) {
        return null;
      }
      return _GraphQLPayload.tryParse({
        ...parameters,
        'extensions': _tryDecodeJson(
          utf8.encode(parameters['extensions'] ?? ''),
        ),
      });
    case 'POST':
      final body = request.bodyBytes;
      final contentType = request.header('content-type')?.toLowerCase();
      if (body == null ||
          body.isEmpty ||
          contentType == null ||
          !contentType.contains('json')) {
        return null;
      }
      final parsed = _parsedBodies[body] ??=
          _GraphQLPayload.tryParse(_tryDecodeJson(body)) ??
              _GraphQLPayload.none;
      return identical(parsed, _GraphQLPayload.none) ? null : parsed;
    default:
      return null;
  }
}

/// The operations that a GraphQL request asks the server to execute.
final class _GraphQLPayload {
  _GraphQLPayload(this.operations, this.name);

  /// Marks a body that is not GraphQL.
  static final none = _GraphQLPayload(const [], null);

  /// The operations to execute, with `null` for those of unknown type.
  final List<GraphQLOperation?> operations;

  /// The name of the operation, if there is exactly one and it has a name.
  final String? name;

  static _GraphQLPayload? tryParse(Object? json) {
    switch (json) {
      case final Map<Object?, Object?> single:
        return _tryParseSingle(single);
      case final List<Object?> batch when batch.isNotEmpty:
        final operations = <GraphQLOperation?>[];
        for (final item in batch) {
          if (item is! Map<Object?, Object?>) return null;
          final payload = _tryParseSingle(item);
          if (payload == null) return null;
          operations.addAll(payload.operations);
        }
        return _GraphQLPayload(operations, null);
      default:
        return null;
    }
  }

  static _GraphQLPayload? _tryParseSingle(Map<Object?, Object?> json) {
    final requestedName = switch (json['operationName']) {
      final String name when name.isNotEmpty => name,
      _ => null,
    };
    final document = json['query'];
    if (document is String && document.isNotEmpty) {
      final operations = parseGraphQLOperations(document);
      if (operations == null) return null;
      final candidates = requestedName == null
          ? operations
          : operations.where((operation) => operation.name == requestedName);
      // The server rejects an ambiguous request, so its type is irrelevant.
      final operation = candidates.length == 1 ? candidates.single : null;
      return _GraphQLPayload([operation], requestedName ?? operation?.name);
    }
    if (json['extensions'] case {'persistedQuery': _}) {
      return _GraphQLPayload([null], requestedName);
    }
    return null;
  }
}
