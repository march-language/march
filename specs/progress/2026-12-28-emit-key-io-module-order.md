# The pre-emit key no longer depends on the order modules were checked in

`Tir.tm_io_fns`, the names of the program's IO modules, is part of the module record that every unit's
pre-emit key hashes. The driver listed them in the order of the type checker's table. A build that uses
the dependency typecheck layer checks the dependencies first, so the order changed when a layer came
into use, and with it the key of every unit: the first builds after a dependency or compiler change
emitted all 8 of forgepm's units, 7 of them to the same text as before (about 2.5 s with other work on
the machine).

Nothing reads the list as anything but a set, so the driver sorts it.

Test: `test/test_typecheck_layer.ml`, "split build: off, cold and warm have the same pre-emit key
parts".
