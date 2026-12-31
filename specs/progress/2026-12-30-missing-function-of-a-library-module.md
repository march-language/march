# A missing function of a library module was reported as an unknown module

2026-12-30. Found while porting forge.

`Lib.b()`, where the module `Lib` is there and has no `b`, gave
``Unknown module `Lib`. Did you mean `Cli`?``, and `forge fix` offered `Cli.b`. The same
for a module nested in the file. `qualified_error_msg` (`lib/typecheck/typecheck_env.ml`)
asked the registry, which holds the stdlib only.

It looks at the names in scope now, and says what a stdlib module gets:
``Module `Lib` does not export `b`.``, with the public names that are a misspelling away.
A module that exports nothing and has no private member is still reported as unknown.

A name of one letter is no longer taken for a misspelling of another one: the suggestion
for `Lib.b` would have been `Lib.a`, and `forge fix` applies suggestions.

Test: `test/errors/unknown_qualified_name_8.march`, `unknown_qualified_name_9.march`.
