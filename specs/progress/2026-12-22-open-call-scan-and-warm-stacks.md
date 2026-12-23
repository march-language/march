# Actor.call under load: the open-call scan and warm stacks

Date: 2026-12-22. Found by profiling a Bastion route that calls an actor once per request.

- `march_open_calls_actor_died(pid)` runs for every green thread that ends and scanned all of
  `g_calls`. `g_call_pids` (pid -> number of open calls naming it as caller or holder, under
  `g_oc_mu`) now answers the usual case, "none", with one lookup. The scan itself is unchanged
  for a pid that has open calls. Every place that adds, removes or re-homes an open call
  updates the counts (`open_call_add`, `open_call_remove`, `reply_slots_moved`).
- The shared warm-stack list (`g_stack_warm`) held 32 stacks. Requests that wait park and
  finish by the hundred, so most stacks still went through `mmap` + `mprotect` + a page fault,
  about 35% of the CPU on that route. It is now bounded by committed bytes
  (`STACK_WARM_BYTES`, 8 MiB) and 1024 entries.

Measured in Linux arm64 Docker on a Mac, h2c, c=64, CPU per request, three rounds, before ->
scan fixed -> both: one core m1 10.7 -> 9.9 -> 9.1 us; m32 7.2 -> 7.5 -> 4.8; m100 17.7 -> 8.9 ->
6.3. Four cores m32: 76k -> 265k -> 358k requests/s. Resident memory after the load: +4 to 8 MB.

Test: `test/native/call_died_many_callers.march` (2,000 answered callers and 500 whose actor is
killed, at once). It checks behaviour, not speed. A caller there can get "abandoned" rather
than "actor died"; main does the same, so the fixture accepts either.
