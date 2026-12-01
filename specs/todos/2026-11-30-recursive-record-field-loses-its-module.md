`[P2]` A recursive record field loses which record it means

A record field that mentions the record's own type stops unfolding at a nominal `TCon` with the
bare name, so a later field access looks the name up in the flat type namespace again. Two
programs fail the typecheck for it.

Another type of the same name at the referrer:

```march
mod Main do
  mod T do
    type Node = { next : Option(Node), v : Int }
    fn leaf() : Node do
      { next: None, v: 3 }
    end
  end
  type Node = { name : String }
  fn v_of(n : T.Node) : Int do
    match n.next do
      Some(m) -> m.v        -- This record does not have a field called `v`.
      None -> n.v
    end
  end
end
```

A variant of the same name elsewhere:

```march
mod Main do
  mod Geo do
    type Kind = Round | Square
  end
  type Kind = { label : String, up : Option(Kind) }
  fn top(k : Kind) : String do
    match k.up do
      Some(p) -> p.label    -- `p` has type `Kind`, which is not a record.
      None -> k.label
    end
  end
end
```

Both failed before the 2026-11-30 record fixes (the second with a different message) and still
fail after them (checked with the compiler built from `f5aa55ad8` and with the fixed one).

Where to look: the `expanding_records` arm of `surface_ty` in `lib/typecheck/typecheck_unify.ml`
returns `TCon (canon_name, args)`, and `expand_record` in the same file refuses a name that also
names a variant. Records have no nominal identity (`lib/typecheck/typecheck_nominal.ml` covers
variant types only), which a full fix probably needs.
