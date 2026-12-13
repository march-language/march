`[P2]`

# Interpreter hangs when a handler sends, blocks in `receive()`, and is stopped (2026-11-24)

Found while writing the authority catch-site fixtures. Not a capability bug.

A handler that sends a message to another actor and then blocks in a nested
`receive()` is stopped with `Actor.stop`. Compiled, the program finishes.
Interpreted, `Actor.stop` returns `true`, a later `Actor.call` to the other
actor fails with "no reply (timeout or unhandled Call)", and the process never
exits.

```march
mod Main do
  needs IO
  needs IO.Console

  type GetLog = GetLog
  type LogState = { lines : List(String) }

  actor Log do
    state { lines : List(String) }
    init  { lines: [] }
    on Read(reply_to) do
      Actor.reply(reply_to, List.reverse(state.lines))
      state
    end
    on Note(s : String) do
      { lines: Cons(s, state.lines) }
    end
  end

  actor Waiter do
    state { log : Option(Pid(LogState)) }
    init  { log: None }
    on UseLog(l : Pid(LogState)) do
      { log: Some(l) }
    end
    on Block() do
      let _ = match state.log do
        Some(l) -> send(l, Note("before the block"))
        None -> None
      end
      let _m = receive()
      state
    end
  end

  fn main() do
    let log = spawn(Log)
    let w = spawn(Waiter)
    send(w, UseLog(log))
    send(w, Block())
    println("stop: " ++ bool_to_string(Actor.stop(w, 2000)))
    match Actor.call(log, GetLog, 2000) do
    Ok(ls) -> println("log lines: " ++ int_to_string(List.length(ls)))
    Err(e) -> println("log error: " ++ e)
    end
  end
end
```

Compiled: `stop: true`, `log lines: 1`, exit 0. Interpreted: hangs (killed after
25 s). Without the `send` before `receive()` both engines print `log lines: 0`
and exit.

What to do: find why the interpreter's nested `receive()` leaves the scheduler
unable to deliver to the other actor after the stop (`lib/eval/`), fix it, and
add the program above to `test/native` (interpreted and compiled, one expected
file).

## Fixed (2026-12-12)

Cause: the interpreter runs a handler that calls `receive()` on an empty mailbox until
the `receive()` raises `BlockedOnReceive`, then puts the triggering message back at the
front and retries the WHOLE handler on the next scheduler pass. `run_scheduler` loops
while a pass made progress. Here every retry sent another `Note` to `Log`, `Log` handled
it (progress), and the next pass retried `Block` again: an endless loop inside the
`Actor.stop`'s drain, then in `Actor.call`, then at exit.

Fix (`lib/eval/eval.ml`, `lib/eval/eval_runtime.ml`): a new `ai_blocked` flag on the
actor instance, set when a handler blocks and cleared when the scheduler next runs one.
The scheduler skips a blocked actor until its mailbox holds more than the waiting
message, so a blocked handler is retried only when a `receive()` could succeed.

Still true (documented in the scheduler's comment): a retry re-runs the handler's effects
before the `receive()`. With this fix that happens once per message that arrives while
the handler waits, not once per pass; removing it needs a resumable handler (an OCaml 5
effect for `receive`), which is a larger change.

Test: `test/native/actor_stop_send_then_receive.march` (the todo's program), run compiled
and interpreted against one `.expected` (`stop: true`, `log lines: 1`). Before the fix the
interpreted run never exited.
