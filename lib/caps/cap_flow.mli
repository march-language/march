(** Where the function values a bounded function invokes were made.

    [Cap_rows] calls a function `unknown` when its reach invokes a value read
    from a list, a record or a pattern, and a bound over it is then refused:
    nothing can be charged for that call.  That is too coarse for a handler
    table: [HttpServer.spawn_n(server, n)] runs the functions in [server], and
    `HttpServer.new(80) |> HttpServer.plug(router)` holds only [router], which
    its caller names and is charged for.

    [traced] looks again at such a function.  It follows values through calls:
    for each function of the reach, which parameters' contents it invokes, and
    which its result may hold.  It answers [true] only when every value
    invoked in the reach was made in the reach: a lambda written there, or a
    function named there.  Both are references of the function that has them,
    so their capabilities are in the row already.

    Everything else is [Foreign], and invoking it answers [false]: the result
    of a builtin (a Vault read, a message), of a call of a function value, or
    of a function whose body is not known; the parameters of a lambda, and of
    a function that is used as a value or reached some other way than by a
    call this walk saw.  So a function value that was stored by someone else
    is never taken for the function's own. *)

(** [traced ~bodies ~resolve ~refs ~is_builtin ~no_fn ~fn_param root].
    [bodies key]: the function's clauses, (parameters, body).
    [resolve owner name]: the function [name] means inside [owner].
    [refs key]: every function [key]'s body refers to.
    [is_builtin name]: a name without a body that is a compiler builtin;
    [builtin_runs name i]: its parameter [i] is a function, or holds one.
    [no_fn e]: the type of [e] is known and no value of it holds a function.
    [fn_param i]: [root]'s parameter [i] is itself a function, which the
    caller that supplies it is charged for (as [Cap_rows]'s [deps]). *)
val traced :
  bodies:(string -> (string list * March_ast.Ast.expr) list) ->
  resolve:(string -> string -> string option) ->
  refs:(string -> string list) ->
  is_builtin:(string -> bool) ->
  builtin_runs:(string -> int -> bool) ->
  no_fn:(March_ast.Ast.expr -> bool) ->
  fn_param:(int -> bool) ->
  string -> bool
