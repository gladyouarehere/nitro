/* Include the grammar's matching runtime header before its generated parser.
 * Multiple vendored grammars use the same include name but tree-sitter's
 * generated action macros are version-specific. */
#include "../../vendor/tree-sitter-clojure/src/tree_sitter/parser.h"
#include "../../vendor/tree-sitter-clojure/parser.c"
