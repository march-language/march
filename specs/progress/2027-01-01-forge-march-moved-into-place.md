# forge tests failed while dune was still linking forge-march

CI job `test (ubuntu-24.04, forge)`, 2027-01-01: three tests (`cap_sandbox` 18
and 19, `appledouble` 1) failed together with

    forge: cannot run .../forge/bin/forge-march: Permission denied

Not every test that runs forge depends on `forge/bin/forge-march`, so dune may
run one while it builds that file. forge uses the program when the file exists
beside it. The rule had the linker write there directly. GNU ld creates its
output with mode 644 and makes it executable at the end, so for about 0.3 s the
file existed and could not be run. `lld` has no such moment, which is why this
does not show on a machine that has it.

The rule (`forge/bin/dune`) now builds under its private HOME and moves the
finished file into place. A test sees no file, and forge uses its OCaml code, or
the whole program.

Checked by running the rule's command with GNU ld while polling the file's mode:
before, absent, 644, 755; after, absent, 755.
