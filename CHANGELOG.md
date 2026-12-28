## 0.1.1

- Document installation from pub.dev for Dart and Flutter apps.

## 0.1.0

- Add interceptors for Dio and GraphQL links. Includes authentication refresh,
  caching, deduplication, circuit breaking, retries, timeouts, and redacted logs.
- Provide memory and Hive cache stores, session scoping, and cache policies for
  REST and GraphQL. GraphQL POST queries can follow the app's cache policy even
  when the server sends `no-store`.
- Refresh credentials concurrently and replay safe requests after renewal.
  Applications can explicitly opt idempotent writes into authentication replay.
- Support timeout and listener cancellation with an abort-capable GraphQL HTTP
  client. Pass incremental operations and subscriptions to the downstream link.
- Include an example that runs Dio and GraphQL against a local server and
  reads persisted Hive responses offline.
