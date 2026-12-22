(function_declaration
  "function" @context
  name: (_) @name) @item

; `M.run = function() end`, `local run = function() end`
(assignment_statement
  (variable_list
    .
    name: (_) @name)
  (expression_list
    .
    value: (function_definition))) @item
