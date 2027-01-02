# Changelog

All notable changes to March are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.0.0/); versions follow
[Semantic Versioning](https://semver.org/).

This file starts at the point March adopted a changelog (2026-07-21).
Implementer-level detail on every change (including everything that shipped
before this file existed) lives in `specs/progress/` and `specs/todos/`;
git log is authoritative for exact commits.

**Past releases.** Older releases live in one file each under [`changelog/`](changelog/):

- [0.9.0](changelog/0.9.0.md) - 2026-12-06
- [0.8.1](changelog/0.8.1.md) - 2026-12-01
- [0.8.0](changelog/0.8.0.md) - 2026-11-29
- [0.7.0](changelog/0.7.0.md) - 2026-11-02
- [0.6.0](changelog/0.6.0.md) - 2026-10-17
- [0.5.0](changelog/0.5.0.md) - 2026-10-13
- [0.4.0](changelog/0.4.0.md) - 2026-09-10
- [0.3.0](changelog/0.3.0.md) - 2026-08-23
- [0.2.0](changelog/0.2.0.md) - 2026-07-23
- [0.1.1](changelog/0.1.1.md) - 2026-07-21

## [Unreleased]

### Added

- **`Socket.connect_unix(path)`** connects to a Unix-domain socket on this machine. It needs `IO.NetConnect`. A grant limited
  to hosts does not admit it.
- **`march --compile --export NAME[=SYMBOL] -o libfoo.so` builds a C library.** Each named function
  becomes a C function. `Int`, `Float`, `Bool` and `String` cross; a panic comes back to the caller
  as an error and does not end the process; the library starts itself on the first call. See
  "Building a C library" in the FFI guide.
- **Laws for capability grants.** 38 more laws of `Authority` are proved on every build: a mock
  layer never refuses and a layer that does not admit an operation refuses it whatever lies outside
  it; `check_unmocked` refuses whatever `check` refuses; a name scope inside another admits no more;
  the capability lattice has no cycle, `kind_subsumes` is a partial order, and the run-time check
  agrees with the launch check on it.
- **The refinement checker reads `string_starts_with` and a `match` on string literals.** A
  function that tests a prefix can be used in a predicate. The checker knows four facts about
  "starts with": a string starts with itself and with `""`, the relation is transitive, and a prefix
  is no longer than the string. See "`string_starts_with` inside a reflected function" in the
  refinement types reference.
- **`Map`'s lookup laws are proved from its trie code.** `Map.get_after_insert`: the inserted key is
  found. `Map.get_after_insert_other`: every other key keeps its answer. `Map.get_empty`, and
  `Map.insert_keeps_paths`: insert keeps the trie well formed along the path of every key. They hold
  for any key type and any comparator, and say in their condition what they need of the key (for
  example, that it is equal to itself). The laws are about `Map.raw_get` and `Map.raw_insert`, the
  code `Map.get` and `Map.insert` run. See "Lemmas from the standard library" in the lemmas guide.
- **`Map` has an invariant over its whole trie, proved from the code.** `Map.well_formed(m, cmp)`:
  every leaf and bucket is where the hash of its keys puts it, every branch has one child per
  occupied slot, and no bucket holds two equal keys. `Map.empty_well_formed`,
  `Map.insert_keeps_well_formed` and `Map.remove_keeps_well_formed` show the map operations keep
  it, and `Map.well_formed_paths` gives the condition of the lookup laws from it.
- **`Map`: laws for `remove`, `entries`, `fold` and `merge_with`, proved from the code.**
  `Map.get_after_remove` and `Map.get_after_remove_other`: a removed key is gone and every other key
  keeps its answer, through the whole trie. `Map.entries_match_get`: the entries a key matches are
  exactly the one `get` finds. `Map.fold_over_entries`: `fold` is a fold over `entries`, for every
  callback. `Map.get_after_merge_with`: a lookup after `merge_with` gives the combination of the two
  lookups. Each law says in its condition what it needs of the comparator.
- **`Map.merge_with` is commutative, associative and idempotent, one key at a time**, where the
  joining function is: `Map.merge_with_commutes`, `Map.merge_with_associative`,
  `Map.merge_with_idempotent`. The laws compare lookups, not maps, and are for any comparator and
  any joining function. They do not yet reach `VectorClock.merge` or the CRDT merges, which pass a
  named comparator and a lambda: a lemma cannot name either.
- **`hash(x)` can be used in a function a lemma is about.** The checker knows that the same value has
  the same hash, and nothing else about it. A function with a `when Hash(k)` clause is no longer kept
  out of the logic by that clause.
- **`Html.escape` is proved.** For every string, its result has no `<`, `>`, `"` or `'`, is
  plain text plus the references `&amp;` `&lt;` `&gt;` `&quot;` `&#39;`, and decodes back to
  the input. `escape` now checks each result against its input before returning it, and the
  refinement checker proves what that check means (`stdlib/html.march`, "Proved escaping").
  The result is the same string as before. A string with nothing to escape is returned without
  copying (about 15% faster); one with something to escape pays for the check (a 54-byte
  string 0.77 µs, was 0.32 µs; a 6.8 kB one 61 µs, was 9 µs). `~H` templates use the runtime's
  escapers, which are not proved. Five of them (element content, attribute value, URL
  component, URL path, whole URL) now have a proved specification in the same file and are
  tested against it (`test/native/h_escape_proved_spec.march`). For a whole URL the
  specification proves that a value the scheme allowlist lets through has no scheme a browser
  would read other than `http`, `https`, `mailto`, `tel` or `ftp`.
- **The JS and CSS escapers of `~H` have a proved specification.** `stdlib/html.march` now
  specifies the other five escapers: JS string, JS expression, CSS value, CSS declaration list
  and CSS `url(...)`. Proved of the specification: an escaped JS string holds no raw quote,
  line terminator (U+2028 and U+2029 included), `<`, `>`, `&` or `=`, and reads back as the
  input; a CSS value is kept only in a safe shape (plain bytes, and calls of 33 listed
  functions with balanced parentheses) and is otherwise escaped to plain bytes and closed
  `\HH ` escapes; a CSS URL holds no parenthesis, quote, backslash or space and names the same
  URL as the input. All ten runtime escapers are tested against their specifications in both
  runtimes, with no disagreement. `~H` output is unchanged. Specifying the CSS URL escaper
  showed that it keeps `&`, which lets a character reference close the `url(` in a `style`
  attribute; that is fixed too (see `~H` under Fixed).
- **The refinement checker reads `string_byte_at`.** A function that walks a string byte by
  byte can be used in a predicate and in a lemma. The checker knows the result is in -1..255
  and is -1 exactly outside the string
  ([refinement types](docs/refinement-types.md#a-byte-of-a-string-string_byte_at)).
- **A lemma can take a function.** `fn insert_len(x : a, xs : List(a), cmp : a -> a -> Bool)` is a law
  about every pure comparator, proved by induction. What the law needs of the function goes in the
  theorem's condition, as a ghost function. New stdlib laws that use it: `Sort.insertion_sort_by` puts
  its elements in order and keeps each of them, and inserting into or deleting from an `OrderedMap`
  keeps the tree balanced, for any comparator. See "Lemmas over functions" in the lemmas guide.
- **Laws for frame replay protection, `BigInt` products and the ordered trees.**
  `NetFrame.window_accept_exact` and `window_refuses_replay`: a sealed frame's number is accepted
  once, and accepting one never refuses another still in the window. `BigInt.to_integer_mul`: a
  product is exact. `SortedSet` and `OrderedMap`: rebalancing keeps the tree balanced, the stored
  heights right, and the elements and their order unchanged.
- **`forge deps` and `forge add` warn when a package does not get the version it asks for.** Of
  two requirements on one dependency, the one nearest to your project decides; the other was
  dropped silently. The install still succeeds.
- **`MARCH_FRONTEND`: the compiler can parse through the frontend written in March.** Build it with `dune
  build selfhost/bin/march-frontend` and set the variable to its path; unset, the OCaml frontend runs as
  before. An experiment, off by default: see `selfhost/README.md`, "The seam".
- **`forge outdated` says what holds a dependency back.** Under the table it names each
  requirement that does not allow the newest release, whether a newer release of the package that
  asks would, and the newest version that every requirement allows. It also lists what the next
  `forge deps` would change, and dependencies installed against another package's requirement. A
  pre-release no longer counts as the newest release unless you are on one.
- **`compile = true` in `[archive.task.NAME]`.** forge runs the task as a compiled program: `forge bastion.mcp` started
  in 0.14 s instead of 9 to 12 s. The first run after a change is still interpreted, while forge compiles in the
  background. See [Archive Management](docs/tooling.md#archive-management) for what to test first.
- **`System.monotonic_ns()`**: nanoseconds since the process started, to time something that
  `System.monotonic_time()` (milliseconds) is too coarse for. It needs no capability. It is not available with
  `--target js`, and moves in milliseconds in a browser's wasm module.
- **`forge impact NAME`.** Shows what another version of a dependency would change for your project, before you
  install it: the code that would stop compiling, with the type change behind each error, and the code that still
  compiles but would run changed code. Compares with the newest release, `--to VERSION` (a git tag, branch or
  commit for a git dependency) or `--path DIR`.
- **`forge build --hot-reload`** makes a debug build that `forge deploy hot` can patch.
- **`forge audit --paths`.** After a dependency upgrade, lists the calls from your project that reach a capability
  they did not reach before, each with its call chain, and the new code that yours does not reach. `forge audit
  --record` now keeps the calls in `forge.caps.lock`, and `forge add` and `forge deps` print the report when they
  refuse a change. See the [capability audit guide](docs/capability-audit.md#paths).
- **A function that updates or destructures a record takes any record with those fields.** `fn set(r) do
  { r with b: 5 } end` and `fn get({ b: x }) do x end` accept `{ a: 1, b: 2 }`; they used to accept only a record
  with the field `b` and no other. A caller whose record lacks the field, or has it at another type, is an error at
  the call.
- **`forge audit --narrow`.** Proposes the smallest `grant` for each dependency: what the code your project and its
  tests reach in it needs, with the call chain behind each capability. It also lists your own modules whose `needs`
  is wider than their code. `--apply` writes the grants into `forge.toml` and narrows those `needs` lines, checks the
  project again and puts every file back if that fails. It never widens a grant. See the
  [capability audit guide](docs/capability-audit.md#narrowing).
- **The `wide_needs` hint.** A module that declares `needs IO` and only reads files is told to declare
  `needs IO.FileRead`; `forge fix` rewrites the line. It is a hint, and stays silent for a module with `main`.
- **QUIC.** The `Quic` module has QUIC clients and servers: `Quic.listen` and `Quic.connect`, then many
  streams on one encrypted connection (`open_bi`, `accept_bi`, `write`, `read`, `finish`). It works in compiled
  programs and needs OpenSSL 3.5 or later; with an older one, a program that uses `Quic` is a compile error that
  names the version found. Other programs link nothing of it. See the QUIC section of the standard library guide.
- **`HttpServer.http3(server)` serves HTTP/3** on the UDP side of the server's own port, to the same plugs, beside
  HTTP/1.1 and HTTP/2. It needs `tls`, the event-loop server and OpenSSL 3.5 or later; with an older one, a program
  that calls it is a compile error. `HttpServer.http_version(conn)` answers `"HTTP/3"`. Browsers find it through the
  `Alt-Svc` header on the server's other answers; a handler that sets `alt-svc` itself decides instead.
  On Linux it runs on as many threads as the TCP side (`MARCH_HTTP_EVLOOP_THREADS`), up to 8. A client keeps its
  connection when its address changes, as when a phone goes from Wi-Fi to cellular.
- **`MARCH_OPENSSL_PREFIX=DIR`** makes `march --compile` build and link against the OpenSSL installed in `DIR`
  instead of the system's.
- **`forge facts --actors`.** Lists actors that may wait for each other in a cycle of `Actor.call`, with the code
  behind each wait, and the messages no code makes and the actors no code starts. The facts behind it (`actor`,
  `handler`, `spawns`, `supervises`, `sends`, `calls`, `makes`) are there for your own rules. See `docs/tooling.md`.
- **`forge test --affected`.** Runs only the tests that a change since their last passing run can reach, and with
  `--explain` prints the chain of uses for each. Tests that read files, the network or the environment always run,
  as do failed and new ones. See `docs/tooling.md`. The compiler flag behind it is `--test-facts` (with
  `--compile --test`), and a compiled test binary now takes `--only=FILE` and `--results=FILE`.
- **`march caps --declared` and `march caps --grant-diff`.** `march caps --declared DIR...` prints the `needs` each
  directory's source declares, and `march caps --grant-diff --old E... --new E...` prints which grant entries were
  gained and lost, compared as scopes. Both only parse, so they answer in milliseconds. `forge audit` uses them.
- **Release archives carry `forge-march`.** The part of forge written in March now ships in `libexec/`, so
  `forge tree --cycles`, `forge why --explain`, `forge audit --why`, `forge facts --rules` and project rules in
  `forge check` work in an installed toolchain. Before, they reported that the program was not found. A forge
  installed with `opam` still lacks it.
- **Project rules in `forge check`.** Put Datalog rules over the facts of `forge facts` in a `rules.dl` at the
  project root, for example "nothing in `Billing` reaches `IO.Network`". `forge check` fails if a relation named
  `violation` or `violation_...` has an answer, and prints each answer with its proof. See `docs/tooling.md`.
- **`forge facts` knows about contracts.** `--obligations` prints each refinement contract the checker looked at,
  with its verdict and the function that holds it, and `lemma` facts name the lemmas. A rule can ask which
  functions reach a contract that is not proved.
- **`Process.run_inherit(command, args)`** runs a child that shares the program's stdin, stdout and
  stderr: its output appears as it is written and keeps its colours, and it can read the terminal.
  It returns the exit code (128 + n for a child that signal n ended). `Process.run` still captures.
- **`File.symlink(target, path)`, `File.read_link(path)` and `File.real_path(path)`.** Make a
  symbolic link, read where one points, and resolve a path to its real location. Under a path scope
  each is refused where a read or write of the same path would be, so `real_path` never names a
  place outside the scope.
- **`IO.write_err(s)`** writes to stderr with no newline added, as `IO.write` does to stdout.
- **Datalog rules the compiler checks: `~dl"..."` and `derive Relation`.** A `~dl"..."` literal is a Datalog
  program, checked when your program is built. A syntax error, a relation written with two widths, an unsafe
  variable, rules with no stratification, a relation nothing defines, the wrong number of columns and a column of
  the wrong kind are compile errors (`dl_rule`) with a caret inside the literal. `derive Relation for T` makes a
  record type with `String` and `Int` fields a relation (`Edge` gives `edge`): it writes `edge_relation()`, and
  `Datalog.encode_all`, `Datalog.rows`, `Datalog.holds` and `Datalog.decode_fact` turn values into facts and rows
  back into values. See the new [Datalog guide](docs/datalog.md) and `march --explain dl_rule`.
- **Typed Datalog queries, and a proof for each answer.** `derive Relation for T` now also writes
  `<t>_where(db, pattern)`: the rows that agree with a pattern, as `T` values. The pattern is a record with `T`'s
  fields, each an `Option` (`Some(v)` fixes a column, `None` leaves it open), so a wrong field name or value type
  is a compile error. `Datalog.why(db, relation, value)` gives the proof that a typed row holds, and
  `Datalog.select` is the positional form of `where`. The guide has a worked access-control policy whose every
  decision prints the rule and facts it rests on.
- **`Decimal` arithmetic, order and rounding are proved.** 44 new lemmas in `Decimal` state what
  the operations compute, without division: `add_exact`, `sub_exact` and `mul_exact` (the
  coefficients add, subtract and multiply at a common scale, `scaled_to_dec`), `align_keeps_values`,
  `compare_by_value` with `compare_reflexive`, `compare_antisymmetric` and `compare_transitive`,
  `add_commutative`, `add_associative`, `compare_add`, `sub_add_cancel`, `mul_distributes`, and
  for `round` that the result is within half a unit of the last kept place with a tie going away
  from zero (`round_within_half_unit`, `round_to_power_of_ten`). Call them from your own lemmas
  as `Decimal.add_exact(a, b, s)`.
- **`march facts` and `forge facts`: the program as facts, and Datalog rules over them.** `march facts FILE...`
  prints what the typechecker knows, one fact per line: each function and where it is declared, what its body
  refers to, the capabilities its own code needs, the functions that call a value of untraceable origin, each
  module's `needs`, and the capability lattice. `forge facts` adds the packages of the build and the package of
  each module. `forge facts --why-cap CAPABILITY [--from FN]` lists the functions `main` reaches that need the
  capability, each with a shortest chain of references; `forge facts --rules FILE GOAL` runs your own rules, and
  refuses a rule that reads a relation nothing defines. `--explain` prints a proof under each answer. The rules
  run on `stdlib/datalog.march` in the `forge-march` program. Schema 1 may still change. See [docs/tooling.md](docs/tooling.md#program-facts).
- **`forge audit --why CAPABILITY`.** Lists every dependency that needs the capability, a wider one
  (`IO` contains `IO.Network`) or a part of it, with its grant and each dependency path from the
  project to it. `--explain` prints one proof per answer instead of the paths. The answer is a
  Datalog query over the dependency edges, each dependency's capabilities and the compiler's
  capability lattice, run by the `forge-march` program. A forge without that program beside it
  reports that it is missing; the release archives do not carry it yet.
- **Remainders, shifts and bit operations in refinement proofs.** `int_mod`, `int_div`,
  `int_abs`, `int_not`, `int_and`, `int_or`, `int_xor`, `int_shl`, `int_shr` and
  `int_popcount` now have a meaning in a function the checker reads and in a predicate, so a
  function that masks or shifts can appear in a lemma. A mask with a constant `2^k - 1` and a
  shift by a constant are exact; `int_and` of two unknown values is bounded only. `int_abs`
  keeps its wrap at the smallest `Int`. See "Int builtins" in the refinement reference.
- **`Hamt` bitmap and dense-list laws.** 47 verified lemmas on the hash trie under `Map` and
  `Set`, the first step of proving `Map` instead of assuming it. A slot is in `[0, 32)` at
  every depth. Setting a bit makes that slot occupied and changes no other; a rank is at most
  its slot and at most the number of occupied slots, is unchanged by setting a higher bit and
  goes up by one after setting a lower one. Insert, replace and delete at an index of the
  dense child list keep the length and every other element. Together: after a branch puts a
  new leaf in an empty slot, a lookup of that slot finds the leaf and every other occupied
  slot finds the child it had.
- **Induction on a bit position in refinement proofs.** `int_and` of two unknown values, a
  shift by an unknown amount and `int_popcount` each get one halving step
  (`int_shr(x, n) == int_shr(int_shr(x, 1), n - 1)` and its companions), so a lemma can
  recurse on `i - 1` and the halved value. See "Int builtins" in the refinement reference.
- **`Random` range laws.** 16 verified lemmas: `mask32` gives a 32-bit word and drops whole
  multiples of 2^32, the generator's output word is 32 bits, the 52-bit and 62-bit joins stay
  in range and keep the low word, the sign bit is one bit, the mask `range` draws under covers
  the span, and the narrow branch of `Random.range` lands in `[lo, hi]` and uses a draw below
  the span unchanged.
- **`Msgpack` wire laws.** 41 verified lemmas on the codec every cluster message uses: an
  encoded integer decodes to the same integer and leaves the bytes after it, for every `Int`
  at every width and sign; each integer and each str/bin/array/map length header is written
  as bytes in `[0, 255]` in the shortest form; a length header reads back as the same length
  and kind; the decoder expects exactly the bytes the encoder wrote after a format byte; a
  decoded 64-bit value never wraps; and a Bin body is read back whole. The decoder's width,
  sign and join arithmetic moved into small private helpers so the laws are about the code
  that runs; the bytes written and the values and errors read are unchanged.
- **Proved laws for the capability checks in `Authority`.** 27 verified lemmas on the code that
  decides whether a grant covers a request. The path "within" test is a partial order, so a
  narrower scope never admits more than a wider one, never admits a parent directory, and admits
  everything under an admitted path. Path normalization leaves no `..`, `.` or empty segment and
  is idempotent. The method-list test of a host scope is a preorder, a frame is identified the
  same way by every entry point, and `check_unmocked` removes every mock layer and no other
  limit. Nothing changes at run time.

- **Functions that can panic are usable in proofs.** The refinement checker now reflects a
  function that calls `panic` or has a runtime `assert`, where it used to refuse it. It knows
  the function's value only on the paths that return, so a law needs a hypothesis that rules
  the panic out: `nth_opt(xs, n) == Some(List.nth(xs, n))` is proved for `0 <= n < len(xs)`
  and is not provable without the bound. New verified lemmas tie the checked accessors to
  their `Option` twins (`List.head_opt_is_head`, `tail_opt_is_tail`, `nth_opt_is_nth`,
  `last_is_nth`, `head_opt_reverse_is_last`, `minimum_maximum_head`,
  `Queue.peek_front_is_head`, `Queue.peek_back_is_last`, `Deque.peek_front_is_head`). In a
  lemma, write such a call inside an `assert` or the theorem; `let y = List.head(xs)` in a
  proof body is an `invalid_lemma`. `--reflect-report` marks these functions
  `unfold, where it does not panic`. A function with a `Float` in its signature is not
  covered yet. `MARCH_REFLECT_PARTIAL=0` turns it off. See "Functions that can panic" in the
  refinement reference.
- **More `List` laws for proofs.** 20 new verified lemmas that need induction, so a caller
  could not get them by unfolding. `take` and `drop` compose (`drop_drop`, `take_take`,
  `drop_take`, `take_cons`, `take_beyond`, `drop_beyond`), indexing follows them
  (`nth_opt_drop`, `nth_opt_take`, `nth_opt_reverse`), and `List.sort` depends only on the
  elements, not their order (`sort_idempotent`, `sort_sorted`, `sort_reverse`,
  `sort_append_comm`, `sort_append_sort`, `len_sort`, `sum_int_sort`). The table is in the
  refinement types reference.
- **Proofs for code where a bug is likely.** `BigInt`'s digit loops are now proved to compute
  the right integer: addition with its carries, multiplication by one limb, and subtraction with
  its borrows. `Crypto.secure_compare`'s loop is proved to report no difference only for equal
  inputs, and `Merkle` has laws tying `size`, `leaves` and `leaf_hashes` together. Nothing
  changes at run time.
- **Loops in predicates without annotations.** The refinement checker now finds the
  termination metric of a recursive function that counts with an `Int` when one of your
  predicates or lemmas uses it, so `@[decreases]` is no longer needed for the common cases
  (`f(n - 1)` under `n > 0`, `go(i + 1)` under `i < n`). A recursive lemma over an `Int` gets
  its induction the same way. A helper `fn` nested at the start of a function may now read
  that function's parameters and still be used in predicates. `MARCH_REFLECT_INFER=0` turns
  the search off. See "Loops the checker certifies by itself" in the refinement reference.
- **Proved calendar arithmetic in `DateTime`.** `DateTime.to_timestamp(DateTime.from_timestamp(ts)) == ts`
  is proved for every `Int`, with leap years and dates before 1970. `from_timestamp` is proved
  to give a real date and time (month 1 to 12, a day the month has, hour 0 to 23), `add_seconds`
  and `add_days` are proved exact, and `day_of_week` is proved to be 0 to 6. The laws are public
  lemmas (`DateTime.timestamp_round_trip`, `from_timestamp_date_valid`, `from_timestamp_time_valid`,
  `add_seconds_exact`, `add_days_exact`, `diff_after_add`, `compare_antisymmetric`,
  `day_of_week_range`) that your own proofs can call.
- **String order in the refinement logic.** `<`, `<=`, `>` and `>=` on strings are now
  understood inside a reflected function, so a function that orders by a string field can be
  used in a lemma. `Membership`'s merge order and `GlobalRegistry`'s tiebreak are proved total,
  reflexive and transitive with their string steps included. A string comparison written
  directly in a predicate is still skipped; wrap it in a function.
- **Proofs for cluster membership, role placement and supervision.** `Membership` has laws for
  the order its merge keeps the maximum of: it is a total preorder, an Alive one incarnation
  higher refutes a Suspect or Dead, and a restarted node outranks every verdict about its
  previous life. `GlobalRegistry`'s tombstone stamp merge is proved commutative, associative and
  idempotent. `Topology` gains eight laws about `may_open`: a node waits while unsynced or just
  rejoined, and the wait ends. `DistSupervisor.find_child_by_ref` is proved to return a valid
  index, and `ClusterLoad`'s wire form is proved to keep the fields its scores read.
- **Proofs for message handling under duplication and reordering.** `Swim`'s probe logic is
  proved to give the same result when an ack arrives twice or two acks arrive in either order,
  to ignore an ack from a node the probe does not target, and never to time out a probe that
  was acked. `NodeQueue` has laws for its line of blocked callers and its admission rule.
- **`Datalog` in the standard library.** A Datalog engine a March program can call: rules with
  stratified negation, comparisons, integer arithmetic and `min`/`max` lattice columns;
  `Datalog.run`, `add` and `retract` (a database is a value, so both return a new one); `query`;
  `explain` for a proof tree; `demand` to derive only what one query needs. It is the engine forge
  uses, and a test holds it to a recorded transcript of about 190 generated scenarios. It keeps
  facts as integers in flat arrays that it updates in place: a 125,000-fact closure takes 0.23 s
  compiled.
- **`forge why --explain` and `forge tree --cycles`.** `forge why --explain <package>` prints one
  proof that the project depends on the package, step by step: each fact indented under the fact
  it supports. `forge tree --cycles` lists the packages that depend on themselves through some
  chain. Both are Datalog queries, answered by the `forge-march` program (the part of forge written
  in March) on the standard library's `Datalog`. A forge without that program beside it reports
  that it is missing; the release archives do not carry it yet.
- **`MARCH_UNITS` splits a dev build into several LLVM units.** `MARCH_UNITS=<n>`
  (or `module`, one unit per source file) emits the program as that many LLVM modules, compiles
  each with its own `clang -c` and links the objects. `MARCH_UNITS=1` is one unit; unset, the
  compiler chooses (see "Dev builds of larger programs compile in parallel" under Changed).
  `--hot-reload` server builds split too; `-O2` builds, `--debug-info`, `--rc-trace`, patches
  (`--compile-so`) and WASM/JS targets always stay one unit.
- **A dev build compiles only the units that changed.** A build that is split into units keeps
  each unit's compiled object in `~/.march/cas/objects-v1/`, keyed on the unit's exact LLVM IR
  text, the compiler, the C compiler, the target, the build mode and the compile flags. The next
  build links the stored object of every unit whose key it finds and runs `clang` on the rest.
  `--hot-reload` server builds use it too; `--release` and other one-unit builds are unchanged.
  The store trims itself to 2 GB, least recently used first (`MARCH_OBJECT_STORE_MAX_MB`), and
  `forge clean --cas` removes it. `MARCH_NO_OBJECT_STORE=1` compiles every unit;
  `MARCH_OBJECT_STORE_VERIFY=1` compiles every unit and fails the build if a stored object is not
  byte-identical to the fresh one. On a large
  application (4 cores) a body edit's clang step goes from 2.8 s to 1.6 s and the build uses
  7.5 s less CPU; the saving depends on how many units an edit changes.
- **A dev build no longer writes LLVM IR for the units it does not compile.** The object store
  above was keyed on a unit's IR text, so every unit was still emitted on every build. A build now
  also stores a record per unit under a key computed before emission (the unit's own functions,
  every signature and type of the program, and the compiler's switches). A rebuild that finds a
  unit's record and object skips the unit: no IR, no `clang`. `--timings` shows
  `emit-skip(<left out>/<units>)`, and a unit that was left out has no `<file>.u<k>.ll`. On a
  large application (4 cores, `forge build`) a body edit leaves 7 of 8 units out: the `llvm-emit`
  stage goes from 5.9 s to 3.3 s and the build uses 7 s less CPU. An edit that adds or removes a
  function, a lambda or a type, or changes a signature, still emits every unit.
  `MARCH_NO_EMIT_SKIP=1` emits every unit; `MARCH_OBJECT_STORE_VERIFY=1` now also emits every
  unit it has a record for and fails the build if the record names another IR text.
  `--release` and other one-unit builds are unchanged.
- **Experimental: `MARCH_UNITS=provenance` splits a dev build by where code came from.** Two
  units: the standard library's code, and the program's with its dependencies'. A function's unit
  depends on its own origin alone, so an edit to the program never moves a function into or out
  of the standard library's unit.
- **Experimental: the units of a `MARCH_UNITS` build are emitted in parallel.** The units after
  the first are written by forked child processes (`MARCH_UNITS_EMIT_JOBS`, default one per CPU;
  `1` is the old serial order) and are byte for byte what one process writes. On a 4-core machine
  a body edit of a large application spends 4.9 s in `llvm-emit` with 4 units, down from 6.1 s.
- **`forge deps` is faster with registry packages.** The registry client is compiled once per
  toolchain and kept in `~/.march/cas/registry-client`, not compiled again by every command. All
  lookups go over one HTTP/2 connection, then all downloads over another. A project with eight
  registry packages and an empty cache resolves in 2.4 s, down from 6.9 s. `forge outdated` and
  `forge audit release` gain the same way. A server without HTTP/2 is still asked over HTTP/1.1.

- **HTTP/2 flood protection.** A connection that floods the server is ended with
  `GOAWAY(ENHANCE_YOUR_CALM)`: rapid reset (CVE-2023-44487) and resets provoked from the
  server (CVE-2025-8671), `PING`, `SETTINGS`, `PRIORITY`, empty-frame and tiny
  `WINDOW_UPDATE` floods. Over TLS 1.2, HTTP/2 is agreed only on a cipher RFC 9113 allows;
  other clients get HTTP/1.1.

- **`HttpStatic` and `HttpCompress`: static files and response compression in the stdlib.**
  `HttpStatic.serve(root)` (also `serve_with_prefix`, `serve_indexed`) answers `GET`/`HEAD`
  for files under a directory with a content type, an ETag and `304` on `If-None-Match`,
  cache headers, and a precompressed `.br`/`.gz` sibling when the client accepts it.
  `HttpCompress.wrap(plug)` compresses text, JSON, JavaScript and XML responses with zstd,
  brotli or gzip, adding `Vary: Accept-Encoding`. New `HttpServer.put_resp_body` and
  `HttpServer.delete_resp_header` rewrite a response another plug sent.

- **`HttpServer.http_version(conn)`** says which protocol a request came over, `"HTTP/2"` or
  `"HTTP/1.1"`, for a request log or a metric.

- **`examples/http_arena.march`**: HTTP Arena's `json` (`POST /json?k=`: every array
  reversed and rotated, values kept), `echo-ws` and `async` (`GET /delay/MS`) endpoints in
  plain March, with `test/test_http_arena.sh` running Arena's checks for them in all four
  server modes (CI). `Json.parse` passes JSONTestSuite as Arena uses it: all 188 must-reject
  documents refused, every in-contract one round-tripped.

- **Topology names who holds a refused endpoint.** The `cannot be offered on <node>: its
  endpoint name is held by ...` report now adds the holder in brackets: its pid, node and
  creation, whether its binding is still visible, and whether it is an offer the topology
  opened. `SessionNode.refused_by(node, role)` returns the holder behind the last
  `AlreadyOffered(role)` on a node.

- A warning, `self_recursive_impl`, for an `impl Eq` whose `eq` only does `a == b` (or
  `eq(a, b)`) on its own parameters, or an `impl Ord` whose `compare` only calls `compare`:
  such an impl calls itself forever. `march --explain self_recursive_impl` shows the fix.

- **A callback parameter can be both `scoped` and `affine` (or `linear`):**
  `fn with_conn(c : Conn, f : scoped affine Conn -> r) : r`, also spelled `affine scoped
  Conn`. The callback may neither keep the value nor use it twice. Both spellings were parse
  errors, and `scoped` alone dropped the affinity.
- **`HttpServer.listener(server, port, transport, protocols)`** serves extra ports from
  one `listen`: `Cleartext` or `Tls` (with the server's certificate), each with its own
  protocol list, which a TLS port offers in ALPN in that order. Up to 8, on the
  event-loop server; `listen` refuses a port given twice, an empty list, and a `Tls` port
  without `tls`. The thread-pool server and the interpreter refuse anything past one
  `plain_listener`.

- **`HttpServer.http2(server)` serves HTTP/2 on the server's own port**, beside HTTP/1.1
  (`HttpServer.protocols(server, ps)` sets the list in general). Over TLS, browsers get
  HTTP/2 by ALPN and HTTP/1.1-only clients, WebSocket upgrades included, still work.
  `listen` refuses an empty list.

- **HTTP/2 on `HttpServer.listener`.** A listener that lists `Http2` serves it over TLS
  (ALPN `h2`) and in cleartext with prior knowledge (h2c), beside HTTP/1.1 on the same
  port when both are listed. Handlers are unchanged. Requests are validated (malformed
  ones are reset), and a handler that fails answers 500 on its own stream only. It passes
  the h2spec conformance suite over TLS and h2c. Event-loop server only.

- **HTTP/2 connections run their requests side by side.** A handler that waits (a
  database call, `sleep_ms`) holds up only its own stream: the connection keeps reading
  and starts the other requests at once. Each connection holds at most
  `max_request_bytes` of request bodies at a time and stops starting handlers while
  4 MiB of output is queued. `idle_timeout` applies only while no stream is open, and a
  client's PINGs no longer keep an idle connection open; a request body that stops
  arriving resets its stream after `progress_timeout`, and output a client stops
  reading closes the connection after the same time.

- `Scheduler.stat(12)` reads how many `Actor.call`s are waiting for an answer, in both
  backends. A program that should have settled every call can check it ends at 0.

- **`Actor.abandon(reply_to, reason)` declines a call.** The caller's `Actor.call` returns
  `Err("abandoned: " ++ reason)` at once instead of waiting out its timeout. Compiled and
  interpreted.
- **Typed `Actor.call`.** A handler whose first parameter is `reply_to : Reply(T)` is a
  call handler: `Actor.call(pid, Add(5), timeout)` sends its payload, routes by the
  constructor (handler order no longer matters), and returns `Result(T, String)`.
  - The typechecker rejects a reply of the wrong type, a result used at the wrong type,
    a channel that is dropped or used twice, a call sent with `send`, and a reply channel
    kept anywhere but a variable, a state field (alone, in an `Option` or as a
    `LinearMap` value) or a plain message.
  - A stored or forwarded channel follows its holder: if the actor holding it dies, the
    call returns `Err("actor died")`.
  - `Actor.ack(reply_to)` answers a `Reply(Unit)`.
  - Compiled and interpreted.
- **`Yaml.parse` reads block scalars.** Literal (`|`) and folded (`>`) scalars work after
  `key:`, after `- ` and at the top level, with the strip (`-`) and keep (`+`) chomping
  indicators and an explicit indentation digit. The body is raw text and the value is always
  a `YStr`. Every GitHub workflow with a `run: |` step now parses; before, block scalars
  were an error.
- **Inside a lemma, a function's name can stand for the function.** A law proved for every
  comparator can be applied to one: `insert_len(x, xs, by_lt)`, and a theorem can say
  `len(insert_by(x, xs, by_lt)) == len(xs) + 1`. The name may be a function usable in a predicate,
  or one that only curries such a function (`fn by_lt(a) do fn b -> lt(a, b) end`). A function
  with an effect, without a termination proof, `@[opaque]` or with an `@[assume]` contract is
  refused with the reason, and so is a lambda. See "Lemmas over functions" in the lemmas guide.
- **A law for a polymorphic function can be used at a `String`.** `pick(s, t) == s` for
  `fn pick(x : k, y : k) : k` and strings `s`, `t` was skipped as a sort conflict, and a lemma
  with a parameter of type `k` gave its caller no fact when called with a `String`, without a
  warning. Both are checked now.
- **A function that passes named functions on can be used in a predicate.**
  `fn merge(a, b) do Map.merge_with(a, b, max_of, Map.str_cmp) end` was not reflected, because
  it names functions as values. It is now, when each name is a function the checker knows (or
  only curries one), so laws can be stated about `merge` itself. A lambda among the arguments
  still keeps the function out.
- **`VectorClock.merge` is proved commutative, associative and idempotent, and to dominate both
  clocks.** Each law is about one actor's slot (`VectorClock.merge_commutes`,
  `merge_associative`, `merge_idempotent`, `merge_dominates`), for every pair of clocks whose
  maps are well formed. `CRDT.max_merge`, the join that `GCounter.merge` and `PNCounter.merge`
  apply to their maps, has the same three laws. They rest on new laws of `Map.merge_with` at
  String keys (`Map.str_get_after_merge_with`), which need no condition on the comparator.
- **Every vector clock and counter map the API builds satisfies the conditions of the merge
  laws.** `VectorClock.new`, `increment`, `advance` and `merge` keep the map well formed and the
  counts non-negative (`new_well_formed`, `increment_keeps_well_formed`,
  `increment_keeps_counts`, `advance_keeps_well_formed`, `advance_keeps_counts`), so
  `merge_dominates` and the other laws hold of every clock made with them.
  `value_after_increment`: an increment raises the actor's count by one and changes no other
  slot. `value_after_advance`: the count becomes the larger of the old count and the timestamp.
  The same for the step the counters apply to a count map (`CRDT.add_count_keeps_ok`,
  `count_after_add`, `count_after_add_other`, `add_count_keeps_count_ok`).
- `CRDT.add_count(m, actor, n)`: adds `n` to one actor's count in a count map.
- **`CRDT.GCounter` and `CRDT.PNCounter` are proved to converge, and `value` to count.**
  `merge` is commutative, associative and idempotent for each actor's count
  (`GCounter.merge_commutes`, `merge_associative`, `merge_idempotent`, and the same for
  `PNCounter`), and never lowers a count (`merge_takes_larger`). `increment` raises `value` by
  one (`value_after_increment`; `PNCounter.value_after_step` for increment and decrement), and
  `value(merge(a, b)) >= value(a)` (`GCounter.value_after_merge`). An increment commutes with a
  merge when the other replica counts no more for that actor
  (`increment_commutes_with_merge`); without that condition it does not, and
  `increment_survives_merge` says what holds.
- **`CRDT.LWWRegister.merge_ord(a, b)`: the register merge for a value type with an order.**
  It is `merge` except that two writes at clocks with the same counts are decided by `compare`
  on the values, not by their `to_string`, so two values that print alike (two `Float`s can)
  no longer make `merge(a, b)` and `merge(b, a)` read different values. Proved for any order
  (`merge_ord_by_commutes_in_get`, `merge_ord_by_commutes_in_clock`,
  `merge_ord_by_idempotent`); not proved: associativity. `merge` itself is unchanged, and its
  doc now states when it converges.
- **`CRDT.LWWRegister.merge` is proved associative and idempotent, and commutative except for
  two writes its order cannot tell apart.** The laws are stated of the new
  `LWWRegister.merge_by(a, b, weigh, key, text)`, the merge for any three ranking functions
  (`merge_by_associative`, `merge_by_idempotent`, `merge_by_commutes`, `merge_by_tied`,
  `set_wins`); `merge` is `merge_by` with the clock's sum, its entries as a string and
  `to_string`. Two cases where `merge(a, b)` and `merge(b, a)` differ were found: two `Float`s that
  print alike at tied clocks (use the new `merge_ord`, see Added), and actor
  names that contain `:` or `,` (fixed, see Fixed below).
- `VectorClock.sum_after_increment`: an increment raises `sum` by one.
- **`CRDT.ORSet.merge` is proved commutative in membership, and add wins.**
  `ORSet.tags_after_merge` says which tags a key has after a merge, `merge_commutes` that a key
  is in `merge(a, b)` exactly when it is in `merge(b, a)`, and `unseen_tag_survives` that a tag
  neither side has tombstoned keeps its key. `merge_self` says what `merge(s, s)` holds; two
  cases where the documented laws do not hold were found and are open
  (`specs/todos/2027-01-01-orset-reused-tags.md`).
- `Map.total(m)`: the sum of the values of a map from String to `Int`, with its laws
  (`Map.str_total_after_insert`, `Map.fold_add_value`, `Map.max_merge_total`).
  `Map.add_value`: the step of a `fold` that sums a map's values.
- `Math.max_of(a)`: `max_int` one argument at a time, the joining function the clocks and
  counters pass to `Map.merge_with`. `Map.int_lt` and `Map.str_lt`: the orders `Map.int_cmp` and
  `Map.str_cmp` curry. `CRDT.max_merge`: the join of two count maps.

### Fixed

- **`CRDT.LWWRegister.merge` keeps the same clock in both orders when actor names contain
  `:` or `,`.** The order that decides between two concurrent writes compared the clocks as one
  string, `actor:count,actor:count`, with the names written as they are, so an actor named
  `p:1,q` with count 2 read as two actors. Two different clocks could then look equal, and
  `merge(a, b)` kept `a`'s clock where `merge(b, a)` kept `b`'s. The names are now written with
  `%`, `:` and `,` escaped. Clocks whose actor names contain none of the three compare as
  before.

- **Two types of one name in two modules can both be used in a theorem.** A function over
  `CRDT.GCounter.T`, or over a program's own `A.T` beside `B.T`, was refused in every
  refinement predicate ("the checker cannot tell them apart. Rename your type."). The checker
  now reads each written type name as the declaration the typechecker resolved it to, so a
  law about one of the types is checked against that type and says nothing about the other. A
  type at the top level of the entry module that shares its name still needs the rename.

- **A program with its own `Hash` impl no longer proves the stdlib's `Map` laws again.** The
  proved-lemma manifest treated every `impl Hash` as a dependency of each lemma that calls `hash`,
  so `derive Hash` in a program made about 300 stdlib lemmas prove again, and about 50 of them
  ran out of budget there. The checker reads `hash` as an unknown function, so the manifest now
  leaves those impls out. `--check --refine-report` of such a program: 34 s to 13 s.
- **A generic function that compares its arguments is checked where it is called.** `fn lt(x, y) do
  x < y end` called with a type that has no `Ord` passed `--check`; the interpreter then stopped and
  a compiled program answered `false`. The call is now an error that names the type and offers
  `derive Ord`, the same as `<` written directly. Applies to `<`, `<=`, `>`, `>=` and `compare`.

- **`forge format` no longer hangs on a float literal that is too large.** A literal such as `2.0e400` is
  infinity, and the formatter looked for its digits forever. It is now printed as `1.0e999`, which means the
  same. `march --fmt` used to refuse such a file.
- **A program built with `--opt 2` or `--release` could crash on a `None` passed to a lambda.** When the type of a lambda's
  parameter was left open, the optimiser was told that the value is never null, which is what `None` is, and dropped the
  check for it after inlining. A dev build was right.
- **A `MARCH_GRANT` written through a symbolic link can no longer reach outside `main`'s request.**
  The launch check compares the grant with the request as written, and a capability check compares
  the paths the filesystem reaches. So with `a/link -> b`, the grant `IO.FileRead("/srv/a/link")`
  passed as narrower than a request for `IO.FileRead("/srv/a")` and then admitted files under `b`.
  A request that carries a scope now stays in force under the grant, and an operation needs both.
  The launch error for a grant that is not inside the request is unchanged. A path check under such
  a grant costs one more layer (about 0.9 µs natively).
- **`march --proof-diagnostics-json` lists the trusted declarations of a proof again when the standard
  library has many lemmas.** The compiler passed one id per lemma on a command line. Linux refuses an
  argument over 128 KiB, so past about 3,970 lemmas every `trusted_dependencies` was `null`, and
  `--recheck-proof` could not name them either.

- **`forge phases` answers while a browser holds a silent connection open.** Browsers open some in
  advance, and the server waited for the first of them for good.
- **A lemma about a type that holds a list of itself can now be proved.** For
  `type Node(k, v) = Leaf(k, v) | Branch(List(Node(k, v)))`, every lemma that named `Node` at concrete
  types was skipped (the solver rejected the query), even `find(Empty, k) == None`.
- **A recursive stdlib lemma that calls a recursive lemma of another stdlib file is no longer refused**
  as `invalid_lemma` ("cannot prove the recursion terminates") when the file is checked on its own.

- **`march check`, `forge check` and `forge build` no longer refuse an app that imports one of its own tasks.**
  A task with a `main` that uses `App.Config` was taken to load the module `App` too, so `App` importing the
  task was reported as `entry_module_reference`.
- **A compiled program could leak when a match arm rebuilt a constructor it had just taken apart.** In
  `Arrow(a, Arrow(b, c)) -> Needs(Arrow(b, c), k)` the inner cell is reused in place. If its parent was released
  first, everything under the cell leaked, on every call. The reuse now decides once who owns the cell.
- **`forge release build` writes what each pool may do into `etc/topology.json` the first time too.** The
  capabilities were missing (`"caps": null`) until the project's topology had been checked or built once.
- **`forge release build` with a `[hot-reload] target` for another platform.** A bundle for this machine got the
  manifest of a build for that platform. It describes the program in the bundle now.
- **The `compiler=` line of a release names the toolchain the project pins**, not the `march` on `PATH`.
- A compiled program could rarely crash with a segmentation fault as it exited, after printing all its output (seen on Linux). The runtime signalled a scheduler thread that had already ended.
- **`forge run` in a library with a topology.toml says that there is no program to run.** It built the
  library first and then failed with `No such file or directory`.
- **`forge run --processes` no longer gives two processes the same port.** With a `[control]` section, a process also
  listens 1000 above its own port, and another process could be given that one. It then failed with `bind failed`.
- **`~H`: a value in `url(...)` inside a `style` attribute could write CSS.** The escaper kept `&`, and a
  browser decodes an attribute's character references before it parses the CSS, so
  `x&#41;;position:fixed` closed the `url(` and added a declaration. CSS injection from an untrusted
  value; no script ran. A `url(...)` hole in a `style` attribute now writes `&` as `&amp;`
  (`url(/a.png?v=2&x=1)` still works). A `<style>` body is unchanged
  ([security notes](specs/security/README.md)).

- **`forge topology export` and `gen` no longer crash on a grant they cannot place.** When `forge.toml` granted a
  capability to a dependency that is not installed, they ended with an uncaught exception. They now warn that the
  derived capabilities are unavailable, as they do for a program that does not typecheck.
- **`forge add NAME` works for a package from the registry.** It wrote the version `*`, which forge does not accept, so
  every later `forge deps` failed too. It takes the newest stable release that fits what your project and its
  packages already ask for, and writes, say, `~> 1.4`. `forge add NAME@1.4.2` or `NAME@'~> 1.4'` takes a release of
  your choice. When there is none, `forge.toml` is not changed and the exit status is 1.
- **A failed `forge add` changes nothing and exits 1.** When a dependency from any source could not be installed, the
  entry stayed in `forge.toml` and the exit status was 0. `forge.toml` and `forge.lock` are put back now.
- **A registry dependency without a `version` gets a clear error.** `forge deps` complained about an invalid `"*"`; it
  now says that the version is missing and what to write.
- **`forge add --force` replaces the entry.** It added a second line for the same package, and forge went on using
  the first one. The entry's `grant` stays.
- **`forge add --dev` no longer calls a package fine that it did not look at.** The capability gate reads `[deps]`
  only, but it said `no new authority requested` for packages in `[dev-deps]`, `[dev-only-deps]` and
  `[test-deps]` too. It says `not checked: NAME` for them now.
- **`forge build --target js` keeps your `package.json`.** When an entry of `[js_deps]` was missing from it, forge
  replaced the whole file, and `scripts`, `devDependencies` and packages you had added were lost. It adds the
  missing entries now, with `npm pkg set`.
- **`forge ffi add-rust NAME` keeps a crate that is already there.** Run a second time, it replaced `src/lib.rs` with
  the example. It also said to put `crate = "NAME"` in `forge.toml`, which `forge build` does not find: the path is
  `native/NAME`. `--dir` can name a directory whose parents do not exist yet.
- **`forge refactor move` no longer loses a declaration.** When the new file could not be written, for example in a
  directory that does not exist, the declaration was removed from its old file all the same.
- **`forge search` finds functions in packages from the registry**, and sees added, updated and removed dependencies
  without `--rebuild`. `--json` without a query prints only JSON.
- **`forge notebook serve ../elsewhere/x.scrollmd`** no longer runs the notebook in the project you are in.
- **`forge watch test` reruns when a test file changes.** It watched every source file except the tests.
- **`forge run --compiled` in a library says that there is no program to run.** It tried to run the text
  `checked 1 file(s) in ...` as a command.
- **`forge update` installs the new version of a tool.** It copied the new files into a folder inside the old
  one, so the old code kept running while forge said it was updated. `forge install --force` did the same.
  Reinstall tools you have updated: `forge install NAME@SOURCE --force`.
- **`forge lint` is fast again on a project of many modules.** For each name it could not resolve it read the
  whole standard library again to look for a similar one. Linting an 80-file library took minutes; it takes
  6 seconds.
- **A tool is cloned to a private directory.** The path in `/tmp` was the same in every run, so another user of
  the machine could have changed the code before it was installed.
- **`forge update NAME` and `forge verify NAME` fail for a name that is not installed.** They printed an error and
  ended with status 0.
- **The capability gate sees the packages an upgrade brings in.** When the cache held two versions of a
  package, as it does after any upgrade, `forge deps`, `forge add` and `forge audit` did not look at what the
  package depends on. A new version could bring in a package with, say, `IO.Network`, and forge said `no new
  authority requested`. They now read the version `forge.lock` names, and so do `forge tree`, `forge why`
  and `forge licenses`. Run `forge audit` once after updating forge.
- **`forge deps` finds relative path dependencies from the project that declares them.** It looked from
  the current directory, so it failed in a subdirectory, and for a path dependency of a dependency.

- **`forge lint` reads all the code in a file.** Its rules skipped lambdas, everything after a `let?` or `let*`,
  the arms of a `match do`, local functions, record fields, match guards, default arguments, `impl` methods,
  interface defaults, top-level `let`s and tests, so it can now report code it never mentioned before.
- **`safety/partial-let-pattern` finds every `let` pattern that can fail**, not only a bare `Some`, `Ok` or `Err`:
  nested patterns, literals, atoms, lists, `let?` and `let*`, and constructors of a type in the same file.
- **`actors/annotate-state-fields` can fire.** It reports a state field whose type is a type variable (`n : a`),
  which the compiler accepts.
- **`forge lint` reports fewer wrong findings.** It no longer calls a private function unused when it is used
  from a nested module, a match guard, a default argument or by its qualified name, no longer reports functions
  the compiler generates, and no longer asks for a pipe where there is one, or in a long `++` chain. The rules
  `style/de-morgan` and `actors/no-spawn-in-handler` never reported anything; they do now.
- **An unused import is reported even when another module uses the same name.** A function called `helper` in one
  module used to silence the "unused import" warning of an unrelated module that imports a `helper` and never uses
  it. You may see new warnings; each names an import you can delete.
- **`forge format` reports a misspelt `actor` after `@invariant(...)`.** It formatted a file with
  `@invariant(n >= 0)` above `actr A do` as if the word were `actor`; the compiler always rejected it.
- **`forge fix` could edit a neighbouring project.** In a project at `app`, it also applied fixes to files of a dependency
  at `app2` or `app-lib`: any directory beside it whose name starts with the project's. Now it stays inside the project.
- **`Entry.f` in the entry file always means the entry's `f`.** In a nested module with its own
  `f` it silently called that one, and where a parameter was named `f` it was a type error.
- **A local recursive function named like its nested module's own function calls itself.** It
  called the module's function instead.
- **`Process.run` no longer hangs on a command that prints a lot.** In a compiled program, a command that printed
  more than about 64 KB made both processes wait for each other for good, and up to that size stderr was cut off
  at 16 KB. `Process.run_stream` had the same problem, and overflowed the stack at about 30,000 lines.
- **`Process.run` captures stderr in an interpreted program too.** `Process.stderr` gave `""` there, and what the
  command wrote appeared on the program's own stderr.
- **A changed file in a dependency could pass the check against `forge.lock`.** If a package held a symbolic link that
  leads nowhere, forge left some of the files beside it out of the package's hash, and which ones could differ between
  machines. They all count now. The hash of such a package changes: run `forge deps` and commit the new `forge.lock`.
- **A compiled call to your own `compare`, `eq`, `show` or `hash` in another module could run the wrong function.**
  If a library module defined one of these names (or a name an interface declares as a method), compiled code
  called the interface's implementation for the argument's type instead, and gave a wrong answer with no error.
  Calls to a nested module's function, or through an `import` or `alias`, had the same problem. The interpreter
  was always right.
- **`forge bench --json` prints only JSON on stdout.** What the benchmarks, the compiler and cargo print now
  goes to stderr. With nothing to run it prints `[]`.
- **`forge bench --json` and `forge licenses --json` write names that are not ASCII as valid JSON.**
- **`Compress` and `HttpCompress` leaked their input** in compiled programs: every encode and decode kept a copy of what
  it was given, so a server lost the memory of one uncompressed body per compressed response.
- **Imports no longer pick up files from `_build`.** The compiler, the editor and `march fmt DIR` also read
  every `.march` file in a nested `_build`, so `import` could find a stale copy of a deleted
  module there, and one resolved import could use gigabytes of memory. A `_build` you name yourself is still read.
- **Security: `~H` left the CSRF token out of a form whose opening tag contains an interpolated value.**
  `<form method="post" action="/reset/${token}">` got no hidden `_csrf_token` input and no warning, with
  `conn` in scope. The token is now injected wherever the holes are, and also when a quoted attribute
  contains `>` or there are spaces around `method = "post"`. **Rebuild apps that use `~H` forms.** What
  can change in existing templates:
  - A form whose method is itself interpolated (`method="${m}"`) gets a token and a new warning,
    `csrf_method_unknown`.
  - A `${CSRF.tag(conn)}` you added by hand to work around this is still the only token, and now gets the
    `redundant_csrf_token` warning. A token from a variable or a partial is now sent twice.
  - A mutating form with a hole in its tag, inside a `<script>` string, is now a compile error, as it
    already was without the hole. The message says what to write.
  - `<form data-method="post">` with no `method` is a GET form and no longer gets a token.
- **`forge cap coverage` finds the tests that reach a capability.** It reported 0% for every project.
- **Security: `${CSRF.tag_string(conn)}` in a `~H` form left it with no token.** It stopped the injection, but
  was itself escaped into visible text. It is now inserted as the hidden input. A token call inside an
  attribute value no longer stops the injection.
- **`HttpServer.peer_addr`, `scheme` and `http_version` answer for a conn kept after its connection closed**,
  as in a task that writes an access log. They used to answer `""`, `"http"` and `"HTTP/1.1"` there, whatever
  the connection had been.
- **A bare record type in a public signature now captures nothing, as documented.** `fn go(p : Plugin)` with
  `type Plugin = { run : Int -> Int }` accepted a record whose `run` reads a file; only a function type or a
  constructor type was checked. It is now a `capture_into_pure` error, also for a record inside a list or another
  record. Likewise, a public function that runs a function from a `Plugin needs c` parameter must list `c`
  (`capture_unlisted_call`). A program that relied on this needs `p : Plugin needs c`; `forge fix` writes it.
  The standard library's own signatures that take such records (`OrderedMap`, `SortedSet`, `Topology.place`,
  `ClusterNode.start`, `SessionNode.serve` and others) now write `needs c`. (#1703)
- **`<island>` tags in `~H` no longer lose the markup around them.** `<island name='X' /><p>text</p>` rendered
  without the `<p>`; a second island was lost too. A tag after other markup, as in `<div><island name='X' /></div>`,
  was sent to the browser as it was. Tags now work anywhere in a template's element content. A tag without a literal
  `name`, `props` that is not one interpolated value, and an interpolated value in any other attribute get a new
  warning, `island_tag_invalid`. `<island-map>` and other longer names are left alone.
- **A misspelled function of your own module gets the right error.** `Shapes.aera(..)` said ``Unknown module
  `Shapes` `` when `Shapes` was a library module or nested in the file. It says ``Module `Shapes` does not export
  `aera`. Did you mean `Shapes.area`?`` now, and `forge fix` can apply it.
- **An island with `props` compiles.** `march --compile` stopped with "no `JsonTo` implementation for type `IOList`".
- **Browser islands can use `~H` holes and `Json.parse`.** Compiling one for `wasm32-unknown-unknown` failed with
  `undefined symbol: march_html_escape_ctx`, `march_iolist_leaf` or `march_string_byte_at`. Holes now run the same
  escaping code as on the server, in every context. `Html.tag`, the `Char` functions and `to_string` of your own
  types work too.
- **Most library code that needs no operating system now works in a browser island.** `Json.to_string` and
  `derive Json`, a `Map` with String keys, `Base64`, `Crypto` hashes and signatures, `Bytes`, code points, native
  arrays, sorting, `Logger`, capabilities and `record_keys` / `record_get` failed with `undefined symbol`.
  They are the native runtime's own code, so results are the same. `println` compiles and prints nothing.
- **A browser island that uses a file, a socket, an actor or the Vault gets a March error**, not a linker error. It
  names the function, points at the call, and says why it cannot work and what to do instead.
- **forge no longer shows `GITHUB_TOKEN`.** With the variable set, `forge toolchain install`, `forge upgrade` and
  `forge toolchain list --remote` put the token on `curl`'s command line, and printed that command when the
  request failed, so it could end up in a CI log. `install.sh` had it on the command line too. If a log of
  yours holds `error: command failed: curl ... Authorization: Bearer`, replace that token.
- **An island with a `type Msg` compiles.** If the type had a constructor without arguments, clang refused the
  module with `invalid redefinition of function 'march_string_eq'`.
- **`record_from_list` keeps Float values.** In a compiled program `record_from_list([("a", 1.5)])` held a tiny
  garbage number instead of `1.5`.
- **Updating a record whose fields are known only at run time works in compiled programs.** After
  `let r = record_from_list([("a", 1), ("b", 7)])` and `let s = { r with b: 5 }`, a compiled program read `a` for
  `s.b`, and `s.a` did not type-check. In a function or a lambda (`fn set(r) do { r with b: 5 } end`) the update also
  dropped every other field, and a pattern such as `{ b: x }` bound the first field. The interpreter was right.
  Reading a Float field of such a record no longer crashes.
- **`record_put` with a literal key gives a record that has that field.** After `let s = record_put({ x: 1 }, "a", 5)`,
  `s.x` was `5` in a compiled program, and `s.a` did not type-check.
- **Records built by `record_from_list` and `record_put` are freed, with what they hold.** A compiled program kept a
  reference to such a record at each field read, and never freed its Strings.
- **The REPL prints a field of such a record.** `r.b` printed `15` for `7`, and an address for a String.
- **Strings sort the same in a browser build as natively.** A String with a non-ASCII character sorted before `"a"`.
- **Floats print correctly in the browser build.** `99.99` printed as `99.989999` and `1e21` as a negative number.
  They now print as in a native program.
- **A stack overflow in a browser build stops the program.** It used to overwrite the program's own data, and the
  page then showed garbage. The stack is also larger (256 KiB, was 64 KiB), and freeing a deeply nested value no longer
  overflows it.
- **`forge test` works in a directory with a space in its path.** The library path was not quoted, so the
  shell ended the compile with `not found`. `forge audit --laws` had the same fault.
- **`forge test --skip-properties` skips them without a file name too.** The flag was dropped unless test
  files were named on the command line.
- **`forge test` and `forge lint` no longer end with an internal error for a dangling link** under `lib/`,
  `src/` or `test/`; nor does a preprocessor's search for its files.
- **An actor started with `init` arguments now counts against `main`'s capabilities.** `spawn(Worker, path)` was
  left out of the check, so a `main` without `IO.FileWrite` could start an actor whose handler writes files, and the
  program compiled and wrote them. `spawn(Worker)` was always checked. A program that relied on this is now an error
  (`cap_grant_exceeded`): add the capability to `main`'s `needs`. `march caps` and `forge facts` see these actors too.
- **`Process.run_inherit` waits when Ctrl-C is pressed.** The program ended at once and left its child
  running. It now ignores SIGINT and SIGQUIT while the child runs; the child still gets them.
- **A `MARCH_GRANT` in the environment no longer breaks forge commands that run in March.**
  `MARCH_GRANT=IO.Console forge tree` ended with "capability refused". The grant now reaches only
  the program `forge run` starts.
- **`forge build` no longer ends with an internal error for a dangling link under `lib/`.** A link
  whose target is gone stopped the walk over the library directories with an uncaught `Sys_error`.
  It is now passed over as a directory, and a dangling `.march` link reaches the compiler, which
  says it cannot read the file.

- **Carets after two soft keywords in a row.** In code such as `on loop(x)` or `not not (x)`, the token after the
  two words was reported where the first word ended, or on an earlier line, so a diagnostic could point at the
  wrong place.
- **The formatter accepts a bare carriage return.** A file with a `\r` that is not part of a `\r\n` pair was
  left unformatted ("This is a formatter bug") by `march fmt` and `forge format`. The compiler reads it as a line
  break, and the formatter now does too and writes a newline there. Inside a plain string it is kept.
- **The formatter no longer refuses seven syntax forms.** `march fmt` and `forge format` left a
  file unformatted ("This is a formatter bug") when it used a list comprehension, `spawn` with
  arguments, an atom variant (`:ok`), `import A.{B, c}` with an upper-case name, one attribute
  name with and without a payload, type-variable bounds (`fn f[a : Eq](...)`) or `type T a b` in
  a `sig`. Each now prints as written. `spawn(Worker(a, b))` prints as `spawn(Worker, a, b)`
  (the same program), and `type E = {}` no longer prints as `{  }`.
- **`main` no longer dies at a few thousand levels of recursion.** A compiled program's `main` now has a stack
  limit of 256 MiB (it was 1 MiB, the limit of every green thread), committed as it grows;
  `MARCH_MAIN_STACK_MB` changes it. Tasks and actors keep 1 MiB. See "Stack size" in the parallelism chapter.

- **A syntax error inside `${...}` no longer disturbs the next parse in the same process.** The lexer kept its
  place inside a string interpolation in global state. A parse that stopped there left it set, so the next parse
  (the next file in the language server, the next REPL input) read its first stray `}` as the end of an
  interpolation and lexed the code after it as string text; the error was then reported lines away from the
  brace. Every parse now starts from a clean lexer.

- **A `match` inside a call, on a later line of a match arm, parses.** `foo(match y do ... end)`
  written after another statement in an arm's body was rejected with a syntax error on the next
  line: the parser's token filter handed on `match do y` in place of `match y do`. The same
  mistake could reach a `choose` or a continuation line (`|> f`) in that position.
- **An error names a record type only when the field types match.** A record with the same field names as a
  declared type but other field types was reported under that type's name. A refused `derive Relation` pattern
  now shows the pattern's own type.
- **A call checked before a generic function's definition is now compared with it.** Wrong programs typechecked: in
  `fn b(r, k) do if k == 0 do r + 1 else a(r, k - 1) end end` with a matching `fn a`, `a("s", 3)` was accepted and
  native code added 1 to the string's address. The same went for a function used above its definition from an actor,
  an `impl`, a test, a module-level `let`, a function above such a `let`, or a nested
  module. The error is at the wrong use and names what the definition expects. Uses at several types stay legal, and some that were refused by mistake,
  such as `id(1)` and `id("s")` in one actor handler above `fn id(x) do x end`, are now accepted.
- **Your function can share a name with a ghost function in a nested module you load.** A ghost function
  declared in a nested module of a library file (`mod Lib do mod Box do ghost fn held … end end`) made any
  program with its own top-level `fn held` fail with `ghost_misuse`, reported inside the library file. The name
  check now accepts such a ghost function when every bare `held` of that file is written in a module that
  declares ghost `held`, or in a module nested in one. A sibling module, or the file's own module, that names it
  bare is still refused.
- **Your function can share a name with a ghost function inside a module you load.** A program with its own `date_y` failed with a `ghost_misuse` error reported inside `stdlib/datetime.march`, because the ghost name check compared against the whole program. It now compares against the ghost function's own file, plus globals and builtins.
- **Code in a library, or in a second test file, behaves as it does in the file you build.** Several programs worked
  only at the top level of the entry file:
  - A compiled library's module-level `let` was computed again each time it was read, so `let c = spawn(Counter)` was
    another actor at each use. It is computed once per call of the function that reads it, as in the entry file. A
    `let` whose type is not fully known (`let e = Err("x")`) no longer stops the build with "undefined value".
  - Interpreted, a library's `let` can read a module that is loaded later; it was an unbound variable.
  - A nested module's `Show`, `Eq` and other impls are found from the library's outer module, and so is a constructor
    two modules down (`C.D.Leaf`).
  - Types that share a short name: `Some(1) == Some(1)` was false in the interpreter beside a module's own `type
    Option`, and a compiled library could crash on two types that share a constructor name.
  - Compiled, a library's function with default arguments could only be called by its full path (`Lib.f(1)`). A call
    from the library itself, or through an `alias` or `import`, did not build. `import Lib, only: [f]` was refused.
  - Compiled, `show` of a record with a record in it did not use the library's own `derive Show`, `to_string` of a
    library type inside another printed `Box(1)` for `Box(true)` or `#<tag:0>`, and a derived `==` ignored a
    field's hand-written `Eq`.
  - Compiled, a library function named like a builtin (`fn string_reverse`) was called by the standard library in place
    of the builtin.
  - A submodule can use the name of a module around it (`Outer.f` inside `Outer.Inner`), and a function can use a
    constructor of a module declared further down.
- **Errors in a library's `derive`, `satisfy`, `actor` and `~H` are reported.** An unknown `derive` target, a `derive
  Json` of a type that holds a capability, a `satisfy` without its function, and two actors with one name were errors in
  the entry file and were ignored in a library. They now stop the build, so a dependency with such a mistake is refused.
  Warnings of this kind are shown too.
- **An `impl` method can call a function with default arguments.** Compiled code did not build, and the interpreter
  found only a function declared above the `impl`.
- **`from_json` finds the record type by the fields you read.** `match from_json(j) do Ok(p) -> p.x ...` with several
  types that derive Json was a build error, and the interpreter ran the wrong decoder.
- **A `needs` clause on a function that builds a table of handlers.** `HttpServer.new(80) |> HttpServer.plug(router) |>
  HttpServer.spawn_n(3)` in a function with `needs` was refused (`cap_bound`), because the server calls `router` out
  of a list. It is accepted when every function in the table comes from the function itself.
- **`forge test`: each test file's `setup` and `setup_all` run for its own tests.** The last file's ran for all of
  them. A test file also no longer behaves differently because another one refers to it.
- **`forge toolchain list` no longer stops on a dangling link.** A link under `~/.march/versions`
  whose target is gone ended the command with an internal error. It is skipped now.
- **`march fmt` keeps list patterns in brackets.** A pattern written `["packages", name]` was
  printed back as `Cons("packages", Cons(name, Nil))`, and `[]` as `Nil`, so formatting a router
  rewrote every arm. A list pattern now prints as it was written, in match arms, function heads
  and `let`. A pattern written as `Cons(...)` or `Nil` still prints that way.
- `march --check --reflect-parity` no longer fails on a `ghost fn` whose interpreter run cannot finish at the largest `Int` (a model that recurses once per unit of its argument, such as `Decimal`'s power-of-ten model). Ghost code never runs, so that input is skipped. A function the program runs is still reported.
- `march --check --reflect-parity` no longer reports a false `MISMATCH` (and "this is a compiler bug") for a function that divides or takes a remainder by a divisor near the largest `Int`. The tool's own evaluator overflowed; the logic was right.
- **A record that holds a native array, kept as a field of another record, is now updated in
  place.** Taking `db.st` out of `db` and writing an array inside `st` copied the whole array on
  every call, because the compiler left `db` with the caller. A loop of 200,000 such writes went
  from 23 s to 0.02 s. An array that is a direct field was already handled.
- **Interpreted code in a module runs as fast as in the entry file.** It was about three times slower, because
  every name was searched for in a list. `march test` and `--coverage` gain most: `test_map.march` went from 57 to 12 s.
- **`march repl` starts faster.** Loading a stdlib module into the interpreter compared every
  binding already loaded with every name the module declares, and the stdlib's 2,700 new lemmas
  made that cost about 0.8 s per session. It is a set lookup now. The REPL also hashed the whole
  stdlib twice per start. A warm session that evaluates `1 + 1` takes about 1.25 s, down from
  2.25 s, and less than the 1.5 s it took before the lemmas landed.

- **A `forge.lock` now verifies on both macOS and Linux.** A registry package published from
  macOS carries AppleDouble `._*` entries. Linux extracted them as files and macOS did not, so
  the dependency's tree hash differed, the lock from one platform failed on the other, and
  `forge deps` rewrote it each time. forge no longer extracts or hashes those entries; the hash
  everywhere is the one macOS computed. A lock written on Linux by an older forge stops with a
  message that says so: run `forge deps` once and commit the result. `forge publish` no longer
  packs the entries.

- **The first build on a cold cache is about three times faster.** `march --compile` compiles
  the runtime's C sources once and caches the objects under `~/.march/cache/runtime-objs`. It
  compiled them one after another; it now runs one clang per CPU. On a 4-core machine the first
  build of a small program goes from 20.3 s to 7.0 s. A default dev build paid this in full since
  it started to use a `-O2` runtime; a cold `--opt 0` build goes from 4.2 s to 1.3 s. The objects
  are the same bytes, and builds after the first are unchanged. `MARCH_BUILD_JOBS=N` sets the
  number of jobs (`1` is the old serial build).

- **Killing a parked actor no longer leaks what its handler held (compiled).** An actor killed
  while its handler waited in `receive()` left everything that turn held in memory: its state's
  fields, its bindings, an unanswered reply channel. They are now released. Programs whose
  handlers never call `receive()` compile to the same code as before. On Linux with glibc, a
  program that does gains a run-time dependency on `libgcc_s.so.1`, which a minimal container
  image may lack. Build with `MARCH_UNWIND=off` for the old behaviour. `MARCH_UNWIND=all`
  extends this to caught panics and supervised crashes, for about 10 to 20 percent more code.
- **`WebSocket.abort` no longer loses its Close frame when the handler returns at the same
  moment.** The server's own close could get in before the frame was written, and the client
  saw the connection end without the close code and reason. `abort` now returns `true` only
  if its Close frame went first.

- **Many concurrent `Actor.call`s no longer slow each other down.** Every green thread that
  ended scanned the table of all open calls, so a server whose requests each call an actor
  paid for every other request's call too; a thread with no open call now skips it. Stacks of
  finished threads are kept ready for reuse up to 8 MiB rather than up to 32 stacks. A route
  that makes one call per request served 3 times the requests on one core at 100 concurrent
  streams, and 4.7 times on four cores.

- **Compiled `==` on payload atoms compares List, tuple, record and constructor fields by
  structure.** `:q([1, 2]) == :q([1, 2])` was `false` compiled and `true` interpreted, on
  `--target js` and by hash. Atoms that differ only in the sign of a float zero, which are
  equal, now also hash equal. A `None` whose element type is never fixed prints as `None`
  inside another value, not `nil`, and a Unit payload prints as `()`, not `0`.

- **A compiled match on a type shaped like Option no longer corrupts memory.** For a type of
  your own with one constructor without fields and one with a single field
  (`type Read = Eof | Line(List(String))`), an arm that used up the field and then built a
  one-field value could build it in memory that was already freed: an abort (`RC underflow`),
  a crash or a wrong value. Generic types such as `Option(a)` were not affected.

- **A compiled statement releases the value it throws away.** Calling a function parameter on a
  line of its own (`f(x)`) leaked its result once per call. So did a statement that builds a
  value (`[x]`), one whose branches mix a call with a variable or literal, and a call of a
  function that returns a function. `let _ = f(x)` was never affected.

- Compiled `to_string` and `println` of a payload atom (`:pay(n)`) no longer leak the atom.

- **`HttpClient` sends the port in the `Host` header** when it is not the scheme's default:
  `Host: 127.0.0.1:8080`, was `Host: 127.0.0.1`. This holds for `HttpTransport`,
  `Tls.https_get` and `forge`'s registry client too, and `Http.host_header(req)` gives the
  value. A `Host` header set on a request is now sent in place of the default one, not as a second
  line, and is dropped on a redirect to another origin.

- **`HttpClient` resolves a redirect's `Location` against the request's URL.** A relative one
  was put in the request line as it was and kept the old query: after `/a/b?page=2`,
  `Location: /x?y=1` asked for `/x?y=1?page=2` and `//other.com/x` stayed on the first host. Now
  it follows RFC 9110, and a location in any form that leads to another host, port or scheme
  drops `Authorization`, `Cookie` and `Proxy-Authorization` and is what a module's host scope is
  checked against. A location that is not `http` or `https`, or names no host, is refused with
  `HttpTransportError(Refused(reason))`.
- **`HttpClient` follows only 300, 301, 302, 303, 307 and 308.** A 304 or 305 with a `Location` is
  returned. HEAD stays HEAD after a redirect, and headers that describe a body are dropped with it.
- **`Http.parse_url` reads IPv6 literals**: `http://[::1]:8080/x` has host `[::1]` and port 8080.
  Connecting is still IPv4 only.

- **A request for `http://h/p?` sends `/p?`.** The `?` was dropped from the request line when
  nothing followed it.
- **`Uri.merge` resolves against a base with an empty host.** `x` against `file://` gave
  `file://x`, which makes `x` the host; it is now `file:///x`.

- **When two imports bind one name, compiled code now calls the later import's function**, as
  the typechecker and the interpreter do. `use Json.*` then `use Toml.*` made a bare `parse`
  mean `Json.parse` in a compiled, JS or JIT program. Selectors (`.{f}`, `except:`), private
  members and a nested module's own import over its parent's are honoured the same way
  everywhere. A bare imported name inside an `impl` method no longer fails to compile, and a
  function or `let` typed at the REPL replaces an imported name.

- An `impl` inside a module can call a function of a module nested beside it, or of the module
  around it, in compiled code. `impl Show(T)` calling `T.to_string(x)` looped forever, and a call
  to the enclosing module's function did not compile.

- A compiled program that declares its own type named `CsvRow` no longer crashes in `Csv`'s
  readers. The user's type changed the layout compiled code expected of the stdlib's.

- The first `march --jit` run after installing a new compiler no longer panics with "this call was not resolved by the
  compiler" on `Node.schema_of`, `Node.send` and the other typed remote-message calls.
- The first `march --jit` run after installing a new compiler no longer mistakes a user type
  named like a builtin (`type Option = ...`) for the builtin.

- **REPL: a stdlib error type named in an annotation keeps working after a typed `mod`.**
  `fn f(e : Config.Error)` matching `Config.KeyMissing` was refused with "expected `Error` but
  got `Config.Error`" once a `mod` was typed, and in a session that rebuilt the stdlib cache.

- **`derive` on an `always_linear` or `always_affine` type says why it is refused.** The error
  claimed the type was unknown; it now names the declaration and points to a written `impl`.

- **Editor grammar (tree-sitter): `not p(x)` parses as an operator**, as the compiler reads
  it. It was a syntax error after `if`, and two statements at the start of a block.

- **REPL: every impl in a `:load`ed module can be called.** In the native REPL's compiled
  mode, an impl the module never called itself was reported as an ambiguous interface call.

- **`march test`: a doctest from another file no longer sees the test file's helpers.** A
  helper named like a prelude function (`pfn show`) replaced it inside the doctests of every
  library module the test file loaded.

- **REPL: `derive` and `satisfy` lines typed at the prompt work.** They were accepted and did
  nothing, so the next `compare`, `show`, `hash` or `to_json` said the type had no impl. In
  the native REPL's compiled mode, impls on record types (written or derived) are now found too.

- **An HTTP/2 request must name exactly one host.** One with no host, several `host` fields,
  or a host holding spaces, `/` or `user@` reached the handler; it is now answered 400, as on
  HTTP/1.1. Data still arriving for an upload the server refused no longer draws a reset per
  frame.

- **`Uri.to_string` keeps the `//` of an empty host.** `Uri.parse("////a/b")` printed as
  `//a/b`, whose first segment reads back as the host, and `//:80/x` as `:80/x`. Reading the
  output of `to_string` now gives back the value that was parsed.

- **Stopping a server no longer cuts HTTP/2 answers short.** On SIGTERM each HTTP/2 client is
  told `GOAWAY` at once, and answers in progress are sent in full, within `progress_timeout`
  once the handlers are done. An answer larger than the client's window was cut at 64 KiB, and
  idle clients were dropped without notice.

- **`Yaml.parse` folds line breaks in quoted scalars and reads comments in flow collections.**
  `"one` then `  two"` is `"one two"`, and an empty line between them is a newline; the break and
  the indentation were kept as they were. In a `[...]` or `{...}` over several lines, `# ...` was
  read as an item, a `]` on the line after a quoted item was an error, and a quoted value on the
  line after its key kept its quotes. `- {a: 1}` was read as a mapping with the key `{a`.

- **Compiled: a `fn _ -> ...` lambda passed where a `() -> T` function is expected no longer
  corrupts memory.** `Task.async(fn _ -> work())` calls the lambda with no argument, and the
  lambda released its missing parameter: whatever was left in a register. Such a program could
  abort with "RC underflow", crash, or free a value still in use. The interpreter stopped the
  same call with "arity mismatch: expected 1 args, got 0"; it now runs it too, with `()` for
  the parameter.
- **A library module cannot refer to the program's entry module.** A module loaded by `app.march`
  that called `App.bump(...)` passed `march --check`, then stopped with "unbound variable" or did not
  compile. The reference is now a type error (`entry_module_reference`) in `march --check`,
  `march check`, `forge`, the interpreter, `--jit`, every compile target and the REPL. This covers
  functions, constants, types, constructors, interfaces, actors and nested modules, by any name
  (`App.bump`, bare `bump`, `import App`, `alias App`). **Types and constructors of the entry worked in a library before and are now
  refused too**: move them into a module that both import.
- **Test files are ordinary modules.** `forge test` built them as one program that started from the first
  file, which made that file special: another test file could not use its `let`s, or did not build. The program
  now always starts from an empty main module. One test file's `needs IO.FileRead` no longer has to be
  repeated in the first file. **A test file that relied on another test file's `needs` is now refused**: add the
  missing `needs` line to the file that uses the capability. Property tests are the likely case, because
  `Check.all` needs `IO.Clock` and `IO.Process`.
- **`test/test_helpers.march` is the place for functions that tests share.** `forge test FILE` and `march test
  FILE` load it. With `MARCH_TEST_INTERPRETER=1` or `--coverage`, a helper or another test file needed an
  `import` before its module could be used. See [Testing](docs/tooling.md#functions-that-tests-share).
- **Two test files with the same module name are an error** (`duplicate_test_module`). With `mod Tests` in three
  files, one was skipped without a word. **Two such files could both run before and are now refused**, and so is
  a test file with the name of a module in `lib/`: rename one. A test file named after a stdlib module that
  cannot be replaced (`mod List`) is refused too, as in any other file; it was accepted in the first test file.
- **`Yaml.parse` treats `#` as a comment only after white space.** `url: http://h/p#top` lost
  everything from the `#`, and `- x # note: y` was read as a mapping. Keys such as `a:b` and
  `a#b` work too.
- **`Yaml.parse` reports broken block scalars where they break.** A tab in the indentation of a
  `|` or `>` body, and anything but a comment after the header (`|1 2`, `>#c`, `>= 3`), are
  errors at that place; some were accepted, others failed lines later. A line without a colon
  inside a mapping is an error instead of a key that takes the next line as its value.

- **`Toml.parse` rejects a table or array that is defined twice.** `[t]` a second time (also
  inside one `[[array]]` element), a `[a.b]` or `[[a]]` header into a value written after `=`,
  and a dotted key into a table that has its own header were accepted and merged; TOML forbids
  them. So are `1._5` and `1e_5`: an underscore needs a digit on both sides. A date or a time now
  fails with "dates and times are not supported". Documents with thousands of tables parse much
  faster (8,000 `[[a]]` elements: 10 s to 0.1 s).

- **The REPL names a payload atom and its fields.** `println(:x(1))` printed `<atom>(1)` and
  `:t((1, 2))` printed `= t(#<tag:0>)` in the REPL's JIT; both now print as in the
  interpreter.

- **Atoms work on wasm32, and WASM hashes agree with native.** A `match` on a nullary atom
  always took its default arm on wasm32, `to_string(:ok)` gave `:<atom>`, and two equal
  payload atoms compared unequal, whatever they carried. All now behave as natively, and
  `hash` of an Int, Float, String or Atom gives the native value on WASM. A wasm32 program
  that uses two atoms with the same 32-bit value is a compile error.

- **`HttpTransport.stream_request_on` and `HttpClient.stream_get` work in compiled programs.**
  Every compiled call panicked after sending the request. Both backends now also read a body that
  ends when the server closes, expect no body after HEAD, 204 and 304, and report a malformed
  response. A connection that closes before the whole body arrived is a `RecvError`; a
  `Content-Length` body cut short used to be `Ok`.
- Compiled HTTP and TLS clients no longer leak the host, path, headers and raw response of each
  request.

- A compiled program that declares a type named like a stdlib type the runtime builds
  (`FileError`, `CsvError`, `CallFailure`, `JsonValue`, `WsFrame`, ...) no longer crashes when
  the runtime hands it one of those values. The user type made the stdlib type renumber its
  constructor tags, so a `File.read` error matched against the wrong tag and segfaulted. The
  stdlib type now keeps its tags; only the user's type is renumbered.

- **A plain `GET` to a WebSocket route gets a `400`.** A compiled server closed the
  connection without an answer when a handler called `WebSocket.upgrade` on a request with no
  `Sec-WebSocket-Key`; it now answers `400 Bad Request`, as the interpreter already did.
- **`sleep_ms(n)` waits at least `n` ms.** It read the clock in whole milliseconds, so a
  sleep could end up to 1 ms early; it now ends up to 1 ms late instead.

- **A glob import binds a builtin's name on every backend.** Under `use Json.*`, a bare
  `to_string(v)` called `Json.to_string` interpreted but the generic builtin compiled, on
  `--target js` and in the REPL JIT (`Number(1.5)` instead of `1.5`). The same held for
  `use Toml.*`, `use Yaml.*`, `use BigInt.*` (`negate`) and any import of a function named
  like a builtin. The import now wins everywhere, as the typechecker has it; a later import
  beats an earlier one. Interpolation (`"${x}"`) still calls the builtin.

- **`derive Ord` on a variant type compares constructor payloads.** Values of different
  constructors order by declaration, and two values of the same constructor compare their
  payload fields left to right, the first difference deciding: `compare(B(1, 5), B(1, 6))`
  is `-1`, not `0`, and `List.sort_by(xs, fn (a, b) -> a < b)` orders by payload too.
  `compare` returns `-1`, `0` or `1`, never a constructor-index difference. Code that
  relied on two values of one constructor comparing equal now sees them ordered.
- On wasm32 (`--target wasm32-unknown-unknown`, `wasm32-wasi`), an `Int` outside
  `[-2^30, 2^30)` no longer loses its high bits when it passes through a list, an
  `Option`, a tuple, a generic field or a generic function: such an Int is boxed in the
  32-bit slot, and reads back whole. `string_to_int` there returns `Some` for every Int in
  range instead of `None` past 31 bits. Native targets are unchanged.
- The `missing_impl` error no longer suggests `derive Hash for T` (or Eq, Ord, Show), and no
  longer offers a fix inserting it, when `T` is an `always_linear` or `always_affine` type:
  `derive` is refused there. It suggests `impl Hash(T) do ... end` instead.

- A function that hashes a generic parameter without `when Hash(k)` now gets the constraint
  inferred, so `fn add(m, k) do HashMap.put(m, k, 1) end` called with a key type that has no
  `Hash` is a `--check` error at the call instead of a `--compile` failure. The same holds
  for every `Set` function that hashes an element.

- **A compiled payload atom prints a List, tuple, record or constructor field.** `:q([1, 2])`
  printed `q(#<tag:1>)` and `:o(Some(1))` printed `o(1)`; they now print `q([1, 2])` and
  `o(Some(1))`, as interpreted and on `--target js`. A payload atom hashes its printed form, so
  its compiled `hash` now equals the interpreter's, and `:q([1, 2])` and `:q([3, 4])` no longer
  hash the same.

- Tuples of 6 to 12 components are `Eq` and `Ord` through each component's own impl, on
  every backend. Before, `<` on a 6-tuple was a missing-impl error and `==` on one ignored a
  component's hand-written `Eq`. A 13-tuple or wider still compares structurally.
- `--target js` builds a program that calls `==` (or another interface method) on two
  same-named types from different modules, each with its own impl. It failed with "builtin
  `__march_ifdispatch$...` has no JavaScript-target implementation". If the two types share
  a constructor name, JS cannot tell them apart and the build names both types instead.
- `derive Hash` on a record no longer throws a `RangeError` under `--target js`. A derived
  record hash now masks each step to 48 bits, as the tuple and container impls do, so
  derived record hash values change on every backend.
- Under `--jit` and the JIT REPL, `==` on a `List`, `Option` or `Result` of a type with a
  hand-written `impl Eq`, and on `Decimal`, now calls that impl, as compiled and interpreted
  code do. It compared structurally before (`[Frac(1, 2)] == [Frac(2, 4)]` was `false`).
- **A failed `assert` inside the stdlib names its file `stdlib/<file>`**, not the path the
  compiler found it at, so the report (and the compiled binary's IR) no longer depends on
  where March is installed.
- **Editor highlighting: a string inside `${...}` no longer breaks the tree-sitter parse.**
  `"x: ${Some("b")}"` ended the string at the inner quote and left an error node; the
  grammar now parses interpolations, with the expression inside them highlighted as code.
- **The termination checker no longer certifies a function that loops through a top-level
  value.** A call argument spelled like a pattern component in another arm (`ZEnd -> f(k)`,
  where `k` is the module's `let k = ZEnd`) was trusted as a smaller value, so `f(ZEnd)`
  calling itself for ever was certified `structural`, and an `@[measure]` of that shape
  passed its gate. Such a name is no longer trusted.
- A local generic `fn` called at several types is compiled once per type. The compiled program used the first call's type for every call, so `show(Meters(1))` then `show("s")` printed `Meters(<bits>)`; a body that matched on the argument read it at the wrong type.
- A built-in interface method bound to a name (`let f = show`) and called through it compiles. It failed at link time (`use of undefined value '@show'`); `f(3)` now prints `3` compiled and with `--target js`, where JS printed `()`.
- The JIT REPL no longer crashes when a zero-argument fn declared at the prompt is called a second time (`fn k() do 5 end`, then `k()` twice): the first call released the fn's closure.
- The JIT REPL uses an `impl` typed at the prompt, and an `impl` inside a `:load`ed module. The first was ignored (`show(Mine(2))` printed the structural `Mine(2)`), the second was an "ambiguous interface-method call".
- **String interpolation works in a module that glob-imports a `to_string`.** Under `use Json.*`,
  `use Toml.*` or `use Yaml.*` every `"${x}"` of a non-JSON value failed to typecheck ("expected
  `TomlValue` but got `String` ... argument #1 of `to_string`"): the hole called whatever
  `to_string` was in scope. It now always calls the builtin (a type's `impl Show` still prints
  it), interpreted, compiled and on the JS target. A module's own `fn to_string` no longer takes
  over its interpolations either.
- **`use` of a stdlib submodule nested inside a stdlib file works.** `use Compress.Gzip`,
  `use CRDT.GCounter.*` and the like failed with ``Module `Compress.Gzip` not found``; the
  qualified call worked. A user file at that path still wins. A dotted `use A.B` followed by
  `B.f()` also failed when compiled (`B.f` "is not a function in scope"), and when interpreted
  for a top-level `mod A.B` in its own file ("unbound variable"); both now run.
- **A panic in a channel callback ends that channel, not the server.** A `Channel.handler`
  callback that panicked took down every connection of a `ChannelSocket` server. Now the
  client gets `error` on the topic (a join gets reply "error", reason "crashed"), the topic
  is no longer joined, the panic is logged with `Logger.error`, and the server keeps serving.
- **`Actor.cast` and `actor_cast` take a `Pid`.** They accepted any value as the target, so an
  `Int` "pid" typechecked; compiled, the runtime used it as a pointer and the program crashed
  (SIGSEGV or SIGBUS), interpreted it was a run-time error. A non-pid target is now a type
  error. The stdlib senders that keep pids as `Int` (`Channel.push` / `broadcast` /
  `broadcast_from`, `ChannelServer.apply_result` / `handle_broadcast*`, `PubSub.broadcast_to`
  and `*_in_shard`, `Presence.track` / `untrack*`) no longer crash: an unknown pid is dead and
  the message is not sent. `Channel.push` now reaches the client through the socket's channel
  process.
- Compiled `record_get(r, k) == Some(None)` no longer segfaults. Since the `Some(None)` niche fix (b63216221), a call site typed `Option(Option(_))` read `record_get`'s niche-encoded answer as a boxed cell; it is now re-wrapped as `None` / `Some(v)` there.
- The capture checker no longer rejects a `needs c` closure that calls the typed `Actor.call` ("reaches `IO`"). A generic call whose argument holds no capability now binds the type variables nested in the parameter type, not only a whole-type variable.
- **`Yaml.parse` reads CRLF input where a key opens a nested collection.** `k:` followed by
  `\r\n` and an indented map or a `- ` list failed with "unexpected content after the
  document"; only `\n` worked.
- **`use Yaml.*`, `use Toml.*` and 83 other stdlib imports resolve in a plain `march` run.**
  They failed with ``Module `Yaml` not found (looked for `yaml.march` in the source
  directory)`` unless a same-named file happened to sit beside the program; the compiler
  recognised only a hand-kept list of 58 stdlib modules. It now recognises every module
  `stdlib/` declares (`UUID`, `Xml`, `Msgpack`, `Deque`, `Js.Dom`, …). A user module that
  shares one of those names (`Parser`, `Node`, `Task`, …) still loads from the user's file,
  as before.
- **`Regex.find_all`, `replace_all` and `split` run in linear time.** Each match scanned on
  to the end of the input, so the three were quadratic: 34 KB took 1.5 to 2.8 s and 1 MB did
  not finish. The search now stops once no live state can still change the match; 1 MB
  takes about 0.2 s compiled. Results are unchanged.
- **A Vault holding `None` reads back `Some(None)` when compiled.** Compiled code read a
  stored value whose machine word is null (`None`, or `Dot` in `Dot | Circle(Int)`) as a
  missing key: `Vault.get` gave `None`, `Vault.has` gave `false`, `Vault.all` left the
  entry out and `Vault.update` skipped it. The interpreter was right; both now agree.
- **Compiled code no longer frees a stack value it stored in a Vault.** A constructor
  value stored with `Vault.set` (or `set_ttl`, `put_new`, `push_capped`, `ns_set`), even a
  plain `Vault.set(v, "x", Blue)`, could be placed on the stack, so the table kept a stack
  address; the next `Vault.update`, `drop` or `put` of that key aborted ("pointer being
  freed was not allocated").
- **`forge deps` works when a `[patch]` or git dep replaces a package that another dep
  asks the registry for.** With `[patch.depot]` pinning depot to a git rev while conduit
  asks the registry for `depot = "0.4.1"`, forge still solved the registry request, put the
  pin in the solution as version 0.0.0, and stopped with "depot 0.0.0: no checksum in
  registry metadata". A pinned package now satisfies registry requests for it.
- **`Toml.to_string` and `Yaml.to_string` write floats that read back exactly.** They wrote
  about 12 significant digits, so `0.1 +. 0.2` became `0.3`. Floats now use the shortest
  text that parses back to the same value, and `-0.0`, NaN and the infinities are kept.
  `Yaml.parse` reads the core schema's `.inf`, `-.inf` and `.nan` (any of their three
  spellings) as floats.
- **`Toml.parse` keeps every element of nested arrays of tables.** `[[a]]` then `[[a.b]]`
  lost all but the last `a`, and `[a.b]` inside an array of tables was a type conflict;
  both now parse. `[a]` then `[[a]]` silently replaced the table; it is now an error.
- **`Toml.parse` returns an error for numbers out of range and bad exponents.** An integer
  past the Int range aborted with an overflow panic; it is an error now. `1e` and `1.` parsed
  as `0.0` and `007` as `7`; all three are errors. `1E-2`, `+nan` and
  `10000000000000000000.5` now parse, and `-0.0` keeps its sign.
- **`Toml.parse` accepts a comment after a value.** `a = 1 # c` followed directly by another
  key or a `[table]` header failed with `unexpected 'b' after value`; it parsed only when a
  blank line came next. The comment now ends at the line break.
- **`Path.strip_extension` keeps the directory as written.** `/a.txt` gave `//a`, `..` gave
  `.`, and `a.` lost its dot. It now cuts only the extension that `Path.extension` reports.
- **`Uri.parse` reads IPv6 hosts and rejects bad ports.** `http://[::1]:8080/x` has host
  `[::1]` and port 8080. A port must be 1 to 5 digits up to 65535, so `h:-80` is no longer
  port -80.
- **`Regex` class escapes work inside brackets.** `[\d.]+`, `[^\s]+` and `[\w-]+` treated
  `\d`, `\s` and `\w` as the letters `d`, `s` and `w`. They now mean digit, space and word
  character, as outside a class, and `\D`, `\W` and `\S` work inside a class too.
- **`Regex` matches whole UTF-8 characters.** `.` and `[^a]` consumed one byte of `é`, so
  `find_all(".", "é")` returned two invalid strings and `é+` repeated only the last byte.
  Literals and class ranges such as `[à-é]` now work by codepoint. Offsets are still bytes,
  and `\d`, `\w`, `\s` and case-insensitive matching are still ASCII-only. Bytes that are
  not valid UTF-8 (including overlong forms and surrogates) still match one at a time, and
  only as themselves: `\xE9` alone no longer matches `é`.
  - Changed: a byte range such as `[\x80-\xff]` now matches only stray invalid bytes, not
    the bytes of valid characters such as `€`. Use `[^\x00-\x7f]` for any non-ASCII
    character.
- **`Xml.parse` decodes character references.** `&#65;` and `&#x42;` were read as `?`.
  Other unknown entities such as `&nbsp;`, and references to characters XML forbids (`&#1;`,
  `&#xFFFE;`), are now errors rather than `?`. Comments and
  processing instructions after the root element are allowed. Elements may nest at most 512
  levels, as in `Json`, so a deep document can no longer crash a compiled `Xml.to_string`.
- **`Yaml.parse` no longer drops what it cannot read.** A sequence at its key's own indent
  (`a:` then `- 1`), a nested `- - 1`, and a block after `key: # comment` are now parsed.
  Leftover content, a second `---` document and block scalars (`|`, `>`) are errors, where
  they used to be silently dropped. A `...` line ends the document, and comments may come
  before the leading `---`.
- **`Stats.covariance`, `correlation` and `linear_regression` keep precision.** On data
  far from zero (`[1000000001.0, 1000000002.0, 1000000003.0]`) covariance was 0 and the
  other two panicked; they now centre on the means as `variance` does. `correlation` stays
  in [-1, 1], and a constant list still panics "zero standard deviation".
- **`Stats.quantile(_, _, ClosestObservation)` is Hyndman-Fan type 3.** It picked the
  next observation up; the median of `[1.0, 2.0, 3.0, 4.0, 5.0]` is now 2.0, as in R.
- **`DateTime` handles years below 1.** Year 0 is a leap year and earlier years follow the
  proleptic Gregorian calendar, so 0000-12-31 is one day before 0001-01-01 (it had the
  same timestamp) and timestamps round-trip. Year -1 formats as `-0001`.
- **`DateTime.parse` and `parse_offset` require digits in digit fields.** Input such as
  `"+024-01-15"` or `"2024-+1-+5"` was accepted; it is now an `Err`.
- **`DateTime.local_format` honours `%%` before `%z`, `%:z` and `%Z`.** `"%%z"` gave the
  offset instead of the text `%z`.
- **`BigInt.from_int` accepts the minimum Int.** `BigInt.from_int(int_min_value())`
  panicked with "attempt to subtract with overflow"; it now gives `-4611686018427387904`.
- **`Decimal` works at scales 16 to 18.** `add`, `sub`, `compare`, `div`, `div_round` and
  `round` panicked with "attempt to multiply with overflow" when a scale reached 16, though
  the result fit; `Decimal.add(1, 0.0000000000000001)` now gives `1.0000000000000001`.
- **`Decimal.parse` returns `None` for a coefficient too large for an Int.** It returned
  `Some(0)` for input such as `"4611686018427387904"` or `"0.12345678901234567890"`.
  `Decimal.from_string` still gives zero for such input, as its doc now says.
- **`List` and `Range` work up to the Int limits.** `List.nth_opt` with a very negative
  index, `List.range` starting at `int_min_value()`, `List.range_step`, `Range.to_list`
  and `Range.each` ending near `int_max_value()` or `int_min_value()`, and
  `Range.contains`, `first`, `last` and `size` on a range that reaches an Int limit
  stopped with "attempt to add/subtract with overflow". They now return the right
  answer; `Range.size` still panics when the size itself does not fit in an Int.
- **`Hamt.remove` no longer makes a different key unreachable.** When removing a key left
  one survivor among keys whose hashes agree on the low 35 bits (for instance `0` and
  `2^61` with an identity hash), `Hamt.get` could no longer find the survivor and `size`
  disagreed with what a lookup showed; inserting it again made a duplicate entry. `Map`
  and `HashMap` were not affected.
- **`trim`, nested-string escapes, codepoints, `repeat` and `int_pow` agree everywhere.**
  `String.trim` strips only space, tab, LF and CR (the interpreter and JS also took form
  feed; JS took Unicode spaces). A String inside a container prints control bytes as
  `\xNN` compiled and in JS, as interpreted. `String.to_codepoints` returns invalid UTF-8
  byte by byte instead of negative or merged values, also on `--target js`.
  `String.repeat("", n)` returns at once; a result too large to build is "string too
  large" or "out of memory" alike in both modes (the interpreter crashed). Interpreted
  `int_pow` no longer loops per unit of the exponent; on `--target js` it wraps like
  native, throws a RangeError past 2^53 and panics on a negative exponent.
- **`Csv` reads the same rows interpreted and compiled.** Compiled, a `"` inside a field
  opened a quoted field (swallowing the rest of the file), a lone `""` was dropped and a
  field was cut at 65,535 bytes; interpreted, the byte after a bare CR joined the previous
  row. A delimiter that is not exactly one byte is now `Err(CsvParseError(..))`.
- **Compiled `Base64.decode` rejects bad length and padding.** It returned `Ok` for
  `"A"`, unpadded `"AB"`, `"AB=C"` and `"AA==AAAA"`, stopping at the first `=`; now, as
  interpreted, the length must be a multiple of 4 and `=` may only end the input.
- **`string_to_int` (and `String.to_int`) reads one decimal grammar everywhere.** The
  whole string must be an optional `+` or `-` and then digits. The interpreter also took
  `0x`/`0o`/`0b` prefixes and `_` separators, compiled code skipped leading whitespace and
  stopped at an embedded NUL byte, and `--target js` trimmed spaces and rejected `+5`,
  `007` and `-0`. `Yaml.parse` now reads `0x1F` and `0o17` as `YInt` and `.inf`, `-.inf`,
  `.nan` as `YFloat` in both modes, while `1_000`, `0b101`, `inf` and `infinity` stay
  strings; `Yaml.to_string` writes a non-finite float as `.inf`, `-.inf` or `.nan`.
- **`forge deps` installs a git dependency's own dependencies when another version of it
  is cached.** With two commits of a git dep in `~/.march/cas/deps`, forge could not tell
  which one to read, and skipped that dep's dependencies without a warning, so `forge.lock`
  left them out and `forge build --frozen` then failed with `Module ... not found`. It
  now reads the commit it just installed.
- **`Compress.Brotli.decode` decodes data that compressed well.** Data that had shrunk
  more than about 8x failed with `InvalidInput`. `Compress.Zstd.decode` had the same fault
  past about 4x, for frames that do not record their size (what streaming encoders write).
  Output over the 256 MB cap is now `InsufficientOutput` in both cases, as documented.
  Compiled and interpreted programs were both affected.
- **`march check APP LIB` accepts an import of a module that another listed file declares.**
  Since 0.10.0 `march check` reports unresolved imports, and it reported one when `APP`
  imported a module from `LIB` that `APP`'s own search path could not find, though `LIB` was
  in the same check (`Module `X` not found`). A module declared by any listed file now
  counts as found; an import of a module that no listed file and no search-path file
  declares is still an error.
- **`RingBuf.pop`, `get`, `peek_oldest` and `peek_newest` work for every element type when compiled.** With `Float` elements no `match` arm matched the result; with `Option(Int)` elements, or a type like `Dot | Circle(Int)`, the program crashed. A stored `None`, `()` or `Dot` now comes back as `Some(None)`, `Some(())` or `Some(Dot)`, not as an empty buffer. The interpreter was already right.
- **`RingBuf.make` refuses a capacity too large to allocate instead of corrupting memory.** `RingBuf.make(2305843009213693952)` (2^61) or larger now stops with `ring_buf_make: capacity too large (allocation overflow)`, compiled and interpreted. Before, the compiled program crashed or reported an RC underflow at the first push, and the interpreter died with an OCaml `Invalid_argument`.
- **`Some(None)` no longer crashes when compiled if the inner type is never pinned down.** `Option.is_some(Some(None))` segfaulted compiled, and so did `Option.is_none`, `to_list`, `unwrap_or` and `zip` on it, `Option.is_some(Some(Some(None)))`, and `Array.get(Array.from_list([Some(None)]), 0)`. Giving the inner `None` a type (`let n : Option(Int) = None`) avoided it. The interpreter and `--target js` were already right.
- **Curried callbacks return the right value when compiled.** `Enum.fold([1.5, 2.5, 10.0], 0.0, fn acc -> fn x -> acc +. x)` gave `10.` compiled instead of `14.`, and `Enum.reduce` and `Hamt.fold` with a Float accumulator were wrong in the same way. Only a callback called from a local function inside another function, as `Enum.fold` does, was affected: when that local function applied the callback to fewer arguments than it takes (`let g = f(acc)`) and returned a Float, the result was wrong, and an Int callback called that way was wrong too. Your own fold is affected only if it is written the same way, with a local helper function; a top-level function that calls its callback directly was always right. The interpreter and `--target js` were already right.
- **Compiled `==` and `!=` use the type's own `impl Eq`.** A compiled program compared
  two values field by field even when the type had a hand-written `Eq` impl, so
  `Frac(1, 2) == Frac(2, 4)` and `Decimal.from_string("1.0") == Decimal.from_string("1.00")`
  were `false` compiled and `true` interpreted, directly, through a generic `when Eq(t)`
  function, inside `Option`, `Result`, a list or a derived wrapper, and in `List.member`.
  They now call the impl compiled and with `--target js`, as the interpreter does.
  `--jit` still compares some containers structurally: a stdlib type such as `Decimal`,
  and a list, `Option` or `Result` of any type. Comparing a tuple of 2 to 5 components
  used the components' own `Eq` impls on no backend; it does now (the prelude gains
  `impl Eq` for 2- to 5-tuples). A tuple of 6 or more components still compares
  structurally on every backend. Types whose `Eq` is derived, or that have none, keep
  the fast structural compare. An impl that compares its own type with `==`
  (`fn eq(a, b) do a == b end`) or calls `eq` on its own two parameters
  (`fn eq(x, y) do eq(x, y) end`) now loops forever at 100% CPU compiled and with
  `--target js`, as it already did interpreted: compare the fields, or use `derive Eq`.
- **`==` on long lists no longer overflows the stack.** Comparing two lists of more than
  about 50,000 elements crashed a compiled program (SIGBUS in the stack guard page) and
  threw `RangeError` with `--target js`. Both now walk a list's tail in a loop, as does
  any type whose last constructor field is the type itself.
- **Tuples, lists, options, results, atoms and `()` work as `Map` and `HashMap` keys when compiled.** `HashMap.from_list([([1, 2], "a")])`, `Enum.uniq([(1, 2), (2, 1)])`, `Enum.uniq([:a, :b, :a])` and a `Map` with `(Int, Int)` keys ran interpreted but failed to compile (no `Hash` implementation for `List`, or an ambiguous call to `hash`); so did `Enum.uniq_by` and `Enum.frequencies`. `hash` now works on 2- to 5-tuples, `List`, `Option` and `Result` whose parts have `Hash`, and on `Atom` and `()`, with the same value interpreted and compiled, and a long list hashes without growing the stack. The `Map` and `HashMap` functions that hash a key, and `Enum.uniq`, `uniq_by`, `frequencies` and `frequencies_ord`, now require `Hash` of the key (`when Hash(k)`): a key type with no `Hash` is reported at `--check` (`` `Point` does not implement interface `Hash`. ``, with a `derive Hash` fix) instead of failing at `--compile`. **This rejects programs that only ran interpreted before**: add `derive Hash for T` to the key type.
- **`0.0` and `-0.0` hash the same.** They are `==`, but their hashes differed, so `HashMap.get(m, -0.0)` missed an entry stored under `0.0` and `Enum.uniq([0.0, -0.0])` kept both. Interpreted, compiled and `--target js`. Other `Float` hashes are unchanged.
- **`--target js` prints `-0.0` as `-0.`**, as the interpreter and a compiled program do, not `0.`.

### Changed

- `CRDT.ORSet` stores each element with its tags in a private constructor where it used a
  pair, and its loops are named functions where they were closures. Nothing a program can
  observe changes (same results, same order of `elements`).

- **`forge cluster keygen`, `cert` and `revoke` run in March**, in `forge-march`, unless `--deliver` is given.
- **`forge hot-reload keygen`, `show-pubkey`, `use-key` and `init` run in March**, in `forge-march`.
- **`forge observe REQUEST` (signed requests too), `forge top`, `forge status` and `forge diagnose` run in March**, in `forge-march`. What they
  print is the same. When a node's answer is not JSON, the end of the error message has other words.
- **`forge deploy --plan` decides and prints its plan in March**, in `forge-march`, for an environment reached by ssh.
  The plan is the same text as before, and deploying itself has not changed.
- **`Map.int_cmp` and `Map.str_cmp` have parameter types.** They were untyped and compared through
  `Ord`, so `Map.str_cmp` also accepted keys of another type. `int_cmp` now takes `Int` and
  `str_cmp` takes `String`, as their names and docs said. A map with another key type needs its
  own comparator (`fn a -> fn b -> a < b`).

- **`Map.entries` and `Map.to_list` build their list in one pass**, without a closure and without
  reversing it. Same entries, same order. The lemmas `Map.entries_in_fold_order` and
  `Map.to_list_in_fold_order`, which described the old code, are replaced by
  `Map.fold_over_entries`.
- **`forge lint` runs a linter written in March**, on the parser written in March, inside `forge-march`. The
  OCaml linter still runs when that program is missing.
- **`forge topology check`, `export` and `gen` run in March**, in `forge-march`, and so does the topology check that
  `forge build` and `forge run FILE` start with. They print and write the same as before.
- **`Map`, `Set` and `HashMap` run a little faster.** They share `Hamt`'s bitmap and child-list
  helpers instead of each keeping a copy (about 13% less time on an insert, look up and remove
  benchmark at `--opt 2`).
- **A build proves and generates code at the same time.** On a machine with 4 or more CPUs the
  compiler runs the refinement proofs in a second process beside lowering, emission and clang, and
  waits for them before the link; `march check` runs them beside its capability check. What they
  print, the exit status and the binary are the same. On forgepm (4 cores) `forge build` after a
  one-line edit took 20.7 s instead of 25.2 s, with 1.4 times the peak memory.
  `MARCH_PROOF_OVERLAP=0` turns it off.
- **`{ r with field: v }` updates the record in place when nothing else holds it.** It used to copy the
  whole record every time. `@[no_alloc]` now accepts such an update.
- **A `match` on string literals is faster.** Compiled code switches on the length and compares the
  bytes inline, where it called the runtime once per arm.
- **`forge outdated`, `forge deps`, `forge add`, `forge toolchain install`, `forge upgrade` and the archive
  commands (`forge install`, `uninstall`, `archives`, `update`, `verify`) run in March**, in `forge-march`. Same output, exit status and files.
  Commands that check dependencies first now also download a damaged package in March, and work out the flags
  for C code and Rust crates there.
- **`forge deps` writes `forge.lock` in a fixed order**: packages as they are found, then registry
  packages by name. The order used to be that of an internal table. The first run may move entries; what
  they say does not change.
- **Typechecking is faster.** The capability check at the end of every typecheck now goes over the program once
  instead of repeatedly. On a large application (forgepm) the typecheck takes 3.3 seconds instead of 3.7; on a
  one-line program, 0.08 seconds instead of 0.15.
- **`forge bench` runs in March**, in `forge-march`, after the dependency preflight and the FFI step, which stay
  in OCaml. Same output, exit status and files. It times with a clock that cannot be set back. A file named
  `bench` is no longer an internal error.
- **Builds compile faster after an edit.** On a large application (forgepm, 4 cores) `forge build` after a
  one-line edit takes about 4 seconds less, 15%. The optimiser no longer revisits functions it has finished, and
  a project that grants its dependencies capabilities no longer lowers the whole standard library only to drop
  most of it. The compiled programs are the same, byte for byte.
- **Working out which arguments a function borrows is about three times faster**: 0.5 seconds less for every
  build of a large application (forgepm, 4 cores), cold builds included. The compiled programs are the same.
- **Dev builds are no longer hot-reload builds.** In a project with a `[hot-reload]` section, `forge build`,
  `forge run --compiled` and `forge watch` now leave hot reload out, so they compile less code.
  `forge build --release`, `forge release build` and `forge deploy` keep it. If you deploy a debug binary and
  patch it with `forge deploy hot`, build it with `forge build --hot-reload`.
- **`forge build` starts in March.** The lockfile and toolchain checks, the preprocessors and the npm packages of a
  JavaScript build run in `forge-march` now, and preprocessors run in the order of the file names on every machine.
  Tools' tasks (`forge TOOL.TASK`), `forge doc` and `forge notebook` run there too.
- **`forge search`, `forge refactor`, `forge refine` and all of `forge facts` run in March**, with the compiler of the toolchain your project pins.
- **`forge lint` says where a file stops parsing.** A file that does not parse is reported at the place where the parser stopped, not at line 1.
- **`forge watch`, `forge release tag` and `forge run --compiled` run in March**, except for an app with a
  topology.toml. Ctrl-C ends `forge watch` also while a test or a program runs.
- **`forge test` and `forge interactive` run in March**, in `forge-march`, after the preprocessors, the
  dependency preflight and the FFI step, which stay in OCaml. Same output, exit status and files. When a
  project has both a grant that cannot be placed and an FFI step that fails, the FFI error comes first.
- **`forge audit` runs in March**, in `forge-march`: the plain audit, `--record`, `--inferred` and
  `--allow-unanalyzable`. Same output, same exit status, same `forge.caps.lock`, and the same
  `.forge/audit-cache`. It reads each dependency's `needs` with the project's toolchain
  (`march caps --declared`); with a toolchain from before that command, or `FORGE_MARCH_BIN=off`, forge
  runs the OCaml audit as before. `--why`, `--laws` and `--release` are unchanged.
- **`forge build` compiles through `forge-march`.** The checks and preparation before the compile stay
  in OCaml; the compile, the check of the other files beside it, the summary and the islands run in
  March. So do the builds `forge run --compiled`, `forge watch`, release and deploy make. Same output
  and same files. `FORGE_MARCH_BIN=off` runs the OCaml code.
- **`forge run` (interpreted) and `forge compile` run in March**, in `forge-march`. `forge run` keeps
  its first part in OCaml (the toolchain install, the dependency preflight, the FFI build, and every
  `--compiled` or topology run); the program then finds the entry and the library path and runs the
  interpreter with its own stdin, stdout and stderr. Same output and exit status.
  `FORGE_MARCH_BIN=off` runs the OCaml code.
- **`forge check` runs in March**, in `forge-march`, after its dependency preflight (which stays in
  OCaml). Same output, same exit status, and the same check cache: a check passed by one is a cache
  hit for the other. `FORGE_MARCH_BIN=off` runs the OCaml code.
- **`forge clean` and `forge version`, run in March, show what rm and git print as they print it.**
  The March program used to collect a child's output and print it when the child had ended; it now
  gives the child its own stdout and stderr (`Process.run_inherit`), as the OCaml code does.

- **`forge format` runs in March.** `forge format` now formats with
  a formatter written in March (`selfhost/format.march`, on the parser written in March), inside the
  `forge-march` program. The output, the messages and the files left on disk are the same as before;
  `FORGE_MARCH_BIN=off` runs the OCaml code. `march fmt` and the language server still use the OCaml
  formatter.
- **A project's dependencies are typechecked once.** A build of a project that has dependencies used to
  typecheck every dependency module again on each build. The compiler now keeps the result of that check and,
  from the third build on, typechecks only the project's own modules; what it accepts, rejects and prints is
  the same, dependency warnings included. On a 230-module application with nine dependencies this takes about
  2 s off the compile and about 3 s off `march check`. The result is kept under `~/.march/cas/tclayers-v1/`
  (`forge clean --cas` removes it) and is made again when a dependency's source, the dependency order, a
  compiler flag or the compiler changes. `MARCH_TYPECHECK_LAYERS=0` turns it off, and
  `MARCH_TYPECHECK_LAYERS=verify` also runs the whole typecheck and stops if the two differ.
- **`Datalog.add` and `Datalog.retract` are incremental for every program.** With `not` or a lattice column they
  used to evaluate everything again. Now only the relations a change reaches are worked out again.
- **`Decimal` and `Msgpack` ghost functions lost their `_dec` and `_mp` suffixes.** `Decimal.ten_pow_dec`, `scaled_to_dec`, `common_scale_dec`, `order_of_dec`, `round_error_dec` and `half_up_error_dec` are now `ten_pow`, `scaled_to`, `common_scale`, `order_of`, `round_error` and `half_up_error`. The suffixes only worked around the ghost name check, which is fixed. A refinement that names one of them needs the new name.
- **A `~dl"..."` literal is built once.** The program a rule literal stands for used to be parsed and compiled
  again each time the literal was evaluated, which costs about as much as running it over a few facts. It is now
  built at the first evaluation and reused, in compiled code (safely across threads) and in the interpreter, so a
  function that returns a literal is cheap to call in a loop. `--target js` and wasm are unchanged. Each literal
  becomes a private function named `$dl0`, `$dl1`, ...; the name shows up in the output of `march facts`.
  A relation declared later in a module than a literal that reads it is also now found reliably.

- **`forge tree` and `forge why` run in March.** A forge built from this repository with `dune build`
  now runs these two commands in a program written in March, `forge-march`, which sits next to the forge
  executable. forge still reads the command line and the output is the same, byte for byte.
  `FORGE_MARCH_BIN=off` runs the OCaml code, `FORGE_MARCH_BIN=PATH` picks another program, and
  `FORGE_MARCH_TRACE=1` says which one runs. Release archives do not carry the program yet, so they
  keep running the OCaml code.
- **`forge new` runs in March**, in `forge-march`: the same files, the same repository, the same
  messages. The OCaml code stays as the fallback.
- **`forge toolchain list`, `which`, `pin` and `uninstall` run in March**, in `forge-march`, with the
  same output, exit status and files as the OCaml code, which stays as the fallback. `forge toolchain
  install`, `use` and `list --remote` are unchanged.
- **`forge licenses`, `forge clean`, `forge version` and `forge init` run in March.** A forge built
  from this repository now runs six commands in `forge-march`. What they print, the exit status and
  the warnings are the same, byte for byte; `forge clean` removes the same files, `forge version`
  leaves the same manifest, commit and tag, and `FORGE_MARCH_BIN=off` still runs the OCaml code.
- **Dev builds of larger programs compile in parallel.** A dev build (`forge build`, `forge test`,
  `march --compile` without `--release`) is now emitted as several LLVM units, each compiled by
  its own `clang -c`, side by side. The count is one unit per 2,500 of program size (8 per function
  plus its IR expression nodes), at most 8; a program under 5,000 stays one unit and builds as
  before. On forgepm (4 cores) a `forge build` after a body edit went from 44.1 s to 38.6 s and a
  `forge test` from 58.4 s to 39.0 s; the clang step went from 12.5 s to 3.2 s.
  `--hot-reload` server builds split too. `MARCH_UNITS=1` turns the split off; release builds,
  `--debug-info`, `--rc-trace`, `--compile-so` patches and WASM/JS targets always build one unit,
  and `--emit-llvm` alone still writes one file. A split build leaves `<file>.u<k>.ll` beside
  `<file>.ll`.

- **A dev build's LLVM IR names are numbered per function.** Below `-O2`, registers and labels
  restart in every function, and a `--hot-reload` server build numbers the compiler's own
  temporaries per function too, as other dev builds already did. Under the experimental
  `MARCH_UNITS` split, a hot-reload call site reads its slot id from a constant in the shared
  unit. Together: an edit to one function no longer changes the IR text of units it is not in
  (on a 235-unit application, a one-call edit changed 201 units and now changes 2). Release
  builds emit the same IR as before.

- **Programs that depend on a library with `@[decreases]` functions are checked once, not twice.** A
  termination metric that follows from the guards around the recursive call is now proved before the
  rest of the check. It used to be proved at the end, and the whole program was then checked again.
  On the forgepm application (4 cores) the refinement stage of a compile after an edit drops from
  9.3 s to 5.2 s, and `march check` from 21.5 s to 17.8 s. No diagnostic changes.
- **Refinement checking analyses reflection once per pass.** The checker decided which
  functions are reflected twice in each pass (once assuming every missing termination proof,
  to know which proofs to look for, and once for real), and the two runs repeated the same walk
  over the whole program. They now share everything that does not depend on a termination
  certificate. A scan of every call site per lambda of a specialised call is also gone, and the
  function a call name refers to is looked up once per module scope. On the
  forgepm application (4 cores) the refinement stage of a compile after an edit drops from
  9.1 s to 7.4 s (1.6 s less, median of six alternating runs) and `march check` by about 1.8 s.
  Diagnostics are unchanged.
- **Recursion that is not in tail position is reported in a library's functions too** (`non_tail_recursion`). They got
  no report at all. In a library it is always a warning, also for unbounded recursion, which is an error in the file
  you build. Use an accumulator, or `@[no_warn_recursion]` on a function whose depth is bounded.
- **Refinement checking does less repeated work on large programs.** The second pass of a
  two-pass check (see the next entry) no longer evaluates the program again to reduce
  `@[by_reduction]` lemmas it already reduced, and several lookups that scanned the whole
  program per question are indexes: which datatype owns a constructor, which definition a
  name in a recursive function refers to, which files a lemma depends on, which `use` applies
  to a call. On the forgepm application (4 cores) the refinement stage of a compile after an
  edit drops from 8.9 s to 5.9 s, the compile from 34.3 s to 30.5 s, and `march check` by
  about 4 s (23.2 s to 19.7 s). Diagnostics are unchanged. `MARCH_REFINE_PROF=1` prints where
  the stage spends its time.
- **Refinement checking is faster on programs that are checked in two passes.** A reflected
  function whose termination metric is proved late (for example a `@[decreases]` function in
  a dependency such as bastion) makes the checker run its pass twice. The second pass now
  reuses the termination graph and the interpreter environment of the first, and two
  per-query scans are gone. On the forgepm application the refinement stage of a compile
  after an edit drops from 7.9 s to 4.7 s, and `march check` from 15.9 s to 12.4 s.
  Diagnostics are unchanged.

- **`march repl`, `march run` and `march test` start faster.** Loading a module in the
  interpreter compared every inherited binding with every name the module declares. It is a
  set lookup now: a warm `march repl` session starts in 0.9 s, down from 1.75 s.

- **Compiles of large programs are faster again.** The pass that plans cleanup for a handler killed
  in `receive()` (new in this cycle) analysed every function of the program several times, also in
  a program where no call can be skipped that way. It now looks only at the functions that can need
  cleanup and the functions they call. On a large web application this takes 1.3 to 1.5 s off
  every compile. `--timings` shows the pass as its own line, `unwind`.

- **Less hashing in every compile.** Besides the cache key, the compiler hashed every function up
  to three more times for two features: remote calls between nodes and hot reload. A program that
  uses neither now skips that work, and one that does reuses the hashes it already has. On a large
  web application this takes 0.3 s off a `forge build` compile and 0.8 s off a `forge test`
  compile. No cache key, hot-reload manifest or emitted code changes. `--timings` shows what is
  left as its own line, `hash-tables`.

- **Hot-reload builds compile faster.** A `--hot-reload` build (every `forge build` of an app
  that deploys hot) now drops the code that neither an entry point nor a hot-reload slot can
  reach before reference counting, as other builds already did, instead of carrying the whole
  standard library through it. On `examples/topology_app` the compile is about 15% faster
  (the middle-end about 30%). The `.hcr_manifest` lists only the functions that are kept,
  and a node and its `--compile-so` patch keep the same ones. `--disable-pass dce-early`
  turns it off.
- **Breaking: modules are typechecked in dependency order, and a call checked before its
  callee's module is now checked against the callee's real type.** Before, a function whose
  module happened to be checked after one of its callers was seen there as an unconstrained
  placeholder, so the caller came out too general and an ill-typed call through it compiled.
  Modules are now checked one strongly connected group at a time, callees first, and inside a
  cycle of modules each early use is compared with the definition when the group is done. About
  30 public functions get a more specific type, among them `HttpStatic.serve`,
  `HttpStatic.serve_indexed`, `HttpStatic.serve_with_prefix`, `HttpCompress.response`,
  `HttpCompress.wrap`, `HttpAcme.webroot`, `Node.enqueue_tagged` and
  `Node.enqueue_tagged_schema` in the standard library, and bastion's `CSRF.tag` family. A
  program that passed one of them a wrong argument now stops with an ordinary type mismatch:

  ```march
  let static = HttpStatic.serve("public")   -- was forall a. a -> a, now Conn -> Conn
  static(42)                                -- compiled before; now: expected `Conn` but got `Int`
  ```

  A function used at two different types by other modules in its own module cycle now needs a
  type annotation. The scratch switch `MARCH_TC_DEP_ORDER` is gone.

- **HTTP/2 uses less CPU on connections with many streams.** Streams are found by id
  instead of by walking a list, and a response header by name instead of by comparing the
  whole HPACK table: 24% less CPU per request at 100 streams, 14% less at 32.
- **The typechecker no longer re-solves every function's capabilities once per module.**
  The capability check for a module's imports used to compute the transitive capability
  set of every function in the program, from scratch, for each module with such an import.
  It now computes only the functions the module actually uses. Diagnostics are unchanged.
  On a 116-file app (forgepm) `march check` went from 35.3 s to 21.8 s and
  `march --compile` from 53.7 s to 42.7 s.

- **Breaking: a standard library `ptype`'s constructors are private to its module**, as in your
  own modules. Building or matching a value with one is the new error `private_constructor`, which
  names the public functions to use; it also replaces "I don't know a constructor called ..." for
  your own private constructors. Types affected include `Decimal`, `BigInt`, `Seq`, `Array.PVec`,
  `Deque`, `Map`, `Set`, `Regex` and `ConsistentHash.HashRing`. The
  constructors of `File.FileError`, `File.FileKind`, `File.FileStat`, `Seq.Step` and
  `Csv.CsvError` are part of the API and stay usable with their module's name, so matching
  `File.NotFound(p)` or returning `Seq.Halt(x)` works as before.

  ```march
  Decimal.Decimal(3, 2)            -- before: built a value; now: private_constructor
  Decimal.from_int_scaled(3, 2)    -- use the module's functions
  ```

- **Breaking: your module wins over a standard library module of the same name.** With a
  `config.march` declaring `mod Config` beside the program, `use Config` (also `import`, `alias`)
  now takes it, as it already did from `MARCH_LIB_PATH`; before, 58 long-standing names (`Config`,
  `Math`, `Json`, ...) silently meant the standard library's. The compiler warns and names both
  files. `List`, `Map`, `Option`, `Result` and `String` cannot be replaced, nor can a module that
  generated code or a standard library function in the program needs: that is the new error
  `stdlib_module_reserved`, also for a module on `MARCH_LIB_PATH`, which used to fail inside
  generated code. The interpreter, compiled and JS builds, `march test`, `march check` and the
  REPL agree.

  ```march
  -- math.march: mod Math do fn abs(_x : Float) : Float do 99.0 end end
  use Math
  Math.abs(-1.5)      -- before: 1.5 (the stdlib's); now: 99.0, with a warning
  ```

  To keep the standard library's, rename your module or drop the import.

- **Breaking: the host, query and fragment of a `URI` are `Option(String)`.** `None` means the
  part is not there, and `Some("")` that it is there and empty: `http://h/p?` and `http://h/p` are
  different values, and so are `file:///x` and `file:/x`. Every parsed URI prints as it was
  written, except for a port's leading zeros. `Uri.host`, `Uri.query` and `Uri.fragment` return
  the `Option`, like `Uri.port`. Before:

  ```march
  let u = URI("https", "h", None, "/search", "q=1", "")
  let pairs = Uri.decode_query(Uri.query(u))
  connect(Uri.host(u))
  ```

  After:

  ```march
  let u = URI("https", Some("h"), None, "/search", Some("q=1"), None)
  let pairs = Uri.decode_query(Option.unwrap_or(Uri.query(u), ""))
  match Uri.host(u) do
  Some(h) when h != "" -> connect(h)
  _ -> Err("no host")
  end
  ```

  Old code is a type error at each place, except where one of the three is interpolated into a
  string: that now prints `Some(...)`. In `Uri.merge`, a reference `?` now clears the base's
  query, as RFC 3986 says.

  `Uri.parse` also reads a scheme with no `//` after it: `mailto:a@b`, `urn:isbn:1` and
  `g:h` have a scheme and a path; they were relative paths. So does `localhost:8080/x`, with the
  scheme `localhost`: write `//localhost:8080/x` or `http://localhost:8080/x` for a host. A scheme
  is now a letter, then letters, digits, `+`, `-` and `.`, so `my_app://x`
  has none.

- **HTTP/2 requests cost about half the CPU.** A connection remembers the last few request
  header blocks and the values built from them, and the last few response header blocks, so
  a client that repeats its headers no longer has them decoded, copied and re-encoded on
  every request. Response bodies go straight to the output buffer, and each server thread
  reuses its stream, request and job blocks. Response fields that change on every response
  (`content-length`, `etag`, `location`, `last-modified`, `age`, `x-request-id`) now come after
  the others and stay out of the compression table.

- **`march check` (and so `forge check` / `forge build`) over many files is faster.** Import
  resolution ran once per listed file and redid its file reads, lookups and reachability work
  for each one; the calls of one check now share that work. On a 117-file project the
  resolver's share fell from about 11 s to 2 s. Output and exit codes are unchanged.

- **`march --compile` now makes a fast-compiling dev build; pass `--release` for an
  optimised one.** A plain `--compile` used to run clang at `-O2`; it now runs it at `-O0`,
  which on a 200-line program cuts a rebuild after a one-line edit from about 3.8 s to 2.1 s.
  The C runtime (allocator, GC, scheduler, HTTP) is still compiled at `-O2`, once, and
  cached, so dev programs keep a fast runtime. `--release` compiles your program at `-O2`
  as before, and `--opt N` still sets the level for both program and runtime. Benchmark and
  ship with `--release` (or `forge build --release`, which is unchanged).
- **`forge build` and `forge test` dev builds now link the optimised runtime.** They were
  already `-O0`, but they asked for it with `--opt 0`, which also compiled the runtime at
  `-O0`, so dev programs ran on an unoptimised allocator, GC and scheduler. They now pass
  no level and get the compiler's dev build above. With a compiler older than this
  release, a dev build compiles at `-O2` instead: slower to build, same program.
- **Breaking: stdlib types that share a short name are now separate types.** `Config.Error`
  and `Compress.Error`, the four `Level`s, the three `Value`s and the rest used to unify by
  short name, so one could be passed where the other was expected. Now that is a type error
  naming both modules. A bare `Error`, `Event`, `HEntry`, `Level`, `T` or `Value` that no
  enclosing declaration or `use` import pins down is the new `ambiguous_type` error; write
  the qualified name (`Logger.Level`). Two stdlib types that relied on the old behaviour
  moved:
  - `HttpClient.TransportError` is removed; use `HttpTransport.TransportError`. The qualified
    constructors `HttpClient.ConnectionRefused`, `ConnTimeout`, `SendError`, `RecvError`,
    `ConnParseError`, `Closed`, `SchemeNotSupported` and `Refused` become `HttpTransport.*`;
    bare constructor names still work.
  - `File.Seq` (type and constructor) is removed; `File.with_lines`/`with_chunks` callbacks
    get a `Seq.Seq`.
  - A named `Vault` whose element type mentions one of these types records the qualified
    name in its type stamp (`Config.Value`, was `Value`), so two such vaults no longer
    match by accident.
- **Breaking: `Actor.call` returns `Result(a, Actor.CallFailure)`, not `Result(a, String)`.**
  The error is a variant, `CallTimeout | Abandoned(String) | ActorDied | NotAlive | ActorNotFound`,
  so a match on why a call failed is checked; interpreted and compiled agree on every
  value (they used to disagree on the timeout's text). `Actor.CallFailure.to_string(e)`
  gives the old text exactly, and `println(e)` / `"${e}"` still print it. Code that
  matched the strings or used the error as text gets `call_failure_string`, whose fixes
  write the constructor (`Err("actor died")` becomes `Err(Actor.ActorDied)`) or
  `Actor.CallFailure.to_string(e)`: run **`forge fix`** to migrate a project in one go.
  `Actor.call_untyped` keeps its `String` error. Calling `Actor.call` outside the
  scheduler now panics instead of returning an `Err`. The hot-reload runtime ABI is now
  `march-hcr-v8`: a server running a v7 build refuses a patch from this compiler and
  needs one restart on a v8 build.

- **`forge fix` in a project runs another pass when it applied a step of the untyped-call
  migration**, until a pass applies nothing (at most five), so a fix that uncovers the next
  one (a call moved to the typed form, then its caller's use of the error) lands in one run.
  Any other fix is still one compiler run. A fix in a file other
  than the entry is now also checked in the program the entry loads, and is not applied
  unasked if it would break that program; the fixes of all files are first tried there
  together, so two that need each other still land.

- **`RingBuf.make` has a fixed maximum capacity of 2^32 (4294967296) elements.** A larger
  capacity now stops with `ring_buf_make: capacity N exceeds the maximum 4294967296` before
  anything is allocated, in the interpreter, compiled code, the REPL/JIT and the in-browser
  interpreter alike. It used to depend on the allocator: a capacity past what memory holds
  could fail with "out of memory" in one mode and succeed lazily in another under
  overcommit, and capacities past 2^61 printed `capacity too large (allocation overflow)`.

- **`Range.reverse` panics with the cause at an Int limit.** A non-empty ascending range
  that starts at `int_min_value()`, a descending one that starts at `int_max_value()`, or one
  whose step is `int_min_value()` has no reverse that is a range record (the reversed stop
  would not fit in an Int). `Range.reverse` now says so in its panic message instead of
  stopping with `attempt to subtract with overflow`. Ranges that start one or more steps off
  the limit, such as `Range.new_step(int_min_value() + 1, 0, 3)`, used to overflow too and now
  reverse. Interpreted and compiled agree.

- **`derive Show` quotes a String field.** `derive Show for D` with `D(String)` now prints
  `D("a")`, not `D(a)`, and a derived record prints `R { name = "bob", n = 3 }`. A String is
  quoted the same way in an underived record or constructor and inside a list, option,
  result or tuple. Interpreted, compiled and `--target js` agree. Update test expectations that
  compare the printed form of a derived type with a String field.

- **`march check` runs the refinement checks**, as `march --check` does: refinement
  preconditions, division and overflow safety in `cap no_panic`, the proof-based panic
  surface and capability hints. `forge build` and `forge check` on a library use it, so a
  library with a refinement error now fails its own build instead of only a consumer's,
  and a `cap no_panic` call guarded by a proof (`if List.length(xs) > 0 do List.tail(xs)
  ...`) is accepted there instead of banned by name. It adds the solver's time to a
  library check.

- **The HTTP server's listen backlog is 65535**, up from 1024; the kernel still caps it at
  `somaxconn`. A burst of new connections (load tests open tens of thousands at once) no
  longer overflows the accept queue.

- **A queue's writer pid has a new type.** `NodeQueue` keeps its blocked `BlockSender`
  callers as typed reply channels. Code that names the pid from
  `ClusterNode.queue_for` as `Pid(NodeQueue.WriterState)` now writes
  `Pid({ w : NodeQueue.WriterState, waiters : LinearMap(Int, Reply(Bool)), head : Int, tail : Int })`.
  A named type cannot hold a reply channel, but a pid's type holds none, so `reply_misplaced`
  no longer looks inside `Pid(...)`.
- **The untyped call is now `Actor.call_untyped` / `Actor.reply_untyped`.** Run `forge fix`
  to migrate: it renames both, in every file.
  - Until then, `Actor.call` with a sentinel value, and a handler with an unannotated
    `reply_to` that replies on only some paths or keeps the channel in a closure, fail to
    compile, each with that fix.
  - An unannotated handler that still compiles gets a hint.
- **Hot code reload ABI 7.** A patch built by this release needs a server built by it: an
  older server refuses it and needs one restart.
- **`Map`, `HashMap` and `Enum`'s key-taking functions now require a `Hash` impl for the key
  type.** A key type without one is rejected at `--check`; it used to run interpreted and fail
  only when compiled. A program that defines its own `impl Hash` for a tuple, `List`, `Option` or
  `Result` now clashes with the prelude's ("Overlapping implementation ... their heads overlap").
- **A compiled `Actor.call` that can no longer be answered returns `Err("abandoned")` at
  once instead of waiting out its timeout.** That is when the handler returns without
  replying, or the request is dropped by a full mailbox. A handler that means to answer
  later must keep the reply channel (`actor_reply_retain`). A second reply, or a reply
  after the caller timed out, is now dropped by the replier. The interpreter is unchanged:
  there an unanswered call still times out.
- **An `Actor.call` whose actor dies before answering returns `Err("actor died")` at once**,
  instead of waiting out its timeout. That covers an actor killed or crashing in the call's
  handler, before it reached the call, or while it kept the reply channel in its state.
  Compiled and interpreted. A reply channel kept with `actor_reply_retain` may have been
  handed to another actor, so a call kept that way still times out.

### Deprecated

- **The untyped call form: `Actor.call_untyped`, `Actor.reply_untyped` and the builtins
  `actor_call_untyped` / `actor_reply_untyped`.** Each use is a `deprecated` warning; the
  form goes in the next release. Run **`forge fix`** to move to typed calls: a handler
  whose un-annotated channel is answered with `Actor.reply_untyped` gets
  `reply_param_unannotated`, whose fix annotates it `Reply(T)` with the type it answers,
  renames its replies to `Actor.reply` and rewrites its calls to
  `Actor.call(pid, Handler, timeout_ms)`; the callers' use of the error as text follows
  (`call_failure_string`). One run goes as far as it can, a pass at a time. A handler
  stays untyped, with the warning saying why, when its answer's type cannot be inferred
  (values of different types), when it does not answer exactly once on every path, or
  when it keeps the channel with `actor_reply_retain`; so does a call whose rewrite would
  hand a shared helper two error types. Delete the unused sentinel type by hand.

### Documentation

- **New guide: [Asking questions about a project](docs/datalog-tooling.md).** One small project, taken through
  `forge why`, `forge audit --why`, `forge facts --why-cap`, your own rules with `forge facts --rules`, project
  rules in `forge check`, and contracts as facts. It starts with a short primer on writing Datalog rules and ends
  with the same rules inside a March program, as a checked `~dl` literal.
- **Capabilities: "How it fits with the rest of March" corrected.** The Modules row no
  longer says `Cap(X)` parameters are checked at every `use` (a `use` charges only the
  referenced functions' capabilities); the Hot code reload row describes the two deploy
  gates as they work; the Actors and Refinement types rows gain run-time authority and
  `Int` overflow; new rows cover closures' capture sets, `forge.toml` dependency grants
  and `mock`. The "Per-role grants" note no longer says a role's body takes capability
  parameters (retired in phase 7b), and the typestate example's `connect()` call matches
  its signature. Two passages that still described retired `Cap(IO.X)` parameters are
  corrected, and the chapter's prose is edited for a plainer, neutral style.
- **Typed `Actor.call` in the language reference.** "Synchronous Request-Reply" is
  rewritten around call handlers and `Reply(T)`, with an "Older code" section on
  `call_untyped`. The linear-types chapter has a new "Reply Channels" section.

## [0.10.0] - 2026-12-17

### Added

- **Channels: a `join` now starts a channel.** `Channel.handler(join, handle_in, handle_info, leave)` builds a channel from four callbacks over a state of any type, and `ChannelSocket.plug_for` starts one channel process per joined topic on a connection: the join is answered with the callback's `Ok` or its `Err` reason, client events get the handler's `reply` with its state carried from one event to the next, `phx_leave` is answered and followed by `phx_close`, a second join on a topic closes the first, and a closed socket runs every joined channel's `leave` with `"disconnect"`. `ChannelSocket.push(pid, event, payload)`, `info` and `close` reach a channel from elsewhere (`Channel.socket_channel_pid(socket)` is its pid). Compiled programs only: interpreted, a channel process gets no turn while the socket loop waits for a frame. Not yet: `connect_fn` is still never called, only the V1 object envelope is spoken (phoenix.js defaults to V2), PubSub broadcast does not reach these channels, and a callback that panics ends the whole program.
- **`always_affine type`.** The affine twin of `always_linear type`: every binding of the
  type, in every module, may be used at most once and may be dropped, with no `affine`
  qualifier at any use site. `always_affine opaque type` keeps the constructors private.
  `HttpClient.Connection` is now declared this way, so a function that takes a plain
  `HttpClient.Connection` parameter can no longer copy it (`linear_used_twice`).
  `always_affine` is a new keyword and can no longer be used as a name.

- **`IO.read_line_opt()`.** Reads a line from stdin like `IO.read_line()`, but returns
  `None` at end of input, so a blank line (`Some("")`) and end of input can be told apart.
  `IO.read_line()` still returns `""` for both.
- **`HttpServer.send_early_hints(conn, headers)`** lets a handler opt in to sending
  a header-only `103 Early Hints` response before it prepares the final HTTP/1.1 response.

- **Runnable standard-library examples.** The module docs include complete
  programs for collections, protocols, IO and browser APIs. The doctest sweep
  runs the native programs and compiles the browser examples.

- **More standard-library guarantees.** Range constructors expose their exact bounds
  and step to the refinement checker. List, Option and Tuple constructors expose
  result lengths or length bounds. New verified lemmas cover Option and Result
  fallbacks, conversion of successful results to options, HTTP status classes and global
  process identity.

- **`Math.infinity()`, `Math.neg_infinity()` and `Math.nan()`.** Float division by zero
  stops the program in March, so `1.0 / 0.0` was never a way to get an infinity; these name
  the IEEE 754 special values instead of `Math.sqrt(-1.0)` or `Math.log(0.0)`. Test for
  them with `float_is_nan` and `float_is_infinite`.
- **More stdlib types support `==`.** `Json.JsonValue`, `GlobalPid.Pid`, `Config.Error`,
  `Authority.CapEntry`, `AhoCorasick.Match`, `Merkle.MerkleTree`, `Trace.Limit`,
  `JsonStream.Event` and the
  cluster and node types (`ClusterNode.NodeEvent`, `NodeSend.Delivery`, `Handshake.Hello`, and
  others; 26 in all) now derive `Eq`, so they can be compared with `==` and inside
  `Option`/`Result`/`List`.
- **`Json.parse_members`** parses a JSON object and returns each member with the text its
  value was written with, so one member can be passed on unchanged while the others are
  decoded.
- **`Json.parse` is about twice as fast.** A document the March parser would accept is now
  validated and built in one native C pass (`json_parse_fast`: a validation pass that
  allocates nothing, then a build pass, both iterative). For anything else, an error or
  nesting past the limit, it hands over to the March parser, which finds the same error and
  words the same message, so `Err` messages are unchanged. Numbers are converted exactly as
  `string_to_float` converts them. On 256 request bodies of 2-24 KiB, a parse (freeing the
  value included) went from about 107 µs to 57 µs. The interpreter and the JavaScript
  backend have no fast path and use the March parser as before.
- **New `Gen` generators for property tests: `Gen.byte`, `Gen.bytes`, `Gen.unicode_char`,
  `Gen.unicode_string` and `Gen.float_special`.** `unicode_char` gives any Unicode scalar
  value (never a surrogate), weighted so 1-, 2-, 3- and 4-byte UTF-8 and edge cases such as
  NUL, the BOM and U+10FFFF all come up; it shrinks toward `'a'`. `bytes` covers all 256
  byte values, including ones that are not valid UTF-8. `float_special` produces NaN, both
  infinities, `-0.0`, subnormals and the largest finite values about a third of the time,
  and shrinks them to `0.0`.
- **`Process.os_pid(p)` returns a spawned child's operating-system process id** (`Ok(pid)`,
  or `Err(Closed)` after `wait_proc`). `Process.pid()` is still this process's own id. Before,
  getting a child's pid took a shell wrapper that printed it.
- **The HTTP server reads chunked request bodies.** A request sent with
  `Transfer-Encoding: chunked` reaches the handler with its body decoded, in compiled code
  (thread pool and event loop) and in the interpreter. Chunk extensions are ignored and
  trailer fields are dropped. Malformed framing gets a 400 and a closed connection, the
  request size limit (413) covers chunked bodies, and a request pipelined after a chunked
  one is served. A final coding other than `chunked` is refused with 400 (RFC 9112 §6.3), and
  `gzip, chunked` still gets 501. Before, every `Transfer-Encoding` got 501.
- **A grant in a dependency's own `forge.toml` now applies.** When package A's manifest
  grants its dependency B a scope, A's calls into B run under it, and the compiler checks
  every function of A against it (`dep_grant_exceeded` at A's manifest line). Your own
  calls into B are not limited by A's grant. A B function A hands out as a value keeps the
  grant. Enforced in compiled code, `--jit`, JavaScript, the interpreter and the REPL;
  `forge audit` reports these grants as applied.
- **A WebSocket whose peer vanished is now closed: the runtime turns on TCP keepalive for
  every upgraded socket.** A client that disappears without a FIN or RST (machine gone,
  network dropped) used to leave the socket `ESTABLISHED` and its handler parked in `recv`
  forever. Now the kernel probes a quiet socket, and when the probes go unanswered the
  handler's `recv` returns `Close(1001, "going away")` and later sends fail. With the
  defaults that takes about 90 s: `MARCH_WS_KEEPALIVE_IDLE` (seconds of silence before the
  first probe, default 60), `MARCH_WS_KEEPALIVE_INTERVAL` (seconds between probes, default
  10) and `MARCH_WS_KEEPALIVE_COUNT` (unanswered probes, default 3). On Linux,
  `TCP_USER_TIMEOUT` is set to the same total, so a peer that dies with data still
  unacknowledged is caught too. `MARCH_WS_KEEPALIVE_IDLE=0` turns it off. Valid ranges are
  IDLE 0..32767, INTERVAL 1..32767 and COUNT 1..127 (Linux's limits, on every platform); a
  value that is not a whole number or is out of range falls back to its default. The
  variables are read once per process. **On Linux a peer that stops reading may be closed
  too:** if our data is blocked on its full receive window for longer than idle + interval ×
  count (90 s by default), the kernel resets the connection like a dead peer's, although
  the peer answers every probe (the zero-window probe timer honours `TCP_USER_TIMEOUT` from
  its first probe). Raise the variables if such peers must survive. It applies to `ws://`
  and `wss://`, on the green-thread and `MARCH_WS_OS_THREADS=1` paths, and adds no timer
  and no per-frame work. Plain HTTP connections are unchanged. Test:
  `test/test_ws_keepalive.sh` (Linux with `sudo iptables`; it skips elsewhere).
- **`WebSocket.abort(socket, code, reason) : Bool` ends a connection now, from any task,
  without parking.** It drops the socket's queued frames (a `send_frame` waiting on them
  returns, unsent), makes one non-blocking attempt to send `Close(code, reason)` (skipped if
  a frame is half written, and over `wss://` unless the queue was empty), and shuts the
  socket down: a task blocked in `recv` gets `Close(1001)` at once, `select` returns, and
  later sends are refused. It
  returns `true` for the call that closed the socket and `false` if it was already closed,
  so a broadcaster can evict a peer that fell behind (`send_queued` returned `false`)
  exactly once, with no bookkeeping. Safe concurrently with the socket's own handler and
  with the server's teardown: it holds a use of the socket handle, which the teardown
  waits for (up to 2 s) before closing the descriptor, and it shuts the socket down only
  while the teardown has not started, so even an abort stalled past that wait never touches
  a descriptor number the server has closed and reused. `code` is refined to the close codes an endpoint may send
  (RFC 6455 7.4: 1000-1003, 1007-1014, 3000-4999); the runtime sends 1011 for anything
  else that reaches it. Test: `test/test_ws_abort.sh`.
- **`WebSocket.send_queued(socket, frame) : Bool` sends without ever parking the caller.**
  Each WebSocket, `ws://` and `wss://`, has a FIFO send queue: `send_queued` appends the frame (sharing
  its string, no copy), writes what the socket takes at once, and leaves the rest to a
  background flusher task, so a broadcast to many sockets is never held up by one slow
  client. It returns `false` (frame not queued) once more than `MARCH_WS_SENDQ_MAX` bytes
  (default 1 MiB) would sit behind a peer that stopped reading, or the socket is closed.
  `send_frame` goes through the same queue and still returns once its frame is written,
  so frames from both leave in call order. Over `wss://` each frame is encrypted as it is
  queued and the queue holds its TLS records, with the same cap (checked on the frame's
  size before encryption), so slow-client eviction works there too; earlier, a `wss://`
  `send_queued` could park the caller until the peer read everything and was never
  refused. Incoming frames are unmasked 16 bytes at a time (NEON / SSE2). Tests:
  `test/test_ws_sendq.sh`, `test/test_wss_sendq.sh`.

- **The reload socket answers `SLOTS`; `forge hot-reload status` and `forge deploy --plan` show
  the dispatch table's fill, and a nearly full table plans a compaction.** `SLOTS` reports
  `base`, `added`, `max`, `slot_bytes` and `images`; forge prints `Slots: 412 base, 37 added; 90
  patch images mapped` under "Patch stack:" (and per node in the plan's section 6, over ssh).
  When `added * 10 >= max * 9` on a node, the plan rebuilds that build's base image like
  `--compact`, so the added slots are folded back into the base table. An older server's
  `ERR unknown_command` simply shows no line.

- **`forge deploy hot` registers functions that are new since the server's last restart.**
  A new slot function the patch declares gets its own dispatch slot at deploy
  (`registering N new function(s): ...`), and its running callers are redeployed with it; it no
  longer needs a restart or ships only inside its callers. `--no-new-slots` (on `forge deploy hot`
  and `forge deploy`) keeps the old carrier path. A node whose slot table is full
  (`ERR slot_limit`) or out of memory (`ERR slot_alloc`) changes nothing, and forge retries it on
  the carrier path and suggests `forge deploy --compact`; through the control plane the release
  step halts with that advice. A deploy that activates more than 256 functions (one batch) is
  refused before anything is sent.

- **`HttpServer.max_request_bytes(server, n)`**: the most one request (request line,
  headers and body) may take, default 32 MiB as before; `MARCH_HTTP_MAX_REQUEST_BYTES`
  overrides it at run time. It is enforced before any plug, on every route: a request
  whose `Content-Length` passes the limit is answered `413 Payload Too Large` as soon as
  its headers arrive, without its body being read into memory, so concurrent oversized
  uploads can no longer make a server buffer 32 MiB each before authentication runs.
  Both server modes, plain and TLS.

- **`File.append_sync(path, data)`**, a durable `File.append`: it forces the data to stable
  storage (fsync, or `F_FULLFSYNC` on macOS) before returning `Ok`, under the same `IO.FileWrite`
  check; when the call creates the file it syncs the parent directory as well, so the new file
  itself survives a crash. For logs whose loss after a reported success matters, such as an
  audit trail. Plain `append` is unchanged in cost; fsync on every call is a device flush, so it
  stays opt-in.

### Changed

- **The result of `record_put` with a new literal key must be used as a record that has the key.** Returning
  `record_put(p, "z", 5)` as a `P` whose type has no field `z` is a type error now. Compiled code read the wrong
  fields from such a record unless the new name sorted last.
- **Channel wire names are plain.** The protocol events are `join`, `leave`, `reply`, `error` and `close` (they were `phx_join`, `phx_leave`, `phx_reply`, `phx_error` and `phx_close`), and the heartbeat is the event `heartbeat` on the topic `march` (it was the topic `phoenix`). A client written for the old names must be updated. These five event names and the topic `march` are reserved: a client `join` or `leave` never reaches `handle_in`.
- **`ChannelSocket.route_msg` is pure and takes three arguments.** `route_msg(active, msg, routes)` returns `(active, action)`, where the `SocketAction` is `SendMsgs(msgs)`, `StartChannel(handler, old_pid)` or `Forward(pid)`, and sends nothing itself; it was `route_msg(active, msg, routes, cfg, transport_pid)`, returned only the registry and cast its replies to `transport_pid`. A `phx_join` no longer registers the transport pid as the topic's channel.
- **`Channel.channel_route` takes the handler: `channel_route(pattern, name, handler)`.** The handler is a value from the new `Channel.handler`; the two-argument form, whose handler name was never resolved to code, is gone. `Channel.route_handler` still returns the name, and `Channel.route_channel` the handler.
- **Breaking: `HttpClient.with_connection` hands its callback a connection, not a
  `do_request` function.** Send a request with `HttpClient.request_on(conn, req)`, which
  returns `(conn, result)`: the connection to use for the next request, and the result.
  The connection is affine, so using an old `conn` again is a compile error
  (`linear_used_twice`); dropping it, for example on a `let?` early return, is fine. This
  fixes keep-alive after a failed request: the connection a retry opened is now reused by
  the requests after it (three requests after one dropped connection cost two connections,
  not four). To migrate, replace `fn do_request -> ... do_request(req) ...` with
  `fn conn -> let (conn, r) = HttpClient.request_on(conn, req) ...`, rebinding `conn` at
  each request. `HttpClient.close(conn)` is new and optional: it closes the connection at
  a known point (a connection opened by a retry is otherwise closed when its `conn` is
  dropped, which the interpreter does at a later garbage collection).

- **Stricter: an `affine` value, or one marked `linear` where it is bound, keeps its mark
  when it is moved.** A tuple, list or variant that holds one is affine (or linear) itself,
  so `let p = (c, 1)` can no longer be destructured twice to get two copies of `c`
  (`linear_used_twice`). Such a value can no longer be passed to, or returned through, a
  function that is generic in it, such as `fn dup(x : a) : (a, a)` or a callback result
  `with_conn(fn conn -> conn)` (`linear_generic_param`); before, it came back as an ordinary
  value. This was already the rule for `always_linear` types. To fix a newly rejected
  program, use each holder once, or mark the generic parameter `linear x : a`. A function
  whose parameter is written with the plain type still receives an ordinary value.
- **`to_string` quotes a String inside a list, option, result or tuple.**
  `to_string(["a", "b"])` is now `["a", "b"]` (was `[a, b]`), `Some("a")` prints `Some("a")`
  (was `Some(a)`) and `("a", 1)` prints `("a", 1)` (was `(a, 1)`), with `"`, `\` and
  newlines escaped, the way a String inside a record or a constructor already printed. So
  `["a, b"]` and `["a", "b"]` no longer print the same. A top-level String is unchanged:
  `to_string("a")`, `println("a")` and `"${s}"` still give `a`. This applies to `println`,
  `show`, `str`, `inspect`, `debug` and string interpolation, on the interpreter, compiled
  code and `--target js` alike. Code that compares or parses the printed form of a
  container of Strings needs updating.
- **A failed property prints String inputs quoted.** A `Check.all` report shows
  `s = "hello"` and `xs = ["a"]` where it showed `s = hello` and `xs = [a]`.

- **The HTTP server scales better across cores.** Requests on different cores used to
  write the same counters: reference counts of the handler pipeline and its route table,
  the process registry's lock, memory-reclamation and code-version bookkeeping. They no
  longer do. For a small routed `GET` on 8 cores, CPU time per request fell from about
  15 to 7.5 microseconds; on one core it is unchanged. The pipeline passed to
  `HttpServer.listen` is now kept until the process exits.
- **The HTTP server starts one event loop per CPU it may use**, not per CPU of the
  machine. In a container limited to 4 of 14 CPUs it used to start 14, which made its
  slowest responses several times slower. `MARCH_HTTP_EVLOOP_THREADS` still sets the
  number by hand.
- **Faster reflection reports and native checks of library files.** Reflection reports
  reuse termination certificates from refinement checking when possible. Capability-only
  file checks start from the library's own functions and lower the standard-library
  bodies those functions reach.
- **`String.split(s, "")` splits into characters (code points), not bytes.** A multi-byte
  character such as `é` or an emoji stays whole instead of being cut into invalid one-byte
  strings. A byte that is not valid UTF-8 is a piece of its own. `String.fold_split` and
  `String.fold_split_ranges` follow the same rule.
- **An idle March process now sleeps instead of waking every millisecond.** With no
  green thread running, the schedulers and the preemption daemon used to wake about 1,000
  times a second each (2-3% of a core per thread on a small VM). After about 50 ms of
  idleness they now doze: the daemon until the next timer is due (at most 250 ms), the
  schedulers until work arrives. Timers, `sleep_ms` and work stealing still wake on time.
  On macOS the doze waits on a kqueue timer the kernel does not coalesce, since an ordinary
  timed wait there can end up to 100 ms late.
- **The HTTP request parser now uses NEON on arm64**, which until now ran only the
  scalar byte loop (x86-64 already had SSE4.2). On both, the parser now finds and
  validates the request target, each header name and each header value in one vector
  pass, instead of finding the delimiter and then re-checking every byte. Parsing is
  1.6–2.1× faster on Apple silicon (a 1.1 KB browser request: 592 → 289 ns); x86-64
  has not been benchmarked on real hardware yet. Results are unchanged: the
  tests build the parser a second time with SIMD forced off and check that the two agree
  on 300,000 fuzzed requests and on every byte value at every offset of each field.
- **`float_to_string` (and `print_float`, which shares its formatter) is about 2× faster
  in compiled code, with unchanged output.** It still prints `%.12g`
  (plus a `.` on a bare integer), but no longer calls `snprintf` for it: it rounds the
  float's shortest round-trip digits to 12 and lays them out as `%g` does. That gives the
  same text except within a hair of a 12-digit rounding midpoint, and there (and for
  subnormals) it still uses `snprintf`; realistic values almost never are. ~200 → ~90 ns
  per call (including the String), 65 vs 183 ns for the formatting alone; 16 million
  values, midpoints included, compared byte-for-byte against `snprintf`.
- **JSON numbers are exact, and written as JavaScript writes them.** `Json.to_string`
  wrote a non-integral number with `float_to_string`'s 12 significant digits, so it lost
  precision: `0.1 + 0.2` came out `0.3`, `3.141592653589793` as `3.14159265359` and
  `1e15 + 0.3` as `1e+15`, and `Json.parse` of the text gave a different Float. Numbers are
  now the shortest decimal that reads back as exactly the same Float, laid out as
  `JSON.stringify` lays them out: `0.30000000000000004`, `1e-7` (was `1e-07`),
  `100000000000000000000` (was `1e+20`) and `4700000000000000000` (was `4.7e+18`); integral
  values below 2^53 and NaN / infinities (`null`) are unchanged. Compiled code, the
  interpreter and JavaScript write the same text. The new `json_number_string` builtin does
  it in ~40 ns per number (Schubfach digits), against ~146 ns for the old `%.12g`, so a
  100-object response encodes in ~15 µs instead of ~23. `float_to_string` and `show` are
  unchanged. Code that compares JSON text containing floats may need its expected strings
  updated.
- **`Json.to_string` is about 4× faster on arrays and objects.** A new
  `json_encode_value` builtin walks the value once in C and writes one buffer, made into
  one String at the end, instead of building a list of pieces (a String per value plus
  the `,` and `:` literals), reversing it and joining it. Strings are scanned for bytes to
  escape 16 at a time (NEON on arm64, SSE2 on x86-64). A 100-object, 31 KB response:
  ~100 → ~23 µs. Output is byte-identical (`test/native/json_encode_value.march` pins it
  to the old encoder) in compiled code, the interpreter and JavaScript.
- **Pages with many dynamic links render about 2.6× faster.** A `~H` hole in a URL path or
  query (`href="/users/${id}"`, `?q=${term}`) was percent-encoded twice over, once to size
  the output and once to write it, a byte at a time. It is now one pass: a 256-entry table
  for the bytes to keep, with 16-byte runs of them checked by one vector compare (NEON on
  arm64, SSE2 on x86-64) and copied whole. A 100-row list with 5 such links per row:
  19.7 → 7.6 µs. Output is unchanged (`test/test_ctx_escape.c` checks the new encoder
  against a byte-by-byte reference on every length around the chunk size, every byte
  value and 200,000 seeded inputs).
- **Remote actor messages are 2.5–3× faster.** `Node.send`, `Node.enqueue` and the
  cluster node's data-connection reader now build and read ACTOR_MSG frames as `Bytes`
  instead of a `List(Int)` per byte. Measured over loopback, message in to message out:
  64 B 29 → 9 µs, 1 KiB 172 → 61 µs, 16 KiB 2.5 → 1.0 ms (`bench/node_send_frames.march`).
  The bytes on the wire are unchanged, so nodes on either side of the upgrade talk to each
  other. New `Bytes` forms beside the `List(Int)` ones: `Msgpack.int_bytes` / `str_bytes` /
  `bin_header_bytes` / `array_header_bytes` and the readers `read_int` / `read_str` /
  `read_bin` / `read_array_header`; `NetFrame.encode_bytes` and `body_length_at`;
  `NodeSend.encode_msg_bytes` and `decode_msg_bytes`.
- **A dependency grant now judges every impl a call can reach.** A call of a granted
  package's interface method from generic code (`fn go(x : a) : String when Announce(a)`),
  a method passed as a value through a generic function, and a method whose dispatch type
  is not its first parameter (`tag(1, label)`) reached the package's impl without
  `--check` judging it; only the run-time grant frame stood behind it. The check now reads
  the dispatch type the type checker solved for the interface's type variable, and when
  that type is not known it counts every impl of the method in the package. A program
  that passed before may now get `dep_grant_exceeded`.
  That includes a generic function only ever called on your own types: annotate its
  parameter (`fn go(x : Mine)`), as the error's hint says.
- **Fewer allocations per HTTP request.** The runtime builds each request's `Conn`
  with shared, never-freed `Nil`, `""` and `NoUpgrade` values and shares the strings for
  common header names (`Host`, `Accept`, …, exact spelling only), instead of allocating them
  per request. `HttpServer.get_req_header` and `get_resp_header` compare names byte by byte
  rather than lowercasing every header they pass. `Logger.format_json` quotes strings with
  `json_quote_string` (one pass, not five `replace_all`s) and joins each line once, and
  `Logger.level_from_string` skips lowercasing for the spellings `level_to_string` writes.
  The `Conn` type and every accessor are unchanged. A Bastion plaintext request with request
  logging went from 143 to 114 allocations, and pipelined it went from 8.4 to 6.5 µs of CPU
  (133k → 167k req/s on an M-series Mac).

- **`Json.to_string` is faster.** Strings are quoted and escaped
  by a new `json_quote_string` builtin in one C pass, where the March escaper made two calls
  per byte, and an array or object is written as one list of pieces joined once instead of
  a string per value concatenated into its parent. The output is byte-for-byte the same.
  A Bastion route returning 100 three-field objects went from 93 to 82 µs of CPU per
  request (11.9k → 13.6k req/s on an M-series Mac); the rest of its cost is building and
  freeing the `JsonValue` tree and writing the response.

- **Idle WebSockets cost about half the memory.** A parked green thread's resident cost is
  its stack, and three things inflated it. A green thread's context started its stack at
  `MARCH_STACK_INITIAL` (4 KiB) below the top of a committed page that is 16 KiB on Apple
  silicon, so 12 KiB sat unused above it and it faulted into a second page after 4 KiB; it
  now gets the whole committed page. The `ws://` read path carried the 16 KiB ciphertext
  buffer of the `wss://` path in its frame; that path is now a separate function. And a
  stack never shrank: a proc about to park on a socket (`march_sched_wait_fd`) now gives
  back the pages below the frames it is using (at most once a second, and again after each
  minute it stays parked), and a dead proc's stack is discarded when it is retired rather
  than when it is reused. Measured on macOS/arm64 with 1,000 idle echo WebSockets:
  36 KB → 20 KB of footprint each, and 40 MB → 9 MB once they have all closed;
  `test/test_ws_many.sh 8000` reports 34 → 18 KB/conn.
- **Idle HTTP connections cost less memory.** The event-loop server's keep-alive
  connection now holds about 300 bytes of heap while idle, down from about 560: the
  slots for results parked behind a deferred write are allocated only while a write is
  deferred. A connection that once had to queue a response for a slow reader no longer
  keeps its 24 KB write block for the rest of its keep-alive life; the block is freed
  as soon as the write drains (measured: 25 KB → 0.6–0.9 KB per such connection).
  Connection deadlines (idle, header, body, write, TLS handshake) now live in a
  per-thread timing wheel instead of a binary heap, so entering a phase or resetting a
  deadline is O(1) at any connection count; a deadline fires at most 32 ms late, never
  early. When a loop thread is about to block after at least 1 MiB of connection memory
  was freed (at most once a second), the server asks malloc to return empty pages to the
  OS (`malloc_zone_pressure_relief` on macOS, `malloc_trim` on glibc) and each loop
  thread collects its mimalloc heap, so resident memory falls back after a burst.

- **Upgraded WebSockets run on green threads instead of one OS thread each.** A compiled
  server now holds well past the old macOS cap of 9187 concurrent WebSockets (12000 tested at
  35 KB RSS per connection, down from ~90-140 KB), pool-mode workers are no longer held for a
  WebSocket's lifetime, and a panic in a WebSocket handler closes that connection instead of
  exiting the process (the handler's code after the panic does not run, and nothing sees a
  Close frame, so cleanup a framework does when the handler returns is skipped).
  `MARCH_WS_OS_THREADS=1` restores the OS-thread behaviour. Because a WebSocket no
  longer holds a pool worker, the pool's `max_conns` no longer bounds how many WebSockets
  a server holds: only the descriptor limit and memory do. At large counts on Linux, each
  green thread's stack takes about two memory mappings, so `vm.max_map_count` must be at
  least about 2x the connection count (for 1M WebSockets, `sudo sysctl -w
  vm.max_map_count=2200000`; the default 65530 stops near 30k). Size the per-socket send
  backlog too: `MARCH_WS_SENDQ_MAX` (default 1 MiB) is a cap per socket, so lower it at
  large counts (for example `65536` at 1M sockets); a `wss://` backlog is a private copy of
  the ciphertext per socket, not a shared string.

- **Green threads switch without system calls on aarch64 and x86_64 (macOS and Linux).** The
  scheduler's `swapcontext` is replaced by a small assembly switch that saves the callee-saved
  registers and the stack pointer. `swapcontext` also saved and restored the signal mask on
  every switch; on macOS that cost three system calls. A hosted spawn, run and reap
  (`test_scheduler_host`) drops from 1.6 µs to 0.12 µs on an M-series Mac. Other targets and
  ASan/TSan builds keep `ucontext`, and so does a build with `-DMARCH_UCONTEXT`.

- **A wake made by a green thread runs on the waker's own scheduler next, instead of waking an
  idle one.** An actor call and its reply now stay on one thread. With a Depot pool smaller
  than the requests in flight (2/8 at 32 connections, `/db`), CPU per request drops from about
  200 µs to 163 µs at the same throughput (137 µs with the new context switch). After 16 such runs in a row a scheduler serves the
  global queue, and an idle scheduler takes a woken proc whose waker keeps running.
  `MARCH_SCHED_RUNNEXT=0` turns it off.

- **The HTTP event loop runs each batch of request handlers as a green thread, so handlers that
  wait (on a database, `sleep_ms`, a socket) no longer hold up the loop.** The loop thread hosts
  the green thread itself (`march_sched_host_*` in `march_scheduler.h`). A batch that never parks
  finishes in place, on the loop thread, at about 1 µs of overhead (the host reuses up to 32 small
  stacks). A batch that parks frees the loop for other connections. By default it then finishes on
  the scheduler threads, and the loop writes its responses when it returns.
  `MARCH_HTTP_HANDLER_RESUME=loop` resumes it on the loop thread instead, and
  `MARCH_HTTP_INLINE_HANDLERS=1` restores the old inline calls. Response order, pipelining,
  keep-alive, the WebSocket hand-off, TLS, deadlines and the 413 path are unchanged. On a loaded
  macOS machine, a 10 ms `sleep_ms` route at 16 connections went from about 100 to about 1,480
  requests/s, and a one-query route at 32 connections from about 1.5–2.4k to 5.3–5.8k.

- **`Socket.recv_exact` makes one syscall per call instead of five when the bytes are already
  buffered, and socket reads and writes no longer mask the preemption signal.** The non-blocking
  (`MSG_DONTWAIT`) recv/send/sendmsg calls behind `Socket.recv`, `recv_exact`, `write` and the
  WebSocket paths dropped the two `pthread_sigmask` calls around them: they cannot block, so none
  of `march_preempt.h`'s reasons for the mask applies (connect, socket and getaddrinfo keep it).
  `recv_exact`/`recv` no longer call `getsockopt(SO_RCVTIMEO)` on every read: a per-fd bit set by
  `tcp_set_recv_timeout` says whether a timeout may exist, so a socket that never had one skips it
  (and a stale bit costs only that getsockopt, never a wrong deadline). `recv_exact` reads first
  and parks only on `EAGAIN`, skipping the zero-timeout poll when the bytes are already there.
  Where `MSG_NOSIGNAL` is missing (older macOS SDKs), `SO_NOSIGPIPE` is set once per socket when it
  is created or accepted instead of on every write. On macOS, reading a 4-message Postgres-shaped
  reply went from ~47 syscalls to ~15, and 160k buffered `recv_exact` calls take 76 ms instead of
  ~280 ms.
- **`~H` templates render about 2.4× faster in compiled code.** Each template now becomes one
  runtime call (`march_html_render`) that sizes every run of literal text and holes up front and
  writes it into a single String, instead of a leaf, cons cell and temporary String per part; a
  nested IOList hole is linked in, not copied. HTML/attribute escaping is a SIMD scan plus
  branchless table writes (NEON on arm64, SSE2 on x86-64), and a hole needing no escaping is shared
  rather than copied. `IOList.to_string` is native too and takes ownership of the tree, freeing it
  iteratively, so 100k-deep `append` chains still flatten without overflowing the stack. Output is
  byte-for-byte unchanged and the interpreter and JS backends are untouched. In a Bastion app, a
  50-row escaped fortunes page fell from 36.7 to 15.4 µs of server CPU per request (macOS arm64,
  one core, `wrk` pipelined ×16).

- **`forge deploy --plan` treats a new function as a hot patch.** A new slot function with no
  slotted caller no longer forces a restart (its `added:` line reads `registered at deploy`;
  an added function without a dispatch slot is listed apart, as shipping inside its callers);
  `--no-new-slots`, or a manifest old enough to deploy without ACTIVATE7, keeps the old rule. A build that activates more than one batch (256
  functions) is planned as a restart, with the reason.
- **Hot-reload ABI 6: a patch image re-resolves its slot ids by name on request.** A
  `--compile-so --hot-reload` image now exports `__march_hcr_resolve` and reads its slot-id
  cells atomically, the groundwork for registering a new function's dispatch slot at deploy.
  Nodes need one restart on a base built by this toolchain before they accept its hot patches;
  forge's preflight refuses the deploy with that advice until then.
- **`role R needs ...` is enforced for a role bound in a topology file.** A body named in
  `[roles]` (`"Order.Stock" = { body = "Work.stock" }`) that reached a capability outside its
  role's grant passed `--check`; only a body passed to a runner by hand was checked. It is now
  `role_grant_exceeded`, reported at the body function, and `--dump-role-authority` and the
  hot-deploy manifest list these roles. What the pool's `start` hook does still counts against
  the pool. A role bound to an actor is not checked yet.
- **Vault table names starting with `__march.` are reserved for the standard library.** A
  program that used such a name for its own table must rename it.

### Documentation

- Added runnable standard-library examples with checked output, including collection
  pipelines, file and CSV processing, HTTP handler tests, deterministic random draws,
  streaming JSON, property testing, and linear collections.

- **Hot code reload: new functions, and what still needs a restart.** `docs/hot-code-reload.md`
  gains "Functions new since the last restart" and "What still needs a restart", and its limitations
  list now covers private copies in earlier images, one-host pools, and `--no-new-slots` on the
  cluster backend.

### Fixed

- **`forge cluster keygen --force` closes the key file.** Over an `operator.key` that other users could read, it wrote the new
  key and left the file open to them. A node's key file had the same problem. `keygen` and `cert` also say so when a file
  cannot be written, where they ended in an internal error.
- **A new signing key is never readable by others.** `forge hot-reload keygen`, `keygen --rotate` and `use-key` wrote the
  secret key first and closed the file to other users after that. Now the file is closed before the key is in it.
- **`forge hot-reload init` lists modules with as many commits by name**, not in an arbitrary order.
- **A damaged signing key no longer crashes forge.** With a character in `~/.march/ed25519_secret.key` that is not base64,
  `forge observe --state` and `forge hot-reload show-pubkey` ended in `internal error, uncaught exception`; so did an empty file. They now say
  what is wrong with the key file.
- **A call to a module's own `extern` function could run another module's function, compiled only.**
  With `extern ... fn start()` in one module and `import Other` in any other module of the program,
  `start()` called `Other.start` when `Other` had one. The interpreter was right.
- **Compiled: a record's field as the value of a branch, in the argument of a call, was freed too early.**
  `say(if plain do r.text else "no" end)`, written as a statement, released the field that `r` still held. The
  program could abort with `local RC underflow` or read freed memory. The interpreter was right.
- **Actor-qualified message constructors in renamed actors.** `Box.Poke(1)` (and `A.Box.Poke(1)`) now resolves when the actor `Box` was renamed to keep same-named nested actors apart, or because it is a standard-library actor. Before, it failed with "I don't know a constructor called `Box.Poke`"; in the standard library that error was hidden, so the REPL's whole-program capability check stopped early and accepted a module whose scoped file handle escaped its callback.
- **`ChannelSocket` (compiled):** a single client frame no longer kills a server that mounts `ChannelSocket.plug_for`. A Phoenix heartbeat, a `phx_join`, any event after a join, or a disconnect after a join ended the whole process with SIGSEGV, because replies were cast to pid 0; interpreted, the connection dropped with a runtime error. The socket loop now writes its replies on the WebSocket itself. The heartbeat it answers is the one Phoenix sends (`heartbeat` on topic `phoenix`, not `phx_heartbeat`), and an event on a topic that is not joined gets a `phx_reply` with status `error` where it got `phx_error`. No channel process is started yet, so every `phx_join` is answered with an error reply.
- **`ChannelSocket` (compiled):** a single client frame no longer kills a server that mounts `ChannelSocket.plug_for`. A heartbeat, a join, any event after a join, or a disconnect after a join ended the whole process with SIGSEGV, because replies were cast to pid 0; interpreted, the connection dropped with a runtime error. The socket loop now writes its replies on the WebSocket itself. The heartbeat it answers is the one Phoenix sends (`heartbeat` on topic `phoenix`, not `phx_heartbeat`), and an event on a topic that is not joined gets a `phx_reply` with status `error` where it got `phx_error`.
- **HTTP HEAD responses.** The native and interpreted servers omit the body
  and automatic Content-Length for HEAD. An explicit Content-Length from the
  handler can describe the corresponding GET representation.
- **`--refine-audit`:** a lemma whose theorem calls a function of another module (`{Unit | Option.is_some(checked_div(a, b)) == (b != 0)}`) is no longer listed as an unenforced refinement. The audit compared the predicate text before and after desugaring, and a qualified call printed as `<predicate>` before.
- **Lemmas:** two `let` quirks in lemma bodies. A `let` in one `match` arm that reuses the name of another arm's pattern variable no longer makes a recursive lemma `invalid_lemma` (L4). An `assert` that names a `let` bound to a constructor value (`let a = AMsg(f, t)`) now proves like the same assert with the constructor written inline.
- **Termination checking:** a top-level function that shares its name with an interface method the stdlib calls (a user `fn show(s : Set(Int))` that calls `to_string`) is no longer reported as a recursive unit. The call graph resolved the stdlib's own bare `show(h)` to the user's function.
- **Refinements:** a `@[measure]` that returns `Set(String)` and collects a `String` constructor field is now usable in contracts. Its element sort was the opaque `Elem` while the field is a String, so the measure got no axioms; and a constructor argument with a String field (`Ent("a", Done)`) did not reflect at a call site. `member("a", names(Ent("a", Done)))` now proves, and the same call with `"b"` is reported as violated.
- **`derive Json` and `derive Hash`:** a function of yours named `float_to_int`, `int_wrapping_add` or `int_wrapping_mul` is no longer called by the derived code (a decoded `Int` field came back as that function's result, and record hashes used it to mix).
- **JS target:** `to_string` of a value whose type has two or more parameters prints a whole-number Float field as a Float (`Pair(1, 2.)`), as native does; it printed `Pair(1, 2)`.
- **Interfaces (compiled):** a default method whose body is not a plain lambda (a `match` or `if` that picks one) no longer crashes when called. Such a body now runs on each call, compiled and interpreted; the interpreter used to run it once.
- **REPL:** in `march repl FILE` (the JIT), calling an interface method whose `impl` is in FILE now works. It failed with `Llvm_calls.Unknown_callee`; the interpreter REPL was already right.
- **`forge` cluster releases:** the "not registered" note no longer lists thousands of stdlib functions on the control-plane path. Without a prior manifest it counts only functions that could have a slot, and it prints at most 20 names plus a count of the rest.
- **Hot reload:** adding a line above a `restrict` block no longer changes the hot-reload hash of its function, so `forge deploy hot` no longer redeploys a function that only moved.
- **Tasks (compiled):** `task_cancel_by_id` on a task that has not started yet, or is still running, now completes it as cancelled (`Task.await` answers `Err("cancelled")`); before, the task ran and answered `Ok`. A cancel after the task completed now does nothing, in compiled code and the interpreter (it used to turn a finished `Ok` into `Err`).
- **JS target:** `to_string` of an atom now compiles and prints like the interpreter (`:ok`, `a(1, "x")`), and `==` on payload atoms compares them by value (`:a(1) == :a(1)` was `false`).
- **`--jit` and the REPL:** the cached stdlib prelude is now keyed on the runtime library it links against. After a runtime-only change, a warm cache used to load the old prelude next to the new runtime, so two copies of the runtime state ran in one process.
- **REPL:** `march repl FILE` now loads functions that call each other. Before, each was checked alone and reported unbound, so neither could be called. They load together as one module, imported, in both the JIT and the interpreter.
`Gen.frequency` now shrinks a failing case toward its first alternative with a positive weight, like `Gen.one_of`. Values drawn for a given seed change.
`march --check` and `march test` accept the stdlib's own test files under `test/stdlib/` that call internal stdlib functions; a `test/stdlib/` directory anywhere else is still user code.
Hot reload: a patch's `__march_hcr_sigs` line whose hash is not 64 hex digits no longer declares a slot; the runtime now agrees with forge, which already refused it.
- **`String.codepoint_count` gives the same answer on the JS target.** The JS runtime counted
  grapheme clusters (`"e"` plus a combining accent was 1) while the interpreter and native code
  counted codepoints (2), which is what `codepoint_count` and its legacy alias `grapheme_count`
  document. JS now counts codepoints too.
- **`Regex.matches_opts` honours `multiline`.** The option was accepted and ignored, so `^`
  and `$` always anchored to the whole string. With `multiline: true`, `^` now also matches
  right after a newline and `$` right before one.
- **`OrderedMap.filter` keeps the AVL balance.** It joined the two filtered subtrees with a
  single rotation, which only repairs a height difference of 2, so a filter that kept a few keys
  on one side and many on the other could leave the tree far out of balance (lookups stayed
  correct, but the O(log n) depth bound was lost). It now uses a real AVL join.
- **`HttpClient.with_retry` now waits `backoff_ms` between retries.** The value was stored but
  never used, so every retry ran at once. `run` (and every verb built on it) and `with_connection`
  now sleep `backoff_ms` before each retry; 0 still retries at once. The public helpers
  `transport_with_retry`, `transport_keepalive`, `reconnect_and_retry` and `run_on`, which take
  no client, keep retrying at once.
- **`Enum.flat_map` is linear in its output.** It appended each result onto the whole
  accumulator, so 2,000 inputs took 9.3 s interpreted. It now builds the list reversed and
  reverses once; 8,000 inputs take under 0.2 s.
- **`Decimal.div` returns scale `precision`, like `div_round`, and `Decimal.parse` reports bad
  input.** `div(a, b, p)` returned scale `scale(a) + p` while `div_round(a, b, p)` returned `p`, so
  swapping one for the other changed the number of digits (`"1.00" / 3` at 2 gave `0.3333`; now
  `0.33`). New `Decimal.parse(s) : Option(Decimal)` returns `None` for `"12x"`, `""` or `"1.2.3"`,
  where `from_string` gives a silent zero.
- **`Membership.merge` is commutative on exact ties.** Two views holding the same node at the
  same creation, incarnation and status but a different `name` or `addr` merged to different
  results depending on order. The order now breaks such ties by the larger `addr`, then the larger
  `name`, so `merge(a, b) == merge(b, a)`.
- **`Stats.std_dev_safe([x])` is `Ok(0.0)`, like `variance_safe([x])`.** The two `_safe`
  functions disagreed on a one-element list (`Ok(0.0)` against `Err`). They now agree with each
  other and with the unsafe `variance`/`std_dev`, which return `0.0`. An empty list is still `Err`.
- **`Logger.format_text` and `format_logfmt` print an atom field once-coloned.** An atom field
  came out as `status=::ok`, because the formatter added a colon that `to_string` of an atom
  already prints. It is now `status=:ok`, matching `format_json`.
- **A call with too few arguments inside a nested module is a compile-time error.** In
  `mod Outer do mod Inner do ... end end`, calling a function of `Inner` from `Inner` with
  fewer (or more) arguments than it declares typechecked as a partial application, which
  March does not have: the program then failed at run time (`arity mismatch` interpreted,
  garbage arguments compiled), or the check reported unrelated type mismatches. It is now
  an `[arity_mismatch]` error ("Function `f` expects 4 arguments, but got 2."), as it
  already was at a file's top level.
- **A nested module named like a stdlib module can call its own private functions.** Inside
  `mod Parser do ... end` (nested in another module), calling one of its own `pfn`s reported
  "Module `Parser` does not export `a`", because the name was looked up in the standard
  library's `Parser`. It now resolves to the module's own function, as it already did for
  public functions and for module names the stdlib does not use.
- **A function's `needs` bound sees calls written through `import` or `alias`.** After `import Shout`, `fn quiet() needs () do log("x") end` was accepted although `Shout.log` prints; so was `S.log("x")` after `alias Shout, as: S`. Both are now `cap_bound`, as `Shout.log("x")` already was, and the module ceiling, `restrict` reach and `main`'s grant check count such calls too.
- **A nested module's name scope is judged against its nearest enclosing module.** `Outer` with `needs IO.Registry(prefix("w."))`, `Mid` with `prefix("w.x.")` and `In` with `prefix("w.")` was accepted, letting `In` register names outside `Mid`'s scope; it is now `cap_scope_violation`.
- **`no_redirects(w)` no longer gets a quoting fix.** The `prefix(w)` → `prefix("w")` fix was offered for any option with a name argument; it is now offered only for `prefix`, and other options say they take no value.
- **`Json.parse` no longer crashes a debug build on deep invalid input.** For a document the
  native fast path refuses, compiled code runs the March parser to word the error, and that
  parser recursed once per level. Unoptimized frames are larger, so a debug build
  (`--opt 0`, e.g. `forge build` without `--release`) on a green thread overflowed its stack
  on an invalid body nested about 500 levels deep, under the 512 limit meant to stop exactly
  that; one request could take a dev server down. The parser now keeps open arrays and
  objects on an explicit stack, so it uses no stack per level in any build mode or backend.
  `Err` messages are unchanged.
- **Freeing a deeply nested value no longer overflows the stack.** A compiled drop function
  released every child but the last with an ordinary call, so freeing a value nested through
  such a child (a JSON document `[[[...]]]`, a tree's left subtree, a record holding a list of
  its own type) took one C frame per level: about 5,000 levels crashed a debug build and
  20,000 a release build, whatever built the value. Types whose drop can nest now get a
  depth-taking drop (`__dropd$T`) that hands the rest of the value to a per-green-thread queue
  in the runtime (`march_drop_nested`) past 128 levels. Lists, and every type whose only
  self-reference is released last, are unchanged. Parsing and freeing a 13 KB JSON body costs
  about 3% more.
- **`Toml.parse` and `Yaml.parse` no longer overflow a debug build's stack below their
  nesting limit.** TOML arrays and inline tables, and YAML flow and block collections, were
  parsed by recursing once per level. With `--opt 0`'s larger frames a green thread ran out of
  stack before the 512-level limit: TOML arrays crashed at 511 levels, YAML block mappings at
  about 250. The open collections are now kept in a list, so parsing them uses no stack per
  level in any build mode. Results and error messages are unchanged.
- **The interpreter's HTTP server closes a WebSocket when its handler returns.** A task or a later request that kept the socket got through to the descriptor, and once the next connection reused that number its frames went to the wrong client. Now, as in compiled servers, a kept socket's `send_frame` does nothing and `recv` returns `Close(1001, "going away")`.
- **A fragmented WebSocket message arrives whole.** `WebSocket.recv` used to return the first fragment and then `Close(1002, "unknown opcode")` for the next. It now joins a message sent as several frames (RFC 6455 continuation frames) into one `TextFrame` or `BinaryFrame`, compiled and interpreted.
- **`HttpServer.spawn_n(server, n)` stops after `n` requests when compiled.** It used to serve forever, so `wait_for` hung. It also frees each request's result now (it leaked about 12 objects a request), and returns only once the child has bound the port; a child that cannot bind gives the handle `-1`.
- **A hosting actor gives back its session's epoch hold when the session closes.** `SessionNode`'s `close` read the party's tables after marking the endpoint done, and the session runner could tear the party down in between; the release was then skipped, so the host stayed on its old code epoch after a hot deploy until the hard drain deadline. It now decides whether the endpoint is hosted first.
- Refinement checking: a constructor passed to a function whose contract is about that argument (`wrap(NBranch(bm, Cons(n1, Cons(n2, Nil))), acc)`) keeps the callee's contract when one of its `Int` fields comes from a `let` of an unchecked call. Before, the whole contract was dropped and the caller's postcondition was `solver-undecided`. `Set` no longer needs its `wrap_pair` helper for this.
- Refinement checking: a call argument built with `!`, `&&` or `||`, or a constructor such as `Some(x)`, is now translated for the callee's precondition. `need_eq(x, Option.unwrap_or(Some(x), d))`, `need_b(Option.is_some(o), !Option.is_none(o))` and `need_oeq(Some(x), List.head_opt(Cons(x, xs)))` now prove; before they were skipped as `unreflectable-subject`, even when the same value bound by `let` proved.
- Refinement checking: a scalar return type that calls a reflected function only on the predicate side (`fn twice(n : Int) : {Int | _ == dbl(n)} do n + n end`) is now proved, and a wrong body is reported as a violation. Before, the contract was always skipped as `unreflectable-predicate`.
- `march repl FILE`: an `impl` in FILE of an interface a library module declares (`MARCH_LIB_PATH`) loads, and its default methods run in the interpreter REPL. It was `unknown_interface`, and its methods unbound.
- JS target: a builtin used as a function value (`List.map(xs, string_reverse)`, `let t = string_trim`) works instead of dying under node with `ReferenceError`. One with no JS implementation now fails the compile, as a direct call of it does.
- JS target: `Logger` works. Any program that logged was refused ("builtin `logger_dispatch` has no JavaScript-target implementation"); the field stack (`with_scope`, `with_fields`, `field_count`), levels, per-module levels and appenders now run under node and print what the interpreter and native binaries print.
- `march test`: a stdlib doctest no longer sees the test file's imports. A test file with `import Json` made the Simd doctest `to_string(Simd.make_i32x4(...))` reach `Json.to_string` and fail.
- `march caps` counts capabilities a package reaches through stdlib wrappers: a helper that calls `Socket.connect` now reports `IO.NetConnect`. It used to under-report the record `forge audit` reads.
- `MARCH_STRING_STATS=1` now counts string frees in compiled programs. It reported `frees 0`, so `peak_live_bytes` was really the total ever allocated (39.8 MB for `bench/string_split_fold`, now 0.8 MB).
- A call of a standard-library-internal function now says where to go instead: `@[stdlib_internal("use the handle API in `Socket`")]` adds that hint to the "is internal to the standard library" error. The socket, HTTP server and cluster internals carry one.
- **`scripts/affected.sh` maps the dispatch and hot-reload C tests.** A change to
  `runtime/march_dispatch.*`, `march_reload.*`, `march_hcr_identity.*` or their C tests used
  to select every suite, including the hour-long refinecheck. It now selects the new
  `@test/runtest-hcr-runtime` alias (and forge's tests, which use `hcr_stub.so`).
- **`scripts/gc-trace-report.py` reports fewer false leaks.** A cell the runtime raised to the
  immortal reference count before any `immortal` event was traced is now counted as immortal,
  not live. A multi-threaded program's trace is out of order on disk, so when one thread freed
  an address and another reused it, the old object showed as live. An address that was freed as
  many times as it was allocated is no longer reported. Real leaks still exit 1.
- **`march --check-json` reports allocation-contract errors.** A `cap no_alloc` or
  `@[no_alloc]` violation, which `--check` rejects, was missing from `--check-json`, so
  `forge fix` and editors saw the program as clean. `--check-json` now prints those diagnostics.
- **`march --check --disable-pass P` runs the check.** A clean `--check` of a file used to
  answer a later `--check --disable-pass P` of the same file from the cache, so the second
  run printed nothing and ran nothing. The disabled passes are now part of the `--check`
  cache key, as they already were for `--compile`.
- **`SwimDriver.dispatch` sends full-member gossip.** It sent a `Gossip` as the old tag-3
  frame, which drops the member's creation. The receiver rebuilt it at creation 0, so a
  Suspect or Dead about a restarted node was ignored. `dispatch` now writes the same
  MEMBER_GOSSIP frames as `action_frames`. `dispatch_with_load` sends that frame and then the
  load frame.
- **`ShellRender.string` and `ShellRender.raw` print the same "n more chars" on every backend.**
  The cut counted codepoints, but the remainder came from `string_grapheme_count`, which
  counts graphemes on the JavaScript target. For text with combining marks, flags or CRLF, JS
  printed a different, smaller number. The remainder is now the number of codepoints cut off.
- **New `DistLink.find_by_target(tbl, node_id, pid)`.** `find_by_target_pid` ignores the
  node, but pid numbers are per node, so with a pid 7 on two nodes it could return the wrong
  monitor. The new lookup also compares the node. The module header no longer describes
  `monitor`/`demonitor` functions that the module doesn't have.
- **`Swim.end_period` no longer re-suspects a Dead member.** When an unacked probe's target
  was already Dead, it gossiped a Suspect for it and armed a suspect timer that later
  gossiped Dead again. A target that is already Suspect or Dead is now left alone, as
  `Swim.suspect_member` already did.
- **`Plot.bar_series` and `Plot.quick_bar` draw their labels.** The label strings were
  ignored, and the x axis showed 0, 1, 2. Each bar's label is now drawn under it in place of
  the numeric ticks. `Plot.Series` has a new `categories : List(String)` field (`Nil` for a
  numeric axis), so a `Series` record written out by hand needs `categories: Nil` added.
- **New `Presence.untrack_with_state` and `Presence.leave_diff_after`.** `Presence.untrack`
  always broadcasts a leave, so a user who closed one of two devices was shown as gone to
  everyone. `untrack_with_state(pst, sock, key, pid, meta_json)` removes that connection from
  the state and announces the leave only when the user's last connection goes.
  `leave_diff_after` is the pure decision it uses. `untrack` itself is unchanged.
- **`PubSub.subscribe_state` no longer adds a pid twice.** Subscribing a pid that is already
  subscribed to the topic now changes nothing. Before, it added a second entry, so after a
  rejoin each broadcast was delivered twice and it took two `unsubscribe_state` calls to remove
  the pid.
- **`Yaml.parse` reads quoted mapping keys.** `Yaml.to_string` quotes a key such as `true`,
  `12` or `a: b` (`"true": 1`), but `parse` read that line as a quoted string and dropped the
  rest of the document. Quoted keys, single or double, now work in block mappings, including
  as the first key of a sequence item.
- **`Xml.parse` keeps a text run's leading whitespace.** It used to strip the leading
  whitespace of a text run and keep the trailing whitespace, so `<a>x <b>y</b> z</a>` lost the
  space before `z`. Text is now kept exactly. Whitespace-only text between tags is still
  dropped. Code that relied on the old trim may need a `String.trim`.
- **`Sort.timsort_by` is fast on descending input again.** A strictly descending stretch is
  now read as one run and reversed, instead of being split into one-element runs and
  insertion-sorted. On a reversed 20,000-element list, compiled, this is about 4x faster.
  Equal elements keep their order.
- **`DateTime.format` reads `%%` as a literal `%`.** `%%` used to be copied through as
  `%%`, and `%%Y` became `%2024`, so the text `%Y` could not be written at all.
- **`Http.parse_url` refuses every negative port.** Only `:-1` was refused with
  `InvalidPort`; `:-5` came back as a request with port -5. Ports above 65535 are still not
  range-checked, as documented.
- **`Range.size`, `Range.contains` and `Range.is_empty` name a zero step.** A range record
  with `step: 0` used to stop the program with a bare `division by zero` or `modulo by zero`;
  it now panics with `Range.size: step must be non-zero` (and the same for the other two),
  as `Range.to_list` and `Range.each` already did.
- **Two `extern` functions bound to the same C symbol now compile.** Binding one C
  function under two March names, or as both a plain and a `blocking` extern, declared the
  symbol twice and the program failed to compile ("invalid redefinition of function"),
  natively and under `--jit`. The interpreter already ran it.
- **`march --jit` runs a program that calls its own `extern` functions.** With
  `--ffi-c`, the first call was an internal compiler error ("`id_raw` ... is not a function
  in scope and not a runtime builtin"), and the C shim was never built or loaded; the same
  file ran with `--compile` and in the interpreter.
- **`==` in the interpreter no longer runs another type's `Eq` when two types share a
  constructor name.** With `mod A do type T = Wrap(Int) end` and `mod B do type U =
  Wrap(Int, Int) end`, both deriving `Eq`, comparing `A.Wrap` values ran `B.U`'s `eq` and
  panicked (or answered `false`). The value's arity now picks the type. Likewise a type with
  no `Eq` impl no longer borrows a same-named type's (`JsonStream.Event` compared `false` once
  `SwimDriver.Event` derived `Eq`). Compiled code was not affected.
- **`@[remote]` on an actor that also has an `@invariant` is kept.** Written after
  `@invariant(...)`, the `@[remote]` attribute was dropped by the parser, so the actor got no
  remote dispatch.
- **`march fmt` formats four more shapes it used to refuse.** Its output did not parse for a
  two-argument `Bool[p]` callback with a `needs` set (`pred : k -> v -> Bool[p] needs c`, in
  `stdlib/map.march`), a scoped capability inside a type (`needs IO.FileRead("/srv/")` lost its
  quotes), an `app` with `on_start`/`on_stop` (printed after the body), and a constructor
  pattern in `let` (`let (Pair(a, b)) = p` lost its parentheses). It now formats every
  `.march` file in the repository that parses.
- **`march fmt` keeps everything in an actor declaration.** It printed only `state`, `init`,
  handlers and `on_stop`, so it refused (or, before the round-trip check, silently deleted) a
  `supervise` block, `mailbox N policy`, `@invariant`, `@compat`, `@[remote]` and
  `@[stdlib_internal]`, and an empty `state {}`. All of them now print.
- **Compiled `to_string` of a recursive record.** A record type that contains itself
  (`type Node = { v : Float, kids : List(Node) }`, or through an `Option`) printed its inner
  records as `#<tag:0>` from a compiled binary. It now prints them as the interpreter does.
- **The TUI REPL reports a function it failed to compile.** It printed `val f = <fn>` and
  the failure only showed at the first call. It now prints the `jit error`, as the line REPL
  does, and leaves `f` undefined.
- **`DataFrame` rough edges.** `from_rows`, `from_rows_widen` and `from_json_string` match
  later rows to columns by name, not position, so fields in another order no longer land in
  the wrong column. `window` with a negative `Lag`/`Lead` shift goes the other way instead of
  panicking. `compare_values` orders mixed kinds (Null < Bool < number < String) instead of
  returning 1 both ways.
- **A failed `forge deps` keeps `forge.lock`.** When one dependency failed to fetch (for
  example, the registry was unreachable), `forge deps` still rewrote the lockfile from the
  ones it had fetched, dropping the rest and the toolchain pin. It now leaves the lockfile
  as it was and says so.
- **`WorkDispatch` routing.** `pick_dispatch_target` now picks the fresh node with the most
  spare capacity, not the better of the first and last; `pick_two` wraps a negative index
  instead of returning `None`; and `dispatch_affine` runs the call locally after a
  `DeadlineExceeded` instead of retrying a peer with an already-expired deadline.
- **`Seq.each` takes a callback of any result type, and `Flow.run` works.** `Seq.each` used
  the callback's result as its accumulator, so the callback had to return an Atom; a
  `println` callback was a type error, and so was every call of `Flow.run`.
- **`march check` and the editor report import errors.** An unresolved import, and under a
  dependency grants file a module defined twice (`dep_module_conflict`), failed
  `march --check` and a build but passed `march check FILE` silently; the language server
  showed nothing either. Both now report them, and `march-lsp` loads the grants file
  `MARCH_DEP_GRANTS` names, as the compiler does.
- **`BigInt.div` and `BigInt.mod_` accept any divisor.** A divisor of 10000 or more panicked
  with "multi-limb divisor not yet supported" (and a message that named the wrong bound).
  Both now do long division for divisors of any size.
- **An entry-module `let` used only through another `let` compiles.** With
  `let names = …` and `let label = String.join(names, ",")`, a function that used only
  `label` failed with `clang failed`: `names` was not bound in it. A function now gets every
  earlier `let` its lets' initialisers need.
- **`march --jit` runs a program with a function named like an interface method.** A user `fn show(r : Result(a, String))` crashed the JIT with SIGSEGV, and a generic `fn show(x)` returned the wrong value. `--jit` now renames such functions as the native build does.
- **A module-level `let` can use a sibling in the same module.** `let k = make(10)` beside `fn make` failed interpreted with "unbound variable: Cst.make", and `let inc2 = compose(inc, inc)` beside sibling `let`s was rejected with "Unknown module `Cst`".
- **`Crypto.verify_password` accepts a stored hash whose digest is uppercase.** It compared the digest as lowercase hex, so a hash uppercased by another tool or a database collation never verified.
- **`DateTime.parse` rejects input after the seconds field.** `"2024-01-15 10:30:45+05:00"` returned 10:30:45 UTC and dropped the offset; it is now an `Err`, like trailing input after a date.
- **`DateTime.fixed_zone_hours` and `fixed_zone_hm` check the ±14 h range**, as `fixed_zone` does. `fixed_zone_hours(1000)` built `+1000:00`.
- **`DateTime.parse_offset` keeps the sign of an offset under one hour.** `-00:30` came back as +00:30.
- **`Random.range` with `hi < lo` panics with a message.** It divided by zero, or returned a value outside the interval.
- **`ChannelServer.select_shard([])` panics with a message** instead of "modulo by zero".
- **A tuple or record bound by `let` is checked when it is passed to a refined parameter.** `let q = (x, 0)` then `need(x, q)` was skipped as unverifiable, while `need(x, (x, 0))` was proved. The checker now reads `q` as the literal, so the call is proved, or reported when the value is wrong.
- **The REPL reports a missing interface impl on the input that needs it.** `{a: 1} == {a: 1}` printed `= true`. The interpreter REPL then failed the next input with that error, and the native REPL never reported it. Both now print the error for the `==` line.
- **A record that refers to itself now works beside another type of the same name.** In
  `mod T do type Node = { next : Option(Node), v : Int } end` with a different `Node` in the
  enclosing module, `n.next`'s value lost its fields there ("This record does not have a
  field called `v`"); with a variant of the record's name in another module, the field was
  "not a record". The self-reference now always means its own record.

- **A refined protocol payload is now checked.** With `Client -> Server : {Int | _ > 0}`
  in a protocol, `Chan.send(c, 0)` is a refinement violation, like passing 0 to a function
  that needs a positive `Int`; a value received with `Chan.recv` carries the refinement as a
  fact. The same holds for `MPST.send` / `MPST.recv`. Before, the payload's refinement
  obliged nobody and `cap verified` accepted the send.
- **A path scope now holds at the system call in compiled code (native and `--jit`).**
  `File`/`Dir` operations checked a scoped path and then opened it by name, so a symbolic
  link swapped in between (by another process or another green thread) led the operation out
  of the scope. Under a path scope the operation now acts on the path the scope admitted,
  reached without following any link, and a swapped link makes it fail with
  `PermissionDenied`. Deleting, renaming or removing a link acts on the link itself, and its
  directory must be inside the scope. Unscoped programs are unchanged. The interpreter and
  `--target js` are not covered yet.
- **`Json.parse` no longer crashes the process on deeply nested input.** The parser recursed
  once per level with no limit, so a document of about 10,000 `[` (10 KB, e.g. an HTTP request
  body) overflowed the stack and killed the whole program with SIGBUS. Arrays and objects may
  now nest 512 levels deep, the same default as `JsonStream`; deeper input returns
  `Err("nesting deeper than 512 levels")`. The new `Json.parse_with_max_depth(s, n)` takes
  another limit.
- **`File.read_line` returns a long line whole, and strips `\r\n` in both modes.** A
  compiled program read through a fixed 4 KB buffer, so a longer line came back in
  pieces and a line of exactly 4095 bytes was followed by an empty one that is not in
  the file. `File.with_lines` and `File.each_line` read the same way and are fixed too.
  The interpreter kept the `\r` of a `\r\n` terminator that a compiled program removed;
  it now removes it as well.
- **Compiled `Process.read_line` returns a long line whole.** It read into a fixed 4 KB
  buffer, so a line over 4095 bytes came back as several lines, none marked as cut. Lines
  of any length now come back intact, as they already did in the interpreter.
- **A WebSocket frame header can no longer make the server allocate memory it was never
  sent.** `WebSocket.recv` used to allocate the full size a frame's header claimed (up to
  16 MiB) before reading any of the payload, so twenty connections that each sent only a
  header made a compiled server allocate 320 MiB. A frame over 64 KiB now gets memory as its
  bytes arrive. The interpreter, which had no size limit at all, now refuses frames over
  16 MiB too. A control frame (Ping, Pong, Close) over 125 bytes or fragmented is refused, as
  RFC 6455 requires. Test: `test/test_ws_frame_limits.sh`.
- **A WebSocket frame that stops arriving partway no longer hangs its connection.** Once a
  frame's first byte is in, `WebSocket.recv` gives up after `MARCH_WS_FRAME_TIMEOUT_MS`
  (default 30000) without another byte and returns `Close(1001, "going away")`. A client
  that sent half a frame used to hold the handler forever: `WebSocket.select`'s timeout
  covers only the wait for a frame to begin. Compiled and interpreted.
- **`println` and `print` no longer drop output when a write is interrupted or stdout is
  non-blocking.** A compiled program wrote each line with one `write`/`writev` and ignored
  how much it wrote, so a signal during shutdown, or a full non-blocking pipe, cut lines off
  or lost them (65 of 400 lines arrived through a non-blocking pipe). They now finish every
  write.
- **Compiled `File.exists` is true for a directory.** It tested for a regular file only, so
  `File.exists("/tmp")` was `Ok(false)` compiled and `Ok(true)` interpreted. Both now
  answer true for any filesystem entry, as documented.
- **A compiled `Float` division by zero panics instead of exiting the process.** It printed
  its error and called `exit(1)`, so one `x / 0.0` ended a whole `march test` run (every
  later test skipped) and bypassed actor supervision. It now panics like `Int` division,
  with the same message. Dividing by zero still stops the program (it does not return
  infinity).
- **An extern that returns an `Int` outside 63 bits panics instead of wrapping.** A C
  `int64_t` outside -2^62..2^62-1 has no March `Int`; it used to wrap silently to a wrong
  value. Compiled and interpreted code now panic with ``extern `sym` returned <v>, outside
  Int's range`` for every extern shape: plain, passed as a function value, `blocking`, and a
  `raises` extern's `Ok` payload.
- **A request handler that panics no longer takes the compiled HTTP server down.** A
  panic in the pipeline (`panic`, a failed match, division by zero, ...) exited the whole
  process, dropping every other connection with it. The thread-pool and event-loop servers
  now run each request under a catcher: the request gets `500 Internal Server Error`, its
  connection is closed, a line `march: HTTP handler panicked (answered 500, connection
  closed): <message>` goes to stderr, and the server goes on. Whatever the handler had
  allocated before the panic leaks (about 0.5 KiB per panic in a load test of 8,700
  panics). A stack overflow is a signal, not a panic, and still ends the process. The
  interpreter's server already answered 500; its 500 now carries the same
  `Internal Server Error` body and closes the connection.
- **`Toml.parse` and `Yaml.parse` no longer crash the process on deeply nested input.** Both
  parsers recursed once per level with no limit, so 100,000 `[` (or TOML dotted-key segments, or
  YAML `{a: `) overflowed the stack and killed the whole program with SIGBUS. Every table, array,
  mapping and sequence now counts toward a 512-level limit, the same as `Json.parse`, and deeper
  input returns an error whose message is `nesting deeper than 512 levels`. In TOML the document's
  own table and each dotted-key or table-header segment count, so `a = [1]` is two levels deep.
- **A dependency's `let _ = ...` is checked against its grant at build time.** A
  module-level `let` that binds no name was skipped by the dependency-grant check, so a call it
  made beyond the package's grant was refused only when the program ran. The build now reports
  it, naming the `let` by its line.
- **`Enum.sort_by`, `Sort.sort`, `List.sort_by` and `DataFrame.sort_by` are stable.** Equal
  elements keep their input order whether the comparator is `<` or `<=`. Before, which ties
  were reordered depended on the list's length and the comparator. `Sort.sort` no longer uses
  the (unstable) comparison networks for small lists. Test: `test/stdlib/test_text_data_fixes.march`.
- **`Bytes.from_list` is about 14× faster, and a value outside 0..255 now panics the same
  way everywhere.** It is one native pass now (16 KiB: 661 → 46 µs compiled), which also
  speeds up every remote actor message (`Node.payload` calls it). A value outside 0..255
  used to raise an error in the interpreter, keep its low 8 bits when compiled and turn
  into several bytes under `--target js`; all three now panic with
  `Bytes.from_list: <value> is not a byte (0..255)`.
- **`Regex` fixes.** `case_insensitive` no longer turns `\D`, `\W`, `\S` into `\d`, `\w`, `\s`.
  `replace_all` and `split` with a pattern that matches the empty string (`x*`) keep every
  input character (`replace_all("x*", "-", "abc")` is `-a-b-c-`, not `----`). A `$` that is
  not the pattern's last character makes the pattern invalid instead of silently ending it
  there; write `\$` for a literal dollar sign.
- **`Bytes.decode_base64` rejects input after a padded group** (`"TQ==TWFu"`) instead of
  returning the first group and dropping the rest.
- **Refinements: an element refinement in a callback parameter's domain is checked.** With
  `g : (List({Int | _ < 5})) -> Int`, the call `g(ys)` filed no obligation at all, so
  `ys : List({Int | _ < 60})` was accepted even under `cap verified`. It is now checked as a
  call to a named function with that parameter type is: a violation here, and a recorded
  skip (an error under `cap verified`) when `ys` carries no element refinement.
- **Refinements: a named function of two or more parameters passed as a callback is checked.**
  `List.fold_left(ys, 1, dec2)` with `dec2(a : {Int | _ > 100}, x : Int)` filed no
  obligation, so `dec2`'s requirement was enforced nowhere, even under `cap verified`. The
  pass is now checked as a one-parameter callable's already was: it is a violation unless
  the expected function type's domains imply the function's own parameter refinements.
  A program that passed such a function to a generic combinator is now rejected; refine the
  combinator's function-type parameter, or drop the refinement. Inline lambdas are unchanged.
  At a type-variable domain the check assumes what every source of that variable gives:
  the agreed element refinement (`List.fold_left(pos, 1, g)` with `pos : List({Int | _ > 0})`),
  or, by induction, a refinement the initial value meets and the function's own proved
  return keeps (`List.fold_left(ys, 1, keep)` with `keep(a : {Int | _ > 0}, x) : {Int | _ > 0}`).
- **Refinements: a result contract proves by induction when an `if` comes before the `match`.**
  `if idx <= 0 do Cons(e, lst) else match lst do ... end end` with a set-measure contract was
  "solver-undecided", while the same function written `match` first proved. Both shapes now
  prove, and a wrong contract in either is still not proved.
- **Refinements: a list parameter's length promise reaches the function's own result contract.**
  `fn tail_len(n : Int, xs : {List(Int) | len(_) == n}) : {Int | _ == n}` (a `match` with
  `Nil -> 0` and `Cons(_, xt) -> 1 + tail_len(n - 1, xt)`) was "solver-undecided"; it now
  proves, and so does a hand-written length function against `{Int | _ == len(xs)}`. A
  `Nil` arm that cannot be reached (`xs : {List(Int) | len(_) > 0}`) is no longer reported
  as violating the result contract.
- **Refinements: a list parameter's length promise now meets a `match` arm's length fact.**
  With `xs : {List(Int) | len(_) == n}`, the call `need(n - 1, xt)` inside `Cons(_, xt) ->`
  was "solver-undecided" although `len(xt) == n - 1` follows; it now proves, and the wrong
  call `need(n, xt)` is reported as a violation with a counterexample. This unblocks
  recursive functions over length-indexed lists (`Vec(a, n)`).
- **Hot deploy: adding a function no longer marks unrelated functions as changed.** A
  function's reload hashes took in the typechecker's internal numbering of type variables
  and the source line of every `panic`, so one new function could make `forge deploy hot`
  redeploy dozens of others (about 45 in one project) and push a small edit past the
  256-function batch limit. Both are now left out of the hash. One effect: a function that
  is not redeployed reports the line its `panic` had when it was last deployed
  (`docs/hot-code-reload.md`, "Current limitations"). The first deploy built with this
  compiler sees many hashes change once.
- **`Channel.parse` reads any valid frame.** It now uses the JSON parser, so a
  field with an escaped quote survives `parse(serialize(m))`, `"join_ref":null` (sent on
  heartbeats) is read as `""`, and whitespace or a different field order no longer gives
  `None`. The payload is still returned as the text it was written with.
- **`Js.Dom.unlisten` removes the listener.** It was a silent no-op, so handlers piled up.
  As in the DOM, `Js.Dom.listen` with the same closure value on the same element and event
  twice now adds one listener, not two.
- **`DataFrame` CSV and null fixes.** `from_csv_string` reads quoted cells (commas, newlines,
  `""`), so it reads back what `to_csv_string` writes. An empty CSV cell, a JSON `null` and a
  `NullVal` from `with_column`, `group_by` or a join stay null instead of becoming `0`, `0.0`,
  `false` or `""`. `outer_join` keeps the key of a row found only in the right frame.
- **Compiled `Csv` honours `:simple` mode.** A compiled program parsed RFC 4180 quotes even in
  `:simple` mode, where `"` is an ordinary character; it now reads files as the interpreter
  does. Test: `test/native/csv_simple_mode.march`.
- **`HttpClient.step_basic_auth` base64-encodes the credentials.** It sent
  `Authorization: Basic user:pass` in plain text, which RFC 7617 servers reject; it now
  sends `Basic ` plus the base64 of `user:pass`.
- **`HttpClient` keeps the method and body on a 307 or 308 redirect.** Every redirect was
  re-issued as a body-less GET, so a redirected POST or PUT reached its target as a GET.
  301, 302 and 303 are still followed with a GET.
- **`HttpClient.TransportError` has `SchemeNotSupported`.** `with_connection` on an
  `https://` URL returns that error, but the type lacked it, so a match the checker
  accepted as total panicked at run time. Such a match is now reported as non-exhaustive.
- **`Http.parse_url` ends the host at `?` and drops the fragment.** `http://h?x=1` had host
  `h?x=1` and no query (`http://h:80?x=1` was rejected as an invalid port); it now has host
  `h`, path `/` and query `x=1`. A `#fragment` is no longer kept in the host, path or query.
- **`Json.to_string` and `Logger.format_json` write NaN and the infinities as `null`.** They
  wrote `nan`, `inf` and `-inf`, which are not JSON, so `Json.parse` (or any JSON reader)
  rejected the whole document or log line. New `Json.number_to_string` gives a number's JSON
  text, and `Json.escape_string` the body of a JSON string literal.
- **`Channel`, `Presence` and the forge notebook server escape every control byte in the JSON
  they write.** Their own escapers handled `\` and `"` (the notebook server also `\n`, `\r`,
  `\t`), so a topic, event, status, reason or presence key holding a newline or another
  control byte produced a frame that was not JSON. They now use `Json.escape_string`.
- **`Logger.format_logfmt` escapes backslashes, newlines, CRs and tabs, and quotes a value
  holding `=`.** A message or value ending in a backslash never closed its quotes, and a
  newline split the entry into two lines, so logged input could forge a log line.
- **`Toml.to_string` escapes strings.** A string holding `"`, a backslash or a newline was
  written raw, so `"k = " ++ Toml.to_string(v)` did not parse back to `v`.
- **`Msgpack.encode` writes each `Bin` element as a byte.** A value outside 0-255 went into
  the encoded byte list as is; it is now written as its low 8 bits.
- **`Yaml.to_string` output reads back with `Yaml.parse`.** A map inside a sequence was
  misindented and lost every key after its first; a sequence under a key was not indented and
  lost the key's value and every later key; `Yes`, `True`, `NULL` and the other spellings the
  parser knows were left unquoted and came back as booleans or null; a string holding a
  newline (or CR, or a leading indicator such as `- ` or `&`) was written bare; and a
  top-level sequence started with a newline. Test: `test/stdlib/test_serializer_escaping.march`.
- **CRDTs converge.** `CRDT.ORSet` keeps tombstones, so a removed element no
  longer comes back when merged with a replica that has not seen the remove
  (a concurrent add still wins), and merging a set with itself no longer grows
  its tag lists. `LWWRegister.merge` of two concurrent writes picks the same
  value in either order. `ORSet.equal` and `PNCounter.equal` compare contents,
  not just sizes and totals. `GCounter.add` ignores a negative amount.
- **`ConsistentHash.get` wraps to the lowest position**, not the highest, for a
  key past the last node; re-adding a node replaces its value instead of
  duplicating its virtual nodes.
- **`GlobalRegistry` resolves two registrations with equal clocks the same way
  in either merge order** (it kept whichever arrived first, so replicas could
  disagree forever).
- **`NodeQueue` on a dead or closed connection** gives the queued bytes back
  (`depth` drops to 0) and refuses later sends with `Err(NoConnection)` under
  every policy; `DropOld` no longer evicts frames on a dead connection.
  `NodeSend.cast_from`'s sender table is now bounded (the last 65536 seqs).
- **`DateTime.day_of_week` is 0..6 for dates before 1970**; **`Decimal.round`
  with negative places** keeps the magnitude (`round(1234.5, -2)` is `1200`);
  **`Gen.list_of_size`** shrinks keep the requested length; **`Plot`** tick
  labels keep their sign and round instead of truncating; **`Compress`**
  `accept_encoding`/`best_encoding` are case-insensitive and read `q=0.000`
  and `Q = 0` as refusals.
- **The REPL's default (JIT) engine handles `use` and generic functions typed at the prompt.**
  `use Foo.*` no longer swallows the next line, a name brought in by `use Foo.{f}` or
  `use Foo.*` can be called on later lines, and a generic function such as
  `fn idf(x) do x end` can be called at any type instead of failing with
  `no compiled body`.
- **A caught panic no longer leaks its message.** When `__try_call_val`, `__try_call` or
  `try_finally` caught a panic whose message was built at run time
  (`panic("boom " ++ int_to_string(i))`, `todo(...)`), or one of the runtime's own panics
  (division by zero, an overflow, a failed vault operation), the compiled program kept the
  message String forever: one object per caught panic, two through `try_finally`. Depot's
  `Pool.with_conn` and `Transaction.run` catch every callback panic this way. Test:
  `test/native/caught_panic_message_leak_probe.march`.
- **A record bound by a pattern and only read through its fields is no longer leaked.**
  `match (dims, scale) do ({ w: w }, s) -> w * s end`, or `Box({ rate: r }) -> ...` over a
  constructor wrapping a record, leaked the record once per call in compiled code.
- **A record handed over in one arm of a statement `match` and only read in another is no
  longer leaked.** When a `match` was followed by more code and one arm passed an owned
  parameter on while another only read its fields, the reading arm never released it in
  compiled code: one record, and everything it held, per call down that arm. This leaked in
  the in-process session transport's crash branch (`Session.ip_step`). A value of an erased
  generic type that was only read through its fields leaked the same way, once per
  `SessionNode` offer candidate. Test: `test/native/seq_case_param_drop_leak_probe.march`.
- **A closure or generic argument a function ignores is no longer leaked.** Calling a named
  function directly with a closure (or a value of a type variable) for a parameter its body
  never uses kept one reference per call in compiled code (`pfn need(xs, keep : Int -> Bool)
  do List.length(xs) end` leaked a closure per call). Test:
  `test/native/unused_owned_param_direct_call_leak_probe.march`.
- **`HttpClient.with_connection` honours the retry budget.** A reconnect used up two retries, so
  `with_retry(c, 0, _)` still retried once and `with_retry(c, 6, _)` made 5 attempts where
  `HttpClient.get` makes 7; it now makes `max_retries + 1` attempts. After a reconnect, a
  later request on the same `do_request` opens its own connection instead of failing on the
  closed one and spending a retry, and the replacement connection is closed after its request.
  Test: `test/native/http_keepalive_retry_count.march`.
- **`Tls.https_get` returns the whole response.** It read once, so a response longer than
  one TLS record (16 KiB) came back truncated with `Ok`. It now reads until the server
  closes the connection, up to 1 MiB (`TlsReadError` past that).
- **`ClusterConn.accept_split_auth` closes the sockets it rejects.** When a peer's first
  connection was not its control connection, or its second was not the same node's data
  connection, the acceptor returned `Err` but kept one or two authenticated sockets open for
  the life of the process. Test: `test/native/cluster_accept_split_mismatch_closes.march`.
- **A nested module's record no longer replaces the enclosing module's record of the same
  name.** After `mod B do type Info = { s : String } end`, a bare `Info` in the enclosing
  module meant B's record for the rest of that module, so its own `Info` values failed
  with "expected `Info` but got `Info`". The enclosing module's `Info` keeps its name;
  B's is `B.Info`.

- **`on_stop` no longer runs in the interpreter when the stop interrupts a handler
  blocked in `receive()`**, matching compiled code, which never ran it there. Such a
  handler is abandoned where it stands and the actor dies Normal without `on_stop`: the
  state that handler would have returned does not exist. Documented as rule 6 of
  `on_stop` in the actors chapter.

- **The interpreter no longer hangs when an actor handler sends and then blocks in
  `receive()`.** It retried a handler blocked in `receive()` from its start on every
  scheduler pass, so the `send` before the `receive()` ran again each time and the
  scheduler never went idle: `Actor.stop` on such an actor, and any later `Actor.call`,
  never finished. A blocked handler is now retried only once a new message has arrived,
  and the program prints what the compiled one prints.

- **A self-recursive function that hands itself a field of a value it owns now runs in
  constant space.** In `let (a2, _) = step(a)` followed by `go(n - 1, a2)`, `go`'s
  parameter was inferred borrowed, so `go` had to release the tuple after its recursive
  call: the call left tail position and every frame kept its tuple and array alive
  (168 MB for 10,000 steps of a 2,000-element `NativeFloatArr`; 4.5 MB now). Such a
  parameter is now owned, so the tuple is released before the call, which stays a tail
  call. A value derived from the function's own borrowed parameters (a list walk's tail)
  keeps the parameter borrowed, and the benchmarks' code is unchanged. Compiled code only.

- **`hash` works on `--target js`.** `hash` on an `Int`, `Float`, `String` or `Bool` had
  no JavaScript implementation, so any program using `Hamt` or another `Hash`-keyed
  structure failed to build for the browser. The JS target now runs the native algorithms
  exactly and folds the 62-bit result into its exact Int range (bits 53 and up XORed into
  the low 53). Native and interpreted hashes are unchanged; a JS hash equals them only
  below 2^53, which matters only if a hash is stored or sent between engines.

- **The `char_*` builtins read the first byte of their argument on every engine.** The
  interpreter used to stop with "expected single-char string" on an argument that was
  not exactly one byte (`"é"`, `"12"`, `""`) where compiled code answered, and
  `--target js` used code points and Unicode classes, so `char_to_int("é")` was 233
  there and 195 natively. Now `char_to_int("é")` is 195, `char_is_digit("12")` is true,
  `""` is in no class (`char_to_int("")` is 0, the case maps return `""`), and form feed
  and vertical tab count as whitespace, everywhere. On `--target js`, `char_is_alpha`,
  `char_is_uppercase`, `char_is_lowercase`, `char_to_uppercase` and `char_to_lowercase`
  now exist, and `char_from_int(n)` builds the byte `n & 0xFF` as the other engines do
  (it built the code point `n`, so Msgpack and HTTP percent-decoding read bytes above
  127 differently there).

- **`Bytes.from_list` with a value outside 0..255 now panics the same way on every
  engine.** It used to raise `byte_to_char: 256 out of range` when interpreted, keep the
  low 8 bits when compiled, and write several bytes per bad value on `--target js`. Its
  parameter is now `List({Int | _ >= 0 && _ <= 255})`, so a value the refinement checker
  can see is out of range (a literal `300`) is a compile error, and anything else out of
  range panics with `Bytes.from_list: N is not a byte (0..255)`. It is a contracted
  panic: `cap no_panic` code may call it where the range is proved.

- **A deploy client that hangs up mid-reply no longer kills the node.** The hot-reload
  server wrote its answers without guarding SIGPIPE, so a client that closed its
  connection with a request still queued (a probe that timed out, say) ended the whole
  process silently. Its writes now fail with `EPIPE` instead (`MSG_NOSIGNAL` on Linux,
  `SO_NOSIGPIPE` on macOS), as the HTTP, shell and observe listeners' already did.

- **forge stops when a dependency's grants can't be read.** If a dependency's own
  `forge.toml` could not be parsed, the grants it makes to its dependencies were dropped
  without a word, and its calls into them ran unlimited. That is now an error naming the
  manifest. A manifest that grants nothing is still tolerated as before.
- **`march repl FILE` can call the file's functions in the default (JIT) engine.**
  A top-level function of the preloaded file was loaded by the interpreter only, so calling
  it at the prompt failed with `Unknown_callee ... is not a function in scope`. Each one is
  now compiled as a function typed at the prompt is.
- **`Random.int` gives a fresh value on every call and allocates almost nothing.** It used to
  seed a new generator from the clock on each call, so calls inside one clock tick returned
  the same number, and each call cost about 32 allocations for the seeding and warm-up. It now
  draws from a new `random_int(lo, hi)` builtin: `arc4random` on macOS, `getrandom` on Linux, a
  self-seeded generator in the interpreter, and `Math.random` on the JS backend. Natively a call
  costs 1 allocation (its `Ok`) and runs about 5x faster. `hi < lo` returns `lo`, where it used
  to return a value outside the range. `Random.int` now checks `IO.Random` instead of
  `IO.Clock`, so a caller must declare `needs IO.Random`.
- **A function stored in a record field must take as many arguments as the field is called with.** A field typed `run : String -> Int -> String` accepted both `fn (s, n) -> …` and the curried `fn s -> fn n -> …`, because the two have the same type. But `ops.run("x", 1)` calls the stored closure with two arguments, so a curried one read garbage in native code (a segfault in a Bastion test stubbing Depot's `SqliteOps`) and printed nothing interpreted. The typechecker now records how each record field is called and rejects a lambda or named function of a different parameter count stored in it (by a record literal or `{ r with … }`), as `callback_arity_mismatch`, suggesting `fn (a, b) -> …` or, for a field applied one argument at a time, `fn a -> fn b -> …`. Fields called with mixed counts, or never called, are not checked. Tests: `test/errors/callback_arity_mismatch_2.march`, `_3.march`.

- **`run_until_idle()` no longer returns while a supervisor's delayed restart is about to run.** The timer service pops a due wake entry under its lock and wakes the parked proc after releasing it. A whole idle scan could fit in that gap: it saw the proc waiting with no timer entry and no activity, and reported idle. Compiled programs then read a killed child's pid before the supervisor replaced it, which made cap_conformance `restrict_actor_restricted_for_life` and `grant_actor_restricted_for_life` fail a few runs in 1000 under load. A popped wake now counts as pending until the proc is woken.
- **A `try_finally` re-raise can no longer swallow, or double, a crash report on another scheduler thread.** The "this re-raise was already reported" flag was process-wide, so a genuine unhandled panic on one thread could read the flag a re-raise on another had just set (its crash observers were never told), and that re-raise, finding the flag clear, could be reported a second time. The flag is now thread-local. Test: `test/native/diagnostics_reraise_concurrent.march`.
- **`Logger.format_json` writes valid JSON for every string.** It escaped only `\\`, `"`,
  `\n`, `\r` and `\t`, so any other control byte (a BEL in a message, say) went out raw. It
  now escapes them the way `Json.to_string` does (`\b`, `\f`, `\u00XX`).

- **`~H` forms with `conn` in scope lost their CSRF token, and could crash when the page was freed.** The token the desugar injects after a mutating `<form>` tag (`CSRF.tag_string(conn)`, a String) was typed by its span, which holds the whole template's type, `IOList`. Since the whole-template render, the String was linked into the page as an IOList node (rendering as nothing) and released with `__drop$IOList` (a segfault in forgepm's admin pages). Injected fragments are now typed `String`. Island SSR fragments go through the same path. Test: `test/native/h_sigil_csrf_fragment.march`.

- **A busy server's timer heap no longer grows with every timed wait that ends early.** The
  scheduler's timer heap has no cancellation: a timed park that is woken before its deadline
  leaves its entry behind until the deadline passes. Since HTTP handlers became green threads,
  every request's timed waits (a pool checkout, a socket read) left one, so the heap held about
  request rate x timeout entries. On macOS a 13k req/s database route grew the heap to 524,288
  entries (24 MB) in 20 s, RSS climbed with it, and every timer push and pop paid O(log n) for the
  dead entries under one global lock. When the heap fills, it now drops the entries whose proc
  has since parked again, woken or died (the same test the timer service applies when it pops
  one), and grows only if that frees less than a quarter of it; it also shrinks once mostly
  empty. The same route now holds RSS flat at about 14 MB. `send_after` entries are untouched.

- **`Random.int` no longer returns the same value for every call within a second.** It seeded
  from the Unix time in whole seconds; it now seeds from the seconds and the nanosecond part of
  the clock, avalanche-mixed so adjacent readings give unrelated values. Calls get different
  seeds once the clock has ticked between them (about a microsecond natively and in the
  interpreter, a millisecond on the JS backend), so calls in a tight native loop can still
  repeat; thread an Rng through `Random.range` for sequences. It still needs only `IO.Clock`.

- **The event-loop HTTP server no longer drops responses for a pipelining client that reads
  slowly.** When a pipelined batch filled the connection's iovec array (about 28 small
  responses), the server flushed it with a single `writev` and ignored the result; if the
  client's receive window was full, that `writev` failed with `EAGAIN` and those responses were
  lost, after their handlers had run. The batch now stops before running a request whose
  response might not fit, and leaves that request and the ones after it in the read buffer, so
  they are served once the pending write drains. Regression test: phase C1 of the native HTTP
  e2e test, which pipelines 6000 requests at a client with a 4 KB receive buffer.

- **The event-loop HTTP server gives a connection's memory back once it is idle or closed.**
  Each connection cost about 44 KB resident, and none of it came back after the connection
  closed: on macOS, 2,000 connect-then-close connections left RSS at 94 MB (from 5 MB), and a
  `wrk -c2000` run left it at 75 MB. Three things held it. `conn_state_t` carried its 8 KB
  deferred-write iovec array and 16 KB scratch snapshot inline, and the allocation `memset`
  wrote every page of them; they are now one block allocated on a connection's first deferred
  write. The 64 KB read buffer stayed with the connection for its whole life and across
  free-list reuse; it now starts at 16 KB and is freed whenever its bytes have all been served,
  so an idle keep-alive connection holds no read buffer and malloc hands the same few hot ones
  from connection to connection. And the per-thread free list kept every closed connection; it
  now keeps at most 16. The same 2,000 connections now leave RSS at 4 MB, and so does
  `wrk -c2000`. Pipelined plaintext CPU per request is unchanged within noise.

- **The event-loop HTTP server no longer hangs a connection whose pipelined requests fill a
  read.** The read path returns as soon as one complete request is buffered, without reading
  the socket dry. When that read had filled the buffer, the remaining bytes stayed in the
  socket, and since the loop is edge-triggered no new event announced them: the connection
  hung until the client gave up. 20,000 pipelined GETs sent at once got about 3,640 answers.
  Such a read now marks the connection, and the loop re-arms its read once the buffered
  requests are served.

- **A program built with AddressSanitizer on Linux no longer dies at its first socket wait.**
  The fdwait poller thread added for prompt socket wakes was started from the waiting green
  thread's stack. Under ASan, `pthread_create` runs with every signal blocked, so when glibc
  touched a green-stack page that had not been grown yet, the stack-growth fault could not be
  delivered and the kernel killed the process: exit 139, no report. It showed up as nodes
  segfaulting in the two-node sanitize gate, and `test_scheduler_fdwait` failed every time under
  `-fsanitize=address`. The poller is now started from the scheduler's own stack, like the
  resolver thread, before the waiter takes the fdwait lock.
- **`__try_call`, `__try_call_val`, `try_finally` and the REPL guard are safe on several threads at
  once.** They shared the test harness's process-global `jmp_buf` and message buffer, saving and
  restoring them around the call, so two threads inside a catcher at the same time overwrote
  each other's: a panic, or just Darwin's `setjmp` (which reloads its return address from the
  buffer), jumped onto the other thread's stack and crashed the process. Depot's
  `Pool.with_conn` runs every query under `__try_call_val`, so any server handling database
  requests on more than one thread could crash. Each catcher now pushes a frame of its own onto
  a per-green-thread chain (per OS thread off the scheduler), and `march_panic` unwinds to the
  innermost one. Messages, the `panic: ` / `todo: ` prefix, nesting, and what is reported to
  crash observers are unchanged.

- **A socket read no longer waits up to a millisecond for data that is already there.** A green
  thread waiting on a socket (`Socket.recv_exact`, `Socket.recv`, writes that fill the send
  buffer, TLS, HTTP client reads) always parked first and was woken only when the scheduler's
  preempt daemon next drained the poller, once per 1 ms quantum. A depot query receives six
  messages with two reads each, so a loopback query took ~12 ms instead of ~0.2 ms.
  `march_sched_wait_fd` now returns at once when the fd is already ready, and a poller thread
  wakes a parked waiter as soon as its fd fires: a depot point query on loopback went from
  12.4 ms to 0.17 ms.

- **Hot deploys of functions with names longer than 255 characters.** The reload server read a
  name into a 256-byte buffer, so a deploy naming a longer one (generated names in large
  programs run to 500 characters) failed with a misleading `ERR bad_cas_hash` or
  `ERR bad_format`, and a reply line too long for its buffer lost its newline and merged with
  the next. Names up to 4095 characters now work through every activation verb, a batch,
  restart replay, `VERSIONS`, `VERSIONS_DETAIL` and `ABI_QUERY`; a longer one is refused with
  `ERR name_too_long`. `WHICH` and `SOURCE` on the observe socket take names up to 2047.

- **A closure handed to `__try_call_val` (or `__try_call`) releases what it captured.** The
  thunk's environment was treated as not owning its captures, although each one had been given a
  reference when the closure was built, so every captured value leaked one reference per call.
  depot's `Pool.with_conn` wraps its callback this way (`__try_call_val(fn _ -> callback(conn))`)
  and leaked the callback closure on every pooled query, plus a reference to the connection.
  A caught panic also frees the thunk's environment, including when the thunk does more work
  after the call that panicked.

- **An oversized HTTP request now gets a 413 in every mode.** The event-loop server closed
  the connection without a response, and the thread-pool server sent none over TLS. The
  event loop also no longer keeps a read buffer grown for a large upload once the request
  is served.

- **The scheduler's pid table no longer grows with every proc ever spawned.** It was one array
  indexed by pid; pids are never reused, so it doubled with the highest pid and kept every
  superseded copy, about 16 bytes per spawn for the life of the process. A server that spawns a
  task per request (each checkout from depot's `Pool` runs one) grew without bound. The table is
  now a directory of 512-pid chunks, and a chunk is freed once its procs are gone, so it tracks the
  procs alive. Walks over it (idle detection, hot-reload stops) now skip empty ranges.
- **`run_until_idle()` waits for a proc a timer is waking.** Between a timer firing and the wake
  it delivers, the parked proc looked idle with no timer pending, so `run_until_idle()` could
  return before, for instance, a supervisor's delayed restart had run (about 1 run in 100 under
  load, after a kill).
- **An HTTP server no longer holds a scheduler thread for its whole life.** The thread-pool
  server's accept loop sat in `select()` on the main green thread, and the event-loop server
  waited for its threads with `pthread_join` there. Either way one scheduler thread was gone for
  good. The runtime starts one scheduler per CPU, so on a one-CPU machine none was left, and
  anything a handler started on the scheduler (`Task.async`, `actor_call`, a depot `Pool`
  checkout) waited for ever: every database request in forgepm hung on a 1-vCPU host. The accept
  loop now runs on its own OS thread, and both servers wait through the new
  `march_sched_join_threads`, which joins on a helper thread while the green thread parks.
  New one-scheduler cases in the pooled-actor HTTP tests (`MARCH_NUM_SCHEDULERS=1`, both servers).

- **An expired `Vault` entry is freed, not just hidden.** It used to stay in the table, value and
  all, until the same key was written or dropped. A read only skipped it, because it holds the
  shard's read lock, and nothing swept. A cache keyed by request path kept every entry it ever
  stored. Now each write sweeps its own shard of the table, at most once a second, and a read
  that finds its key expired unlinks it. Either way the stdlib's reap releases the value with its
  typed drop. `Vault.incr` now reaps too, and the module doc no longer claims that expired entries
  are "evicted on access". A table that is never written again keeps its expired entries until it
  is closed.
- **Compiled HTTP servers free the procs their handlers spawn again.** `HttpServer.listen`
  holds a scheduler thread until shutdown (the accept loop, or the event loop's `pthread_join`).
  That thread kept its last quiescent-state announcement for ever, which pinned the reclaim epoch:
  no proc that exited afterwards was freed, about 550 bytes per task a handler spawned. Every
  checkout from depot's `Pool` runs one, so the pool leaked on every request. The thread now
  leaves QSBR mode for the blocking stretch (`march_reclaim_block_begin`/`_end`). The pooled-actor
  HTTP test now checks that the dead procs are freed.
- **`File.write` and `File.append` now return `Err` when the write fails.** They buffered through
  stdio and checked only how many bytes were buffered, ignoring the result of the final flush, so
  a write the kernel refused (a full disk, an I/O error, a file-size limit) came back `Ok` with the
  data lost. Every step is now checked, in compiled code and in the interpreter, and the failure
  is an `IoError` carrying the path and the OS reason. The payload also goes to the kernel in a
  single write, so lines appended by concurrent writers no longer interleave.
- **TCP client sockets no longer stall ~40 ms per request on Linux.** `Socket.connect` /
  `Socket.connect_timeout` (and so `Tls.connect` and every HTTP client) left Nagle on. A client that
  writes a request as several small writes and then waits for the reply, as depot does for every
  Postgres query (Parse/Bind/Describe/Execute/Sync), had every write after the first held until the
  peer's delayed ACK, ~40 ms on Linux: forgepm paid 42 ms per query. Client sockets now set
  `TCP_NODELAY` after connecting, as accepted HTTP server sockets already did, in both the compiled
  runtime and the interpreter. macOS loopback never showed it. Regression test:
  `test/native/tcp_client_nodelay.march` (825 ms for 20 round trips on Linux before, a few ms after).
- **`forge fix` no longer writes a capture set that rejects every caller of a callback with three
  or more arguments.** For `f : A -> Int -> Int -> B` the `capture_into_pure` fix wrote
  `f : A -> (Int -> Int -> B needs ()) needs c`, which then failed each call site with
  `capture_exceeds_param`. It now writes `f : A -> Int -> Int -> B needs c`.
- **Refinement checking no longer stalls on a record or tuple with a `Float` field.** z3 4.16.0
  can loop forever building the counterexample for such a query; each one cost a 60-second wait,
  ended in a `solver_unavailable` warning, and was paid again by every file that loaded the
  library (`forge fix` on one project took 14 minutes). The verdict is now taken without the
  model, and the model is given one second. `march --check` on that project's first file went
  from 184 s to 13 s cold.
- **`forge test` no longer asks a test module to declare capabilities its tests never use.** In a
  test build, every capability used anywhere in the program was charged to the test module
  (`cap_ceiling`: a Markdown test was asked for `needs IO.NetListen` because the library also has
  a dev server). The module that makes the call is charged, as in a release build. A test that
  really performs IO still needs the line: a test file runs under its module's `needs`.
- **A top-level function of yours named like a Prelude function (`map`) no longer breaks
  the Prelude or its capability checks.** Compiled, `println` of a list called your `map`
  from inside the Prelude's `impl Show(List)` and crashed with SIGSEGV. The capability
  checks also merged the two functions, so a file-reading `map` made
  `restrict IO.Console do println("x") end` fail with "`println` needs `IO.FileRead`", and
  `main`'s grant reported a false chain through `show`. The Prelude no longer calls a name
  you may shadow, the check that rejects a shadowed name the Prelude does call now also
  looks inside its `impl` blocks, and your function keeps its own capability row.
- **The compiled capability ceiling charges a function passed as a value.** A nested module
  that handed a capability-bearing stdlib function out as a value (`apply1(File.read, p)`)
  built under the ceiling, although the same call wrapped in a lambda was refused, and
  `--check` refused it too. The module passing the function now answers for its authority.
- **User code can no longer open the standard library's own Vault tables by name.** Code
  holding `IO.Mut` could `Vault.open("node_queue_sinks")` (or any `net_kernel_*`,
  `session_node_*`, `cluster_node_*` table) and read or replace a cluster node's internal
  state. Those tables now live under the reserved prefix `__march.`; opening a `__march.`
  name from user code returns `Err(CapError("IO.Mut", name, ByVaultType, "the name is
  reserved for the standard library"))`, through `Vault.open`, `new`, `whereis`, the `ns_*`
  helpers and `Config.new_store`, and a literal one is the compile-time error
  `cap_reserved_name`. New: `NodeQueue.local_sinks()` counts this process's live local
  (loopback) queues, and `SessionNode.offer_keys()` the entries its session offers hold.
- **`@[deprecated("...")]` on an `actor` is now a parse error.** It was accepted and
  dropped, so no use of the actor ever warned. The attribute marks functions only (as the
  errors for a `type` and a `mod` already said); the hint says what to do instead.
- **A literal URL outside a scoped dependency grant is reported at compile time through every
  `@[net_dest]` entry point.** The check knew its entry points from a hand-kept list that
  missed `HttpTransport.simple_get_scoped`, so such a call was refused only at run time. The
  list is now read from the `@[net_dest(url)]` attribute (`dep_grant_scope`).
- **`cap_restrict` errors point at the reference that is the problem.** When a `restrict`
  block called a local `fn go` and later the top-level `go`, the caret was on the local call; a
  function used as a value was reported at the `restrict` keyword. Both now point at the
  reference itself. The `let?` hint for a computed scope prints a non-ASCII string as written,
  not as byte escapes.
- **The interpreter's memo of `restrict` layers is bounded**, so a long REPL session that keeps
  defining functions with `restrict` blocks no longer grows it for the life of the process.
- **The in-browser March launches with an authority.** The "Try it" REPL never set a launch
  authority, so a `main` with a scoped request (`needs IO.Mut("allowed")`) was not held to it.
  The session now launches as the terminal REPL does, and a `main` that declares `needs` runs
  under its own request.
- **A host-scoped module may use a socket it was handed.** `Socket.write(s, ...)` and
  `Tls.connect(s, ...)` in a module with `needs IO.NetConnect("host")` were refused with
  `cap_host_unproven`, though a `Socket` can only come from a checked open. Opening a
  connection is judged as before.
- **Interpreted and compiled runs agree on the frame of a function named `main`.** The
  interpreter ignored the `needs` clause of every `main`; only the entry `main`'s clause is the
  launch request. A scoped clause on another module's `main` is now enforced in both.
- **Interpreter-mode `forge test` no longer runs the stdlib's doctests in every test file.**
  `march test` (and `MARCH_TEST_INTERPRETER=1 forge test`, `forge test --coverage`) ran the
  stdlib's roughly 2,400 doctests once per project test file, in that file's scope, so a test
  file that declared its own `identity` or `filter` failed doctests it did not write. A project's
  test file now runs its own tests and the doctests of the project's code. The stdlib's doctests
  still run from the stdlib's own test files.
- **`forge audit` compares dependency grants as scopes, not as text.** Replacing a grant entry
  with a narrower one (`IO.Network` with `IO.NetConnect("a.test")`, a directory with one inside
  it) was reported as "its grant now ALSO allows" and failed the audit, as did reordered scope
  options or a path written with a trailing `/`. An entry is now new only when no recorded
  entry contains it.
- **`march dap` reads `MARCH_LIB_PATH` and `MARCH_DEP_GRANTS` from the launch configuration's
  `env`.** The debug adapter took the dependency grants only from the server's own environment
  and loaded no library-path modules, so a program that calls a dependency could not be
  debugged. Each launch now loads the modules on the library path and installs that launch's
  grants.
- **REPL: `:load FILE` runs the dependency-grant checks.** `march repl FILE` checked its entry
  against the dependency grants before loading it, but a file loaded later with `:load` or
  `:reload` skipped the check (a violation was still refused at run time). Under grants, `:load`
  now refuses a file with a `[dep_grant_…]` or `[dep_module_conflict]` diagnostic, in the JIT and
  the interpreter REPL, and the session continues.
- **Editor: capability errors on `main`'s grant and on a function's `needs` bound now show while
  you type.** The language server's edit-time check skipped the checks `march --check` runs at
  the end of a module, so `cap_grant`, `cap_grant_exceeded` and `cap_bound` appeared only on the
  command line.

- **Control-plane `STATUS` no longer shows a failure a node has recovered from.** The
  leader kept a node's failed step from an earlier, halted release even after a later
  release succeeded on that node. It now drops it once the node reports no failure while
  holding a newer release.

- **`forge notebook FILE` renders a notebook again.** The command read the file name as an
  unknown subcommand, the renderer no longer typechecked, and a cell that printed was a
  capability error. All fixed; `examples/intro_notebook.mnb` renders with every cell
  evaluated, and a test runs it.

- **A nested supervisor starts its children under the interpreter.** With `Top` supervising
  `Mid` supervising `Leaf`, `march run` and `march test` created `Mid` without its `Leaf`
  (the child field kept its `init` value), on the first spawn and on every restart of `Mid`.
  Compiled programs were not affected.

- **Browser (wasm32) programs can split, trim and parse strings.** The wasm32 runtime's
  `String.split`, `split_first`, `replace`, `replace_all`, `trim`, case conversion,
  `repeat`, `reverse`, padding, `last_index_of` and `to_float` were stubs that returned an
  empty list, the input or `None`, so a program that parsed text computed wrong results
  without an error. They now match the native runtime. `String.index_of` and `to_int`
  were wrong there too (a miss came back as `Some`, `"12abc"` parsed as 12) and are
  fixed. One limit remains on wasm32: an `Int` inside `Some` keeps 31 bits, so
  `String.to_int` fails for a value outside `[-2^30, 2^30)`.

[Unreleased]: https://github.com/march-language/march/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/march-language/march/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/march-language/march/releases/tag/v0.1.1
