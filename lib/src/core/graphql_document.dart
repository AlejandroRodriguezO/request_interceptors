/// The kind of a GraphQL operation.
enum GraphQLOperationType {
  /// An operation that reads data.
  query,

  /// An operation that changes data.
  mutation,

  /// An operation that delivers events over time.
  subscription,
}

/// The header of an operation in a GraphQL document.
typedef GraphQLOperation = ({GraphQLOperationType type, String? name});

final _tokenPattern = RegExp(
  r'(?<ignored>[\s,\uFEFF]+|#[^\n\r]*)'
  r'|(?<string>"""(?:\\"""|(?!""")[^])*"""|"(?:\\.|[^"\\\n\r])*")'
  r'|(?<name>[A-Za-z_][A-Za-z0-9_]*)'
  r'|(?<other>[^])',
);

/// Returns the operations defined in [document], in order.
///
/// Reads only as much of the grammar as it takes to find where each definition
/// starts and ends. Returns `null` if [document] is not an executable GraphQL
/// document.
List<GraphQLOperation>? parseGraphQLOperations(String document) {
  final tokens = <String>[
    for (final match in _tokenPattern.allMatches(document))
      // Strings are kept as a placeholder, so that braces and keywords inside
      // them are not mistaken for syntax.
      if (match.namedGroup('string') != null)
        '""'
      else if (match.namedGroup('ignored') == null)
        match[0]!,
  ];

  final operations = <GraphQLOperation>[];
  var index = 0;

  /// Moves past the next selection set. Returns whether there was one.
  bool skipSelectionSet() {
    var parentheses = 0;
    var braces = 0;
    while (index < tokens.length) {
      switch (tokens[index++]) {
        case '(':
          parentheses++;
        case ')':
          if (--parentheses < 0) return false;
        // Braces inside parentheses belong to input objects.
        case '{' when parentheses == 0:
          braces++;
        case '}' when parentheses == 0:
          if (--braces < 0) return false;
          if (braces == 0) return true;
      }
    }
    return false;
  }

  while (index < tokens.length) {
    final keyword = tokens[index];
    if (keyword == '{') {
      operations.add((type: GraphQLOperationType.query, name: null));
    } else if (keyword == 'fragment') {
      index++;
    } else {
      final type = GraphQLOperationType.values.asNameMap()[keyword];
      if (type == null) return null;
      index++;
      final next = index < tokens.length ? tokens[index] : '';
      final isNamed = RegExp('^[A-Za-z_]').hasMatch(next);
      operations.add((type: type, name: isNamed ? next : null));
    }
    if (!skipSelectionSet()) return null;
  }
  return operations.isEmpty ? null : operations;
}
