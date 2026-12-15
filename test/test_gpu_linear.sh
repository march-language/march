#!/bin/sh
set -eu

march=$1
metal=$2
demo=$3
launch=$4
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

cp "$metal" "$work/metal.march"
cp "$launch" "$work/metal_launch.march"

if ! "$march" --check --refine-report-sites=all "$demo" > "$work/proofs" 2>&1; then
    tail -n 25 "$work/proofs" >&2
    exit 1
fi
if ! awk -F '\t' '
    $2 == "user" && $1 != "proved" { exit 1 }
    $1 == "proved" && $2 == "user" {
        if ($4 == "postcondition") posts[$5]++
        if ($4 == "precondition") pres[$5]++
    }
    END {
        if (!posts["invocation_index"] || pres["exact_grid"] < 2 ||
            !pres["return of plan"] || !posts["groups"] || !posts["is_exact"] ||
            !posts["empty_grid"] || !posts["full_grid"] || !posts["partial_grid"] ||
            !pres["return of shader_words"] || !posts["shader_words_aligned"] ||
            !posts["checked_device_count"] || !posts["max_elements"] ||
            !posts["max_groups"] || !posts["outstanding"])
            exit 1
    }
' "$work/proofs"; then
    printf '%s\n' 'Expected verified Metal launch, shader, and device contracts' >&2
    awk -F '\t' '$2 == "user"' "$work/proofs" >&2
    exit 1
fi

cat > "$work/device_contracts.march" <<'MARCH'
mod DeviceContracts do
  import Metal
  needs IO.Foreign
  cap verified

  pfn count(n : { Int | _ >= 0 && _ <= 4294967295 }) : Int do
    n
  end

  fn limits(device : Metal.Device) : (Int, Int) do
    (count(Metal.max_elements(device)), count(Metal.max_groups(device)))
  end
end
MARCH
"$march" check "$work/device_contracts.march"

cat > "$work/launch_cases.march" <<'MARCH'
mod LaunchCases do
  import MetalLaunch

  fn expect_grid(n : Int, groups : Int, exact : Bool) : Unit do
    match MetalLaunch.plan(n, 128, 2) do
    Ok(launch) -> do
      assert MetalLaunch.groups(launch) == groups
      assert MetalLaunch.is_exact(launch) == exact
    end
    Err(message) -> panic(message)
    end
  end

  fn expect_error(n : Int, elements : Int, groups : Int, expected : String) : Unit do
    match MetalLaunch.plan(n, elements, groups) do
    Ok(_) -> panic("accepted an invalid launch")
    Err(message) -> assert message == expected
    end
  end

  fn main() : Unit do
    expect_grid(0, 0, false)
    expect_grid(1, 1, false)
    expect_grid(64, 1, true)
    expect_grid(65, 2, false)
    expect_grid(128, 2, true)
    expect_error(65, 128, 1, "vector dispatch exceeds Metal device limits")
    expect_error(65, 64, 4, "vector exceeds Metal device buffer limits")
    expect_error(4294967296, 4294967296, 67108864, "vector exceeds Metal device buffer limits")
  end
end
MARCH
"$march" "$work/launch_cases.march"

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
