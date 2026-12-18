# `[P2]` `Toml.to_string` and `Yaml.to_string` write floats that parse back to a different value (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

`Toml.to_string(TFloat(0.1 +. 0.2))` and `Yaml.to_string(YFloat(0.1 +. 0.2))` both give
`"0.3"`. Both docs promise that `parse` reads the output back to the same value. They use
`float_to_string` (about 12 significant digits); `Json` has a shortest-round-trip printer
(`Json.number_to_string`) that both could share.
