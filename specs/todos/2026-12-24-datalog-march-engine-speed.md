# Datalog: the March engine is about 18 times slower than the OCaml one

Transitive closure of a 500-node chain (125,250 facts), compiled with
`--opt 2`: 4.6 s in `stdlib/datalog.march`, 0.25 s in `lib/datalog/datalog.ml`.
Sorting the result for `facts` adds about 2 s more. Interpreted, a 60-node
chain takes about 25 s, so the port test compiles its driver.

A callgrind profile of a 120-node chain puts the time in the persistent `Map`,
not in the join:

- `Map.list_nth_safe` and `Map.list_replace_at`: about 25% of instructions.
  The map's nodes are lists, so each step down the trie walks one.
- `__dropd$HEntry...`, `mi_free`, `march_alloc`: about 25%. An insert copies
  the path instead of updating it in place, which suggests the map is shared
  when `{ r with members: mput(r.members, k, row) }` runs.
- building the string key of a row: under 5%.

Things to try, in order of expected gain:

1. Find why the insert is not in place (`march --rc-trace`, the `compiler-rc`
   skill). If the record update keeps the old map alive, taking the field out
   first may be enough.
2. Give `Map` array nodes. This helps every March program, not only this one.
3. Intern constants as integers so rows hash without building a string.
4. Keep `rows` and index buckets oldest-first so a scan needs no reversal for
   a stable order (also makes `explain` pick the same proof as OCaml).

Done when the 500-node chain runs in under 1 s compiled.
