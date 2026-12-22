# Compiled: releasing a payload atom frees its cell and leaks its payload

`[P3]` Found by `test/native/kill_shapes.march`. This leaves one string live per call, with no
kill involved:

```march
let at = :tag(a ++ "5", [a ++ "6"])
String.byte_size(to_string(at))
```

An atom that is matched on is fine: the arm takes the payload. One that is only released has no
drop function, because `Drop` knows no layout for `Atom`, so the cell is freed alone.

Done when the loop above leaves nothing live. `kill_shapes`' "record, tuple, option, atom" limit
can then go back to 20.
