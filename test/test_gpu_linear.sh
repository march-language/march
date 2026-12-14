#!/bin/sh
set -eu

march=$1
metal=$2
demo=$3
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

"$march" check "$demo"
cp "$metal" "$work/metal.march"

reject() {
    code=$1
    {
        printf '%s\n' 'mod Misuse do' '  needs IO.Foreign' '  import Metal'
        cat
        printf '%s\n' 'end'
    } > "$work/misuse.march"
    if "$march" check "$work/misuse.march" > "$work/diagnostics" 2>&1 ||
        ! grep -Fq "[$code]" "$work/diagnostics"; then
        printf 'Expected GPU ownership diagnostic [%s]\n' "$code" >&2
        cat "$work/diagnostics" >&2
        exit 1
    fi
}

reject linear_used_twice <<'MARCH'
  fn replay(flight : Metal.Flight) : Metal.Buffer do
    match Metal.await(flight) do
    Ok(buffer) -> Metal.discard(buffer)
    Err(_) -> ()
    end
    match Metal.await(flight) do
    Ok(buffer) -> buffer
    Err(message) -> panic(message)
    end
  end
MARCH

reject linear_used_twice <<'MARCH'
  fn send_twice(device : Metal.Device, buffer : Metal.Buffer) : Result(Metal.Flight, String) do
    Metal.submit(device, buffer, buffer)
  end
MARCH

reject linear_used_twice <<'MARCH'
  fn reuse(device : Metal.Device, a : Metal.Buffer, b : Metal.Buffer) : Unit do
    match Metal.submit(device, a, b) do
    Ok(flight) -> Metal.cancel(flight)
    Err(_) -> ()
    end
    Metal.discard(a)
  end
MARCH

reject linear_never_used <<'MARCH'
  fn abandon(flight : Metal.Flight) : Unit do
    ()
  end
MARCH

reject type_mismatch <<'MARCH'
  fn premature(flight : Metal.Flight) : Result(NativeF32Arr, String) do
    Metal.readback(flight)
  end
MARCH

reject unknown_qualified_name <<'MARCH'
  fn raw(shader : String) : Unit do
    match Metal.raw_open(shader) do
    Ok(_) -> ()
    Err(_) -> ()
    end
  end
MARCH
