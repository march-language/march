# A keyword used as a record field name gives a parse error with no hint

`strategy` is a keyword. A record type with a field of that name does not
parse:

```march
mod Kw do
  type KwRec = { strategy : Int }
end
```

```
$ march k.march
-- SYNTAX --- k.march
I got stuck here: [syntax_error]
```

When the file is loaded from `MARCH_LIB_PATH`, all that is printed is

```
[lib] /path/project.march:30: parse error
```

and then every use of the module is reported as `Unknown module`. Neither
message says that `strategy` is reserved, and the line given (30) is the
continuation line the field is on, in a type that starts two lines earlier.

Found porting forge's project loader (`forge/march/project.march`), whose
hot-reload record has a `strategy` field in OCaml. The fields are named
`hr_...` there.

Wanted: "`strategy` is a keyword and cannot be a field name" at the field,
the way a keyword used as a variable name is reported; and the same
diagnostic for a library file as for the entry file.

The same happens for a function named with a keyword: `pfn within(root, dir)`
stops at `within` with the bare "I got stuck here". Found porting
`Cmd_build.within` (`forge/march/build_paths.march`, where it is `is_under`).

## Fixed (2026-12-31)

A keyword where a name is expected now gives "`strategy` is a keyword, so it cannot be used
as a field name.", at the keyword, with the note "Choose another name, such as
`strategy_`." (`keyword_as_name` in `lib/parser/parse.ml`, and its port in
`selfhost/parse.march`). It covers field, function, variable and parameter names. After a
comma the parser cannot tell which kind it is, and says "a name".

A library file prints the same sentence on its `[lib] FILE:LINE: parse error:` line, now
with the keyword's own line. It still prints one line and not a full diagnostic.

Tests: `test/errors/syntax_error_12` to `syntax_error_15`.
