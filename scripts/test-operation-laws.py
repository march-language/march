"""Require real, typechecked changes to violate the intended public laws."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import json

from operation_laws import contracts, prove, Mismatch


ROOT = Path(__file__).resolve().parents[1]
MARCH = os.environ.get("MARCH_BIN", ROOT / "_build/default/bin/main.exe")

# These edits touch disjoint public operations. Typecheck them in one pass.
EDITS = [
    ("simd", "Simd.make_f32x4", "simd_f32x4_make(v0, v1, v2, v3)", "simd_f32x4_make(v1, v0, v2, v3)"),
    ("native_array", "NativeArray.set_int", "native_int_arr_set(arr, i, v)", "native_int_arr_set(arr, v, i)"),
    ("file", "File.append", "    Ok(file_append(path, data))",
     "    let _ = file_append(path, data)\n    Ok(file_append(path, data))"),
    ("file", "File.copy", '''    let? _ = Authority.check("IO.FileRead", src)
    let? _ = Authority.check("IO.FileWrite", dest)''',
     '''    let? _ = Authority.check("IO.FileWrite", dest)
    let? _ = Authority.check("IO.FileRead", src)'''),
    ("file", "File.rename", '    let? _ = Authority.check("IO.FileWrite", src)\n', ''),
    ("file", "File.write", "    Ok(file_write(path, data))", "    Ok(file_write(path, path))"),
    ("file", "File.exists", "    Ok(file_exists(path))",
     "    let _ = file_exists(path)\n    Ok(false)"),
    ("io", "IO.puts", "    print_line(s)\n    Ok(())", "    Ok(())"),
    ("json", "Json.encode_bool", "fn encode_bool(b) do Bool(b) end", "fn encode_bool(b) do Bool(false) end"),
    ("option", "Option.map", "Some(x) -> Some(f(x))", "Some(x) -> do let _ = f(x)\n      None end"),
    ("deque", "Deque.fold_right", "List.fold_right(to_list(d), acc, f)", "List.fold_left(to_list(d), acc, f)"),
]


def check():
    expected = contracts()
    # Reuse the implementation mutations to check manifest invalidation.
    # Each named March theorem must disappear from its target's admitted
    # reductions. Other correct theorems may still cover that function.
    reductions = {
        ("Simd", "make_f32x4"): "law_simd_make_f32x4",
        ("NativeArray", "set_int"): "law_native_array_set_int",
        ("Json", "encode_bool"): "law_json_encode_bool",
        ("Option", "map"): "law_option_map",
        ("Deque", "fold_right"): "law_deque_fold_right",
    }
    pending = set()
    with tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        lib = directory / "stdlib"
        lib.mkdir()
        for file in (ROOT / "stdlib").glob("*.march"):
            shutil.copyfile(file, lib / file.name)
        shutil.copyfile(ROOT / "stdlib/lemmas.verified", lib / "lemmas.verified")
        for module, target, old, new in EDITS:
            path = lib / (module + ".march")
            source = path.read_text()
            if source.count(old) != 1:
                raise ValueError(f"{target} needs one mutation site for {old!r}")
            path.write_text(source.replace(old, new))
            pending.add(tuple(target.rsplit(".", 1)))

        entry = directory / "probe.march"
        entry.write_text("mod Probe do fn probe() : Int do 0 end end\n")
        command = [MARCH, "--check", "--law-coverage-stdlib", "--law-coverage-core", entry]
        with subprocess.Popen(command, text=True, stdout=subprocess.PIPE, cwd=directory,
                              env={**os.environ, "MARCH_STDLIB": str(lib)}) as proc:
            for line in proc.stdout:
                row = json.loads(line)
                key = row["module"], row["fn"]
                if key in pending and row["public"] and not row["impl"]:
                    if key in reductions and reductions[key] in row["covered_by"]:
                        raise RuntimeError(f"March lemma survived a broken implementation: {reductions[key]}")
                    try:
                        prove(row, expected[key])
                    except Mismatch:
                        pending.remove(key)
            if proc.wait():
                raise RuntimeError("mutants did not typecheck")
    if pending:
        raise RuntimeError(f"missing or surviving mutations: {sorted(pending)}")
    print(f"Rejected {len(EDITS)} typed operation mutations.")


if __name__ == "__main__":
    check()
