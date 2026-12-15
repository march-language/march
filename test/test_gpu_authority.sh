#!/bin/sh
set -eu

march=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
forge=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
if [ -n "${MARCH_STDLIB:-}" ]; then
    export MARCH_STDLIB=$(cd "$MARCH_STDLIB" && pwd)
fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cat > "$work/gpu_authority.march" <<'MARCH'
mod GpuAuthority do
  needs IO.Console
  needs IO.Gpu.Dispatch
  needs IO.Gpu.Readback

  fn report(result : Result(Unit, CapError)) : Unit do
    match result do
    Ok(_) -> Authority.ignore(println("allowed"))
    Err(error) -> Authority.ignore(println(Authority.describe(error)))
    end
  end

  fn main() : Unit needs IO.Console, IO.Gpu.Dispatch, IO.Gpu.Readback do
    report(Gpu.check_dispatch())
    report(Gpu.check_readback())
  end
end
MARCH

"$march" caps "$work/gpu_authority.march" > "$work/source"
grep -Fq '"IO.Gpu.Dispatch"' "$work/source"
grep -Fq '"IO.Gpu.Readback"' "$work/source"

"$march" --compile -o "$work/check_gpu" "$work/gpu_authority.march"
"$forge" cap inspect --strict --json "$work/check_gpu" > "$work/binary.json"
for capability in IO.Gpu.Dispatch IO.Gpu.Readback; do
    grep -Fq "{ \"cap\": \"$capability\", \"module\": \"GpuAuthority\" }" "$work/binary.json"
done

MARCH_GRANT=IO.Console,IO.Gpu.Dispatch "$work/check_gpu" > "$work/dispatch"
MARCH_GRANT=IO.Console,IO.Gpu.Readback "$work/check_gpu" > "$work/readback"
[ "$(head -n 1 "$work/dispatch")" = allowed ]
grep -Fq 'IO.Gpu.Readback' "$work/dispatch"
grep -Fq 'IO.Gpu.Dispatch' "$work/readback"
[ "$(tail -n 1 "$work/readback")" = allowed ]

MARCH_GRANT=IO.Console "$work/check_gpu" > "$work/neither"
grep -Fq 'IO.Gpu.Dispatch' "$work/neither"
grep -Fq 'IO.Gpu.Readback' "$work/neither"
if grep -Fq 'allowed' "$work/neither"; then
    exit 1
fi

mkdir -p "$work/bin" "$work/app" "$work/gpu_client/lib" "$work/march-home"
ln -s "$march" "$work/bin/march"
cat > "$work/app/forge.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"
[deps]
gpu_client = { path = "../gpu_client" }
TOML
cat > "$work/gpu_client/forge.toml" <<'TOML'
[package]
name = "gpu_client"
version = "0.1.0"
type = "lib"
TOML
printf '%s\n' 'mod GpuClient do fn initial() : Unit do () end end' > "$work/gpu_client/lib/gpu_client.march"
export PATH="$work/bin:$PATH" MARCH_HOME="$work/march-home"
(cd "$work/app" && "$forge" audit --inferred --record) > "$work/baseline"
cat > "$work/gpu_client/lib/gpu_client.march" <<'MARCH'
mod GpuClient do
  needs IO.Gpu.Dispatch
  needs IO.Gpu.Readback
  fn dispatch() : Result(Unit, CapError) do Gpu.check_dispatch() end
  fn readback() : Result(Unit, CapError) do Gpu.check_readback() end
end
MARCH
if (cd "$work/app" && "$forge" audit --inferred) > "$work/diff" 2>&1; then
    cat "$work/diff" >&2
    exit 1
fi
grep -Fq 'gpu_client' "$work/diff"
grep -Fq 'IO.Gpu.Dispatch' "$work/diff"
grep -Fq 'IO.Gpu.Readback' "$work/diff"
