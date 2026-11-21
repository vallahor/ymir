# The Lua evaluator's linear IR

This note describes how `server/src/lua` turns each function of a parsed chunk into a flat list of
instructions before it runs, and how every observable output stays byte-exact with the tree walker
that it replaces: error texts, line numbers, `var_info` names, tracebacks, `debug.getinfo` lines,
`<close>` order, the codemode statement record and the resume of a kept run.

## Why

The tree walker evaluates a node by a recursive call per node, returns a `Flow` from each
statement, and resets the value stack after each statement. A linear IR removes the recursion
inside one function, turns `break`, `goto` and loops into jumps, and reads an unshared local from
its slot as a register operand. Host recursion stays one level per Lua call (coroutines run on
their own stacks, so that stays valid).

## Layout

One `Fn` per proto, in `Code.fns` (index: `ProtoId`):

- `insts`: `std.MultiArrayList(Inst)`. `Inst` is `{ tag: Tag, a: u32, b: u32, c: u32, src: NodeId }`.
  `tag` is a closed enum (one tag per operator, so the dispatch needs no second switch).
  `a`, `b` and `c` are registers, constant indexes, counts or jump targets, as the tag says.
- `consts`: `[]Value`, the number and string constants of the function, made once.
- `nregs`: the frame size. Registers `0 .. nslots` are the locals (the parser's `Var.slot`, never
  reused in one function); the temporaries follow them. The varargs follow the registers.
- `top_pcs` (main proto only): the first instruction of each top-level statement.

The IR is made when the chunk is made (`code_init`, `load`), so a kept template shares it
read-only with every run. A streamed main chunk appends the instructions of each batch.

## The source node of each instruction

Each instruction keeps `src`, the syntax node it comes from. Every error path reads the same node
that the tree walker read:

- The line of an error is `nodes.line[src]`: an index error takes the line of the index node, an
  arithmetic error the line of the binary node, a call error the line of the call node.
- `var_info` and `origin.type_errorf` take the operand node: `data.lhs` or `data.rhs` of `src`
  (for an index node: the table expression; for a binary node: the culprit's side). So
  `(local 'x')`, `(global 'x')`, `(field 'x')`, `(upvalue 'x')`, `(constant 'x')` and the notes of
  `origin.zig` do not change.
- A method call keeps `(method 'name')` from the method_call node's name.
- `debug_lib` names a frame from the call node in `Frame.site`: the call instruction sets
  `call_site = src`.

The error helpers (`index_value`, `binary_op`, `arith_meta`, `compare_meta`, `concat_meta`,
`unary_meta`, `call_error`, `env_get`, `set_index`) keep their node-id arguments; only their
callers change.

## Line state

`CallStack.line` is the line that `current_line`, a pushed frame, `debug.getinfo` and a library
error see. The walker sets it at three points; the IR sets it at the same points:

- `line` at the start of each statement of a non-main function (and `top` in the main chunk);
- the call instructions set it to the call node's line before the call;
- the generic-for call sets it to the loop's line before each call of the iterator.

Nothing else writes it, so a metamethod call inside an expression sees the same line as before.

## Main chunk and codemode

The main chunk's statement starts are `top i` instructions: they set `stmt_index`, `stmt_line`
and `cs.line`, then call `on_stmt`. `exec_chunk` starts at `top_pcs[resume_from]`. The frame's
first `nslots` registers are the chunk's locals, so `kept_slots` and `resume_slots` keep their
meaning.

A streamed batch is lowered when it runs: its instructions follow the earlier ones, so a run that
reaches the end of the instructions is the end of the batch. Main-block labels stay known across
batches, so a backward `goto` to an earlier batch resolves. The temporaries of batch k sit above
the locals that exist when it is lowered. A later local can share a register with an earlier
batch's temporary only when the earlier code runs again after a backward `goto`, and then that
local is out of scope and is declared again.

## Control flow and `<close>`

- `if`, `while`, `repeat`, the numeric and generic `for`, `and` and `or` are jumps. The ticks
  (the stop and memory checks) are at the same points: after each loop iteration and at each
  taken `goto`.
- A block that declares a `<close>` local, and each generic `for`, stores the length of the
  `tbc` list in a register at its start (`mark`). Its normal end, a `break` out of it, a `goto`
  out of it and a `return` close the values above that mark, innermost block first, each with
  `tbc_leave`'s rules. So the order of the `__close` calls and the error that a failing `__close`
  gives are the walker's.
- Each label stores its mark too: a backward `goto` closes the values declared after the label.
- An error closes nothing at the block: pcall, xpcall and the run's end close with the error
  object, as before.
- The parser rejects `break` outside a loop and a `goto` with no visible label, so the lowering
  has no error path for them.

## Value lists

A call's last argument, a `return` list and a table constructor's last item can give many values.
The call or `...` that gives them leaves them as the open list (`Eval.open`), and the next
instruction takes it: the arguments go to the value stack (`vals_push`), the open values after
the fixed ones (a move, because they may sit above the stack's top). A list adjusted to n values
(`local a, b = f()`) writes n registers and pads with nil.

## Checks

- `vm_golden` (60 cases) and `codemode_text` (40 cases) stay byte-exact.
- The Lua and codemode tests pass on the IR before the walker goes.
- Resume tests (`kept.zig`, codemode resume) cover `top_pcs` and the kept slots.
