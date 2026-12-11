---
layout: docs
title: "cap_reserved_name"
permalink: /docs/errors/cap_reserved_name/
---

# `cap_reserved_name`: a table name the standard library keeps for itself

Named Vault tables whose names start with `__march.` belong to the standard
library: the cluster's control plane, sessions, the node queue and the net
kernel keep their state in them. User code may not open one by name, whatever
its `IO.Mut` authority. This error reports a literal `__march.` name passed to
`Vault.open`, `Vault.new`, `Vault.whereis`, the `Vault.ns_*` helpers or
`Config.new_store`.

## A program that triggers it

```march
mod Main do
  needs IO.Mut

  fn main() do
    let sinks : Result(Vault(Int), CapError) = Vault.open("__march.node_queue_sinks")
    ()
  end
end
```

## The fix

Choose a name outside the reserved prefix:

```march
mod Main do
  needs IO.Mut

  fn main() do
    let sinks : Result(Vault(Int), CapError) = Vault.open("my_app.sinks")
    ()
  end
end
```

## Why the rule exists

A named table is shared by every part of a program that opens it. If user
code could open the standard library's own tables, it could read or replace
the state a cluster node keeps for itself (its queue sinks, its MAC keys, its
session handlers) without going through the API that guards it. A name built
at run time is refused when the table is opened: the call returns
`Err(CapError("IO.Mut", name, ByVaultType, "the name is reserved for the
standard library"))`.

See also: [the language reference](../capabilities.md).
