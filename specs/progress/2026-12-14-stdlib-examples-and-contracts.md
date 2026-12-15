# Standard-library examples and contracts

Module introductions now include complete programs for collections, parsing and
serialization, file and process IO, HTTP, distributed state, and browser APIs.
A `march native` fence marks a program that runs locally. A `march js` fence
marks an example compiled for a browser. The doctest command checks native
program output and compiles browser examples. The runner gives each program an
isolated working directory and HOME.

Added REPL doctests for MessagePack, length-prefixed framing, seeded randomness,
and process identifiers. They cover successful cases and boundary conditions such
as a partial frame, trailing input, and equal bounds for a random draw.

Range constructors expose the returned bounds and step. `List.empty`,
`List.singleton`, `Option.to_list`, and `Tuple.to_list` expose result lengths
or bounds on those lengths. The new lemmas cover Option and Result fallbacks,
conversion of successful results to options, HTTP status classes, and global
process identity.
The manifest records the checked proofs.

## Full sweep

The corpus audit measures six enforced sites in the Prelude entry. The sweep
uses the compiler's executable-relative stdlib lookup so it can distinguish
the entry from the loaded Prelude, even when the shell sets `MARCH_STDLIB`.

The doctest runner now reports a failure when an example specifies a primitive
value and the REPL produces no value. Corrected examples to match variants or
read fields they can check, pass generator state directly, and consume linear
ring buffers within the expression that creates them.

The standalone examples also cover chunked JSON, parser combinators, HTML
templates, bounded buffers and linear maps, stable sorting, seeded property
tests, and merging replicated counters. They use in-memory inputs and fixed
seeds so the runner can check their output without a live service.
The docs' Try it panel calls the entry point of a complete module and shows
its printed output. Examples that need the native runtime use the native fence.

The coverage pass added standalone programs to 59 more modules, including the
GPU CPU reference API. There is now a standalone example for 140 of 142 source
modules. `LazyNicheProbe` is a
compiler regression fixture. `NodeCall` is internal to the cluster transport,
and examples use `ClusterNode` for the public API. The three JavaScript-target
examples exercise DOM events, Canvas drawing and Web Audio.

The browser REPL's 32-bit integers limit which transcripts it can run.
The pure `Gen` transcripts pass a small seed record directly. The random
number, MessagePack, frame encoding, and global PID wire-format examples use
native programs with checked output.

The TIR snapshots record the shifted panic locations in `List` and `Bytes`
after the documentation additions.

The refinement resolver prefers the stdlib entry file's own declarations when
they share a name with the Prelude. This lets direct checks prove the
`Option.unwrap_or` and `Result.unwrap_or` lemmas. The scoped assertion test
checks the compiler's exit status and the individual proof results.
