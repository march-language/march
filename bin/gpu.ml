module Ast = March_ast.Ast
module Err = March_errors.Errors
module Kernel = March_typecheck.Typecheck_kernel

type element = Float32 | Uint32

type storage = {
  name : string;
  binding : int;
  element : element;
  writable : bool;
}

let llvm_type = function Float32 -> "float" | Uint32 -> "i32"

let storage_type element writable =
  Printf.sprintf "target(\"spirv.VulkanBuffer\", [0 x %s], 12, %d)"
    (llvm_type element) (Bool.to_int writable)

let storage_suffix element writable =
  Printf.sprintf "tspirv.VulkanBuffer_a0%s_12_%dt"
    (match element with Float32 -> "f32" | Uint32 -> "i32")
    (Bool.to_int writable)

let emit_pointer ir storage index =
  let ty = storage_type storage.element storage.writable in
  let suffix = storage_suffix storage.element storage.writable in
  Printf.bprintf ir
    "  %%%s = call %s @llvm.spv.resource.handlefrombinding.%s(i32 0, i32 %d, i32 1, i32 0, ptr @%s_name)\n"
    storage.name ty suffix storage.binding storage.name;
  let pointer = "%" ^ storage.name ^ "_ptr" in
  Printf.bprintf ir
    "  %s = call ptr addrspace(11) @llvm.spv.resource.getpointer.p11.%s(%s %%%s, i32 %s)\n"
    pointer suffix ty storage.name index;
  pointer

let emit_load ir storage index =
  let pointer = emit_pointer ir storage index in
  let result = "%" ^ storage.name ^ "_value" in
  Printf.bprintf ir "  %s = load %s, ptr addrspace(11) %s, align 4\n"
    result (llvm_type storage.element) pointer;
  result

let emit_scalar ir environment body =
  let next = ref 0 in
  let rec emit environment = function
    | Kernel.Literal value ->
      let rounded = Int32.float_of_bits (Int32.bits_of_float value) in
      Printf.sprintf "0x%016LX" (Int64.bits_of_float rounded)
    | Kernel.Variable name -> List.assoc name environment
    | Kernel.Let (name, value, body) ->
      let value = emit environment value in
      emit ((name, value) :: environment) body
    | Kernel.Binary (operator, left, right) ->
      let left = emit environment left in
      let right = emit environment right in
      let op = match operator with
        | Kernel.Add -> "fadd" | Kernel.Subtract -> "fsub" | Kernel.Multiply -> "fmul"
      in
      let result = Printf.sprintf "%%v%d" !next in
      incr next;
      Printf.bprintf ir "  %s = %s float %s, %s\n" result op left right;
      result
  in
  emit environment body

let emit_llvm ~full_workgroups (kernel : Kernel.t) =
  let inputs = List.mapi (fun binding _ ->
    { name = Printf.sprintf "input%d" binding; binding; element = Float32; writable = false })
    kernel.parameters in
  let output = { name = "output"; binding = 2; element = Float32; writable = true } in
  let extent = { name = "extent"; binding = 3; element = Uint32; writable = false } in
  let storages = inputs @ (if full_workgroups then [output] else [output; extent]) in
  let ir = Buffer.create 4096 in
  List.iter (fun storage ->
    Printf.bprintf ir "@%s_name = private constant [%d x i8] c\"%s\\00\"\n"
      storage.name (String.length storage.name + 1) storage.name) storages;
  let entry = if full_workgroups then "march_full" else "main" in
  Printf.bprintf ir
    "\ndefine void @%s() \"hlsl.numthreads\"=\"64,1,1\" \"hlsl.shader\"=\"compute\" {\nentry:\n  %%index = call i32 @llvm.spv.thread.id.i32(i32 0)\n"
    entry;
  if not full_workgroups then begin
    let length = emit_load ir extent "0" in
    Printf.bprintf ir
      "  %%in_bounds = icmp ult i32 %%index, %s\n  br i1 %%in_bounds, label %%element, label %%exit\nelement:\n"
      length
  end;
  let environment = List.map2 (fun parameter input -> parameter, emit_load ir input "%index")
    kernel.parameters inputs in
  let result = emit_scalar ir environment kernel.body in
  let pointer = emit_pointer ir output "%index" in
  Printf.bprintf ir "  store float %s, ptr addrspace(11) %s, align 4\n" result pointer;
  if not full_workgroups then Buffer.add_string ir "  br label %exit\nexit:\n";
  Buffer.add_string ir "  ret void\n}\n\ndeclare i32 @llvm.spv.thread.id.i32(i32)\n";
  storages |> List.map (fun buffer -> buffer.element, buffer.writable) |> List.sort_uniq compare
  |> List.iter (fun (element, writable) ->
    let ty = storage_type element writable in
    let suffix = storage_suffix element writable in
    Printf.bprintf ir "declare %s @llvm.spv.resource.handlefrombinding.%s(i32, i32, i32, i32, ptr)\n" ty suffix;
    Printf.bprintf ir "declare ptr addrspace(11) @llvm.spv.resource.getpointer.p11.%s(%s, i32)\n" suffix ty);
  Buffer.contents ir

let rec find_kernels decls = List.concat_map (function
  | Ast.DFn (def, _) -> Kernel.check_attribute def; if Kernel.annotated def then [def] else []
  | Ast.DMod (_, _, decls, _) -> find_kernels decls
  | _ -> []) decls

let write_file path text = Out_channel.with_open_bin path (fun file -> output_string file text)

let run_tool program arguments =
  let pid = Unix.create_process program (Array.of_list (program :: arguments))
    Unix.stdin Unix.stdout Unix.stderr in
  match snd (Unix.waitpid [] pid) with
  | Unix.WEXITED 0 -> ()
  | Unix.WEXITED status -> failwith (Printf.sprintf "%s exited with status %d" program status)
  | Unix.WSIGNALED signal | Unix.WSTOPPED signal ->
    failwith (Printf.sprintf "%s stopped with signal %d" program signal)

let emit_spirv ir output =
  let dir = Filename.temp_dir "march-gpu-" "" in
  Fun.protect ~finally:(fun () ->
    Array.iter (fun file -> Sys.remove (Filename.concat dir file)) (Sys.readdir dir);
    Unix.rmdir dir) (fun () ->
    let llvm = Filename.concat dir "kernel.ll" in
    let spirv = Filename.concat dir "kernel.spv" in
    let optimized = Filename.concat dir "optimized.spv" in
    let assembly = Filename.concat dir "kernel.spvasm" in
    write_file llvm ir;
    let llc = Option.value ~default:"llc" (Sys.getenv_opt "LLC") in
    run_tool llc ["-O2"; "-mtriple=spirv-unknown-vulkan-compute"; "-filetype=obj"; llvm; "-o"; spirv];
    run_tool "spirv-val" ["--target-env"; "vulkan1.2"; spirv];
    run_tool "spirv-opt" ["-O"; spirv; "-o"; optimized];
    run_tool "spirv-dis" [optimized; "-o"; assembly];
    (* The validated wgpu path does not read optional alignment operands on
       scalar loads and stores. The storage ABI already gives them alignment 4. *)
    let access = Str.regexp "Op\\(Load\\|Store\\) " in
    let read_only_binding = Str.regexp "^[ \t]*OpDecorate \\([^ \t]+\\) Binding [013][ \t]*$" in
    let aligned = " Aligned 4" in
    let compatible line =
      if Str.string_match read_only_binding line 0 then
        (* LLVM decorates the buffer member. The pinned reader also needs the
           variable decoration to match the declared read-only layout. *)
        [line; "OpDecorate " ^ Str.matched_group 1 line ^ " NonWritable"]
      else if String.ends_with ~suffix:aligned line &&
              (try ignore (Str.search_forward access line 0); true with Not_found -> false)
      then [String.sub line 0 (String.length line - String.length aligned)]
      else [line] in
    let lines = In_channel.with_open_text assembly In_channel.input_lines in
    write_file assembly (String.concat "\n" (List.concat_map compatible lines) ^ "\n");
    run_tool "spirv-as" ["--target-env"; "vulkan1.2"; assembly; "-o"; output];
    run_tool "spirv-val" ["--target-env"; "vulkan1.2"; output])

let run ~check arguments =
  let usage = "Usage: march gpu [--emit-llvm] [--full-workgroups] <file.march> -o <output>" in
  let inputs = ref [] in
  let output = ref "" in
  let llvm_only = ref false in
  let full_workgroups = ref false in
  let options = Arg.align [
    "--emit-llvm", Arg.Set llvm_only, " Emit the shader's LLVM IR";
    "--full-workgroups", Arg.Set full_workgroups,
      " Emit march_full for exact multiples of 64, with no extent guard";
    "-o", Arg.Set_string output, "FILE Set the output file";
  ] in
  let source = ref "" and filename = ref "" in
  let show = List.iter (fun diagnostic ->
    prerr_string (Err.render_diagnostic ~src:!source ~filename:!filename diagnostic)) in
  let fail message = prerr_endline ("march gpu: " ^ message); 1 in
  try
    Arg.parse_argv ~current:(ref 0) arguments options (fun path -> inputs := path :: !inputs) usage;
    let input = match !inputs with
      | [input] when !output <> "" -> input
      | _ -> raise (Arg.Bad usage)
    in
    filename := input;
    source := In_channel.with_open_bin input In_channel.input_all;
    match March_parser.Parse.module_ ~filename:input !source with
    | Error diagnostics -> show diagnostics; 1
    | Ok parsed ->
      let definition = match find_kernels parsed.Ast.mod_decls with
        | [definition] -> definition
        | [] -> failwith "expected one @[kernel] function in the input file"
        | _ -> failwith "the input file contains multiple @[kernel] functions"
      in
      let kernel = Kernel.lower definition in
      let errors = check ~filename:input parsed in
      if Err.has_errors errors then (show (List.rev errors.Err.diagnostics); 1)
      else
        let llvm = emit_llvm ~full_workgroups:!full_workgroups kernel in
        let tmp = Filename.temp_file ~temp_dir:(Filename.dirname !output) ".march-gpu-" ".tmp" in
        Fun.protect ~finally:(fun () -> if Sys.file_exists tmp then Sys.remove tmp) (fun () ->
          if !llvm_only then write_file tmp llvm else emit_spirv llvm tmp;
          Sys.rename tmp !output);
        0
  with
  | Arg.Help message -> print_string message; 0
  | Arg.Bad message -> prerr_endline message; 2
  | Err.Diagnostic_exn diagnostic -> show [diagnostic]; 1
  | Failure message | Sys_error message -> fail message
  | Unix.Unix_error (error, action, target) ->
    fail (Printf.sprintf "%s %s: %s" action target (Unix.error_message error))
