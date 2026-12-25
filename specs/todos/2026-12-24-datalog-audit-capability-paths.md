# Datalog: "which dependency brings in this capability, and by which path"

`ForgeDepgraph` (`forge/march/depgraph.march`) holds `depends/2` only. With a `needs(package, capability)` fact
per dependency, from the capability baseline `forge audit` already reads, one
rule answers the question, and `explain` gives the path:

    brings(P, C) :- reaches(root, P), needs(P, C).

Not done with the first forge flags because it needs the audit code's view of
each dependency's declared capabilities, which `forge tree` does not load.
