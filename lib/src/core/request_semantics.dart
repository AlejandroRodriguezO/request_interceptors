/// The effect that sending a request has on the server.
///
/// Interceptors use this, rather than the HTTP method, to decide what they may
/// do with a request. This is what lets a GraphQL query sent over `POST` be
/// cached and retried while a GraphQL mutation is not.
enum RequestSemantics {
  /// The request only reads data, so it can be repeated, shared, and cached.
  ///
  /// This applies to `GET`, `HEAD`, `OPTIONS`, `TRACE`, and `QUERY` requests,
  /// and to GraphQL queries.
  safe,

  /// The request changes data, but sending it twice has the same effect as
  /// sending it once.
  ///
  /// This applies to `PUT` and `DELETE` requests.
  idempotent,

  /// The request may change data every time it is sent.
  ///
  /// This applies to all other requests, including GraphQL mutations.
  unsafe,
}
