---
layout: cookbook
title: "Cookbook: Capabilities"
permalink: /docs/cookbook/capabilities/
---

# Capabilities

Declare the kinds of IO a module uses with `needs`. The compiler checks those
declarations and the program's launch request. At runtime, checked operations
can return a `CapError` if the current authority refuses the request.
[Capability reference]({{ site.baseurl }}/docs/capabilities/)

---

## Declaring requirements

Use a module-level `needs` declaration to cover the module's operations. A
function can declare a narrower bound in its signature. `File.append` returns
an outer result for the capability check and an inner result for the write.

<!-- repl:skip -->
```march
mod Log do
  needs IO.FileWrite

  fn write_log(msg : String) : Result(Result((), File.FileError), CapError) needs IO.FileWrite do
    File.append("app.log", msg ++ "\n")
  end
end
```

The compiler follows `IO.FileWrite` through callers when checking `main`'s
grant. A launch grant can narrow that authority to specific paths.

---

## Proof capabilities

`proof cap` declares a proof that its defining module can mint with
`mint_cap()`. Use the qualified `Module.Name` even inside that module.

```march
mod Admin do
  proof cap AdminCap
  needs Admin.AdminCap

  fn make_cap() : Cap(Admin.AdminCap) do
    mint_cap()
  end

  fn approve(_admin : Cap(Admin.AdminCap), request : String) : String do
    "approved: " ++ request
  end
end
```

Callers pass a proof issued by `Admin` to `approve`. The issuer decides who
receives one.

---

## Realtime exclusion

`Tagged(X, Realtime)` marks a realtime function. The compiler rejects a realtime
signature that also asks for `Alloc`, `IO`, or `Panic`.

```march
fn process_sample(buf : Tagged(Buffer, Realtime)) : Tagged(Buffer, Realtime) do
  -- allocating here would be a compile error
  transform(buf)
end
```

Use a `cap no_alloc` contract to check allocation in the compiled function.
[Realtime capabilities]({{ site.baseurl }}/docs/capabilities/#specialization-tags-realtime-exclusion)

---

## Pass a proof to a plugin runner

```march
mod PluginDemo do
  mod Plugin do
    proof cap PluginCap
    needs Plugin.PluginCap

    fn grant() : Cap(Plugin.PluginCap) do
      mint_cap()
    end

    fn run(_cap : Cap(Plugin.PluginCap), code : String) : String do
      "received: " ++ code
    end
  end

  mod Main do
    needs IO.Console
    needs Plugin.PluginCap

    fn main() : Unit needs IO.Console do
      let cap = Plugin.grant()
      let received = Plugin.run(cap, "1 + 1")
      Authority.must(IO.puts(received))
    end
  end
end
```

`Plugin.run` takes a proof, and the checked console call uses the program's
current IO authority. For process confinement, see the OS sandbox options.
[Capability Enforcement]({{ site.baseurl }}/docs/capability-enforcement/)
