/// Connects the interceptors of this package to GraphQL clients that are based
/// on links, such as `graphql_flutter` and `ferry`.
///
/// Add an [InterceptorLink] before the link that sends requests.
library;

import 'src/connectors/interceptor_link.dart';

export 'request_interceptors.dart';
export 'src/connectors/interceptor_link.dart';
export 'src/connectors/link_http_client.dart' show InterceptorLinkHttpClient;
