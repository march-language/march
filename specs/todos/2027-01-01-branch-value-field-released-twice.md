# Compiled: a record field that is the value of a branch is released twice

`[P1]` Memory corruption in ordinary code. Found while moving `forge cap inspect` to March: `forge-march` aborted with
`march: local RC underflow` after it had printed its output, for one input out of twenty.

```march
mod Tiny do
  needs IO.Console

  type Facts = { name : String, text : String }
  type Answer = Nothing | Found(Facts)

  pfn say(s : String) : Unit do
    Authority.ignore(println(s))
    ()
  end

  pfn tell(a : Answer, plain : Bool) : String do
    match a do
      Nothing -> ""
      Found(f) ->
        say(if plain do f.text else "no" end)
        f.text ++ f.name
    end
  end

  fn main() do
    Authority.ignore(println(tell(Found({ name: "n" ++ int_to_string(1), text: "t" ++ int_to_string(1) }), true)))
  end
end
```

`march --verify-tir --emit-llvm tiny.march` reports it:

```
in `tell`: [tir-perceus] rc-balance/over-release: `a` on path `case a: Found > case plain: True`: a field of it is the
arm's result, not dup'd (the case binding would own a borrowed reference)
```

After Perceus:

```
let $t1 : String = case plain of
  True() -> f.text
  _ -> "no" in
let $rc_2 : () = say($t1) in
dec_rc $t1;
```

`$t1` owns its value (the other arm is a literal) and is released after the call. The `True` arm gives it a field of `f`
without an `inc_rc`, and `f` releases that field again. The IR agrees: a plain `load` of the field, then
`__march_rc_decrc_local`. This small program still prints the right text. It reads the string after it was freed, and
nothing has reused the memory.

It needs the record to come from a `match` on a parameter that is borrowed. `let t = if plain do f.text else "no" end` has the
same shape.

Done when the verifier is quiet on the program above, with a snapshot of `tell` after Perceus and a compiled test under
`MARCH_SANITIZE=1`. Then the two writes in `ForgeCapBinary.inspect` (`forge/march/cap_binary.march`) can be one again.

`march --verify-tir` over the whole of `forge/march/forge.march` reported this in one function and nothing else. CI does not
run it there. It would have found this before the program ran.
