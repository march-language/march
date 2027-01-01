`[P2]` A map or list whose values are pairs holding a list is not read by the checker (2027-01-01)

Met in `CRDT.ORSet`, whose map held `(elem, List(String))`.

    @[lemma]
    pfn e4(m : Map(String, (Int, List(String))), k : String, e : (Int, List(String)))
      : {Unit | !Map.well_formed(m, Map.str_cmp)
                || Map.raw_get(Map.raw_insert(m, k, e, Map.str_cmp), k, Map.str_cmp) == Some(e)} do
      Map.str_get_after_insert(m, k, e)
    end
    -- skip reflect-fuel. With (a, Int) as the value: proved. With a constructor
    -- `Kept(a, List(String))` as the value: proved.

A recursive function over `List((String, (Int, List(String))))` is not unfolded either, even
in its `Nil` case (`none != Nil || cnt(none, n) == n` is skipped), while
`List((String, (Int, Int)))` and `List((Int, List(String)))` are fine. The skip gives no
reason (`reflect-fuel`).

`ORSet` now stores a private constructor instead. What is needed: the tuple sort at a
component that is itself a datatype instance, or a skip that names the type it could not read.

Related, same session: a recursive function that names `Map.str_cmp` in its body (rather than
taking the comparator as a parameter) is reported "not reflected: calls itself, which is not
reflected", which does not say why either.
