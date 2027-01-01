---
layout: docs
title: "duplicate_test_module"
permalink: /docs/errors/duplicate_test_module/
---

# `duplicate_test_module`: two files of a test run declare the same module

`forge test` loads every test file, and the helpers beside them, into one program. Only one
module of a program can have a given name. With two, the tests of one file would not run.

## A program that triggers it

`test/a_test.march`:

```march
mod Tests do
  test "one" do assert 1 + 1 == 2 end
end
```

and `test/b_test.march`:

```march
mod Tests do
  test "two" do assert 1 + 2 == 3 end
end
```

`forge test` reports:

```text
Two files declare `mod Tests`: `test/a_test.march` and `test/b_test.march`.
[duplicate_test_module]
```

## The fix

Rename one of them. The usual name is the file's: `mod ATest` and `mod BTest`.

The same error is reported when a test file has the name of a module in `lib/` or of a helper.

See also: [modules](../modules.md#the-entry-module).
