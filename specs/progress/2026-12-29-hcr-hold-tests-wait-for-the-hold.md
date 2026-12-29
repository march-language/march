# The HCR hold tests wait until the hold is taken

Logged 2026-12-29.

`test_held_proc_defers_marker` in `test/test_hcr_migrate_order.c` failed four checks on a
macOS runner (CI job 162179493474). It sent `MSG_HOLD`, slept 20 ms, and then published an
activation with a 30 ms soft deadline. The runner did not run the actor in that time. The
deadline advanced it first, so there was no hold to defer the marker. The runtime was right.

The other tests that take a hold had the same fixed sleep. They now call `hold`, which returns
once the handler has taken the hold, as `gate` already did for `MSG_GATE`. The held test also
waits for its messages to be handled and deferred instead of sleeping 50 ms.

Control: with 16 actors that keep every scheduler busy for 120 ms before the hold, the old test
fails three of the four checks on Linux, 3 runs of 3, and the new one passes 3 of 3.
