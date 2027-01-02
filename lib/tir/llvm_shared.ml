(** Will {!emit_shared} give this program a function table?  The same
    conditions as the branch of [emit_shared] that asks for one: a native
    target, not a hot patch, not a test runner, and an entry `main`.
    [Llvm_units.emit] uses it to finish the other units before the shared
    unit exists, and compares it with what [emit_shared] then did. *)
let fn_table_predicted (p : Llvm_prepass.t) : bool =
  let m = p.Llvm_prepass.p_module in
  not (Llvm_toplevel.is_wasm_target p.Llvm_prepass.p_target)
  && not (not p.Llvm_prepass.p_emit_main && p.Llvm_prepass.p_hot_reload <> None)
  && m.Tir.tm_tests = []
  && (!Llvm_toplevel.c_exports <> []
      || Tir_names.entry_main_of_names
           (List.map (fun (fn : Tir.fn_def) -> fn.Tir.fn_name) m.Tir.tm_fns) <> None)

(** `()`: lowering writes it both ways. *)
let is_unit_ty : Tir.ty -> bool = function
  | Tir.TUnit | Tir.TTuple [] -> true
  | _ -> false

(** The C entry points of a `--export` library, in place of `main`.

    For `fn f(a : String, n : Int) : String` exported as `calc_f` the C
    prototype is
    [int calc_f(const void *a, int64_t n, void **result, void **error)]:
    0 and [*result], or 1 and the panic's message in [*error].  A `()`
    function has no [result].  The arguments stay the caller's: where March
    takes one over, the body adds a reference first.

    [march_export_call] (runtime/march_runtime.c) runs the body under a panic
    trap, after running [march_export_init] once.  The arguments cross in an
    array of 8-byte slots, slot 0 for the result, because the trap calls every
    body through one C signature. *)
let c_library_entries (facts : Llvm_ctx.ctx) (m : Tir.tir_module) : string =
  let b = Buffer.create 1024 in
  let pf fmt = Printf.bprintf b fmt in
  pf "\ndeclare void @march_fn_table_register(ptr, ptr, ptr)\n\
      declare i32 @march_export_call(ptr, ptr, ptr, ptr)\n\
      define internal void @march_export_init() {\nentry:\n\
     \  call void @march_clo_drops_register()\n\
     \  call void @march_fn_table_register(ptr @march_fn_table, ptr @march_fn_table_len, \
      ptr @march_text_end)\n\
     \  ret void\n}\n";
  List.iteri (fun k { Llvm_toplevel.x_fn; x_symbol; x_borrowed } ->
      let fn = List.find (fun (f : Tir.fn_def) -> f.Tir.fn_name = x_fn) m.Tir.tm_fns in
      let params = List.mapi (fun i (v : Tir.var) ->
          (i + 1, v.Tir.v_ty, Llvm_ctx.llvm_ty facts v.Tir.v_ty)) fn.Tir.fn_params in
      let ret = Llvm_ctx.llvm_ret_ty facts fn.Tir.fn_ret_ty in
      let unit_result = is_unit_ty fn.Tir.fn_ret_ty in
      let args f = String.concat ", " (List.map (fun (i, _, t) -> f i t) params) in
      let target = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern x_fn) in
      pf "define internal void @march_export_body_%d(ptr %%s) {\nentry:\n" k;
      List.iter2 (fun (i, ty, t) borrowed ->
          pf "  %%p%d = getelementptr i64, ptr %%s, i64 %d\n  %%v%d = load %s, ptr %%p%d\n" i i i t i;
          if ty = Tir.TString && not borrowed then pf "  call void @march_incrc(ptr %%v%d)\n" i)
        params x_borrowed;
      let call = Printf.sprintf "call %s @%s(%s)" ret target
          (args (fun i t -> Printf.sprintf "%s %%v%d" t i)) in
      if ret = "void" then pf "  %s\n" call
      else if unit_result then pf "  %%r = %s\n" call
      else pf "  %%r = %s\n  store %s %%r, ptr %%s\n" call ret;
      pf "  ret void\n}\n";
      pf "define i32 @%s(%s) {\nentry:\n  %%s = alloca [%d x i64]\n" x_symbol
        (String.concat ", "
           (List.map (fun (i, _, t) -> Printf.sprintf "%s %%a%d" t i) params
            @ (if unit_result then [] else [ "ptr %result" ]) @ [ "ptr %error" ]))
        (List.length params + 1);
      List.iter (fun (i, _, t) ->
          pf "  %%p%d = getelementptr i64, ptr %%s, i64 %d\n  store %s %%a%d, ptr %%p%d\n" i i t i i)
        params;
      pf "  %%rc = call i32 @march_export_call(ptr @march_export_init, ptr @march_export_body_%d, \
          ptr %%s, ptr %%error)\n" k;
      if not unit_result then
        pf "  %%ok = icmp eq i32 %%rc, 0\n  br i1 %%ok, label %%store, label %%done\nstore:\n\
           \  %%r = load %s, ptr %%s\n  store %s %%r, ptr %%result\n  br label %%done\ndone:\n" ret ret;
      pf "  ret i32 %%rc\n}\n") !Llvm_toplevel.c_exports;
  Buffer.contents b

(** Emit what exists once per program around [units]' text: the target
    preamble and extern declares, the entry point and its registrations, the
    atom table, capability markers and the function table.

    [foreign] is the units of the program emitted into OTHER LLVM modules
    ([Llvm_units], MARCH_UNITS): their text is not placed here, but what the
    program-wide tables are built from is read from them too (the C symbols
    they call, their atoms).  With [foreign] empty, the default, the text is
    what it always was. *)
let emit_shared ?(foreign : Llvm_unit.unit_ir list = []) (p : Llvm_prepass.t)
    (units : Llvm_unit.unit_ir list) : string =
  let multi = foreign <> [] in
  let every = units @ foreign in
  let m = p.Llvm_prepass.p_module and target = p.Llvm_prepass.p_target and emit_main = p.Llvm_prepass.p_emit_main in
  let hot_reload = p.Llvm_prepass.p_hot_reload and hr_names = p.Llvm_prepass.p_hr_names in
  let impl_hashes = p.Llvm_prepass.p_impl_hashes and hr_sig_hashes = p.Llvm_prepass.p_hr_sig_hashes in
  let cap_attrib = p.Llvm_prepass.p_cap_attrib and cap_decls = p.Llvm_prepass.p_cap_decls in
  let cap_manifest = p.Llvm_prepass.p_cap_manifest in
  (* Read for facts only; a unit's accumulators reach here through [unit_ir]. *)
  let facts = p.Llvm_prepass.p_facts in
  let fn_table_wanted = ref false in
  let rec_drops =
    List.concat_map (fun u -> u.Llvm_unit.u_rec_drops) units |> List.sort compare in
  (* Symbols the units resolved, and those this function resolves itself
     (entry points, registrations). *)
  let is_called c =
    List.exists (fun u -> List.mem c u.Llvm_unit.u_called_c_symbols) every
    || Llvm_builtins.called_c_symbol c in
  let called_c_symbols () =
    List.sort_uniq String.compare
      (List.concat_map (fun u -> u.Llvm_unit.u_called_c_symbols) every
       @ Llvm_builtins.called_c_symbols ()) in
  (* Globals of the shared part that precede the units' own. *)
  let shared_globals = Buffer.create 1024 in
  (* Phase 9: in .so patch mode WITH hot-reload enabled, emit the file-static
     epoch cell into the preamble.  Static (private) linkage keeps it out of
     the global symbol table so multiple deployed .so files don't collide.
     @__march_init (exported) lets the reload server stamp the epoch after
     dlopen via dlsym(handle,"__march_init").
     Guard on hr_config <> None: a --compile-so build without --hot-reload
     must not export a spurious epoch entry point. *)
  if facts.Llvm_ctx.compile_so && hot_reload <> None then
    Buffer.add_string shared_globals
      "@__march_hcr_epoch = private global i32 0\n\
       declare void @march_dispatch_resolve_cell(ptr, ptr)\n";
  (* Hot Code Reload: IR run in @main (before user main spawns) that sizes the
     dispatch table and publishes each boundary function as its NATIVE baseline
     version. Each boundary fn's per-definition impl_hash (a Merkle root over its
     call graph + type usage, from the CAS) is emitted as a private NUL-terminated
     string global and passed to march_dispatch_publish so the runtime can match a
     hot-swap candidate against the running baseline. When no hash is known (e.g.
     a non-CAS build path) the baseline is published with a null impl_hash and the
     reload server stamps the real hash on activation; see runtime/march_dispatch.c. *)
  let hr_setup =
    match hot_reload with
    | None -> ""
    | Some _cfg ->
      let n = Hot_reload.Name_table.count hr_names in
      (* Emitted even with NO slots: a `--hot-reload` binary always runs its
         reload server (HCR_INFO, VERSIONS, TOPOLOGY, and a deploy tool that
         can connect and be told there is nothing to swap).  Since stdlib
         actors stopped being slots (2026-09-30), an app whose code all lives
         in the entry module has zero, and skipping this left it with no
         reload server at all: `forge deploy hot` could not even connect. *)
      begin
        let b = Buffer.create 256 in
        (* Dispatch slot IDs are 1-based: slot 0 is reserved as the "not set"
           sentinel in march_actor_meta.dispatch_name_id (0 = no HCR dispatch). *)
        Printf.bprintf b "  call void @march_dispatch_init(i32 %d)\n" (n + 1);
        Buffer.add_string b "  call void @march_dispatch_reserve_main()\n";
        List.iter (fun (fn : Tir.fn_def) ->
          match Hot_reload.Name_table.id_of hr_names fn.Tir.fn_name with
          | None -> ()
          | Some id0 ->
              let id = id0 + 1 in  (* shift to 1-based *)
              (* Emit the impl_hash (if known) as a private string global and
                 pass its ptr; otherwise fall back to a null baseline hash. *)
              let hash_arg =
                match Hashtbl.find_opt impl_hashes fn.Tir.fn_name with
                | Some h when String.length h > 0 ->
                  let g = Printf.sprintf "@.hr_hash%d" id in
                  Buffer.add_string shared_globals
                    (Printf.sprintf
                       "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
                       g (String.length h + 1) (Llvm_ctx.llvm_escape_string h));
                  Printf.sprintf "ptr %s" g
                | _ -> "ptr null"
              in
              (* The slot ABI hash (type signature + parameter borrow
                 modes, March_cas.Hash.hcr_sig_hash), NOT the type-only
                 RPC hash in remote_sig_hashes: forge's sig_hash gate
                 compares a patch's against this one. *)
              let sig_arg =
                match Hashtbl.find_opt hr_sig_hashes fn.Tir.fn_name with
                | Some h when String.length h > 0 ->
                  let sg = Printf.sprintf "@.hr_sighash%d" id in
                  Buffer.add_string shared_globals
                    (Printf.sprintf
                       "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
                       sg (String.length h + 1) (Llvm_ctx.llvm_escape_string h));
                  Printf.sprintf "ptr %s" sg
                | _ -> "ptr null"
              in
              Printf.bprintf b
                "  call i32 @march_dispatch_publish(i32 %d, ptr @%s, %s, %s, i8 0)\n"
                id (Llvm_builtins.mangle_extern fn.Tir.fn_name) hash_arg sig_arg;
              if String.ends_with ~suffix:"_dispatch" fn.Tir.fn_name then begin
                let actor = String.sub fn.Tir.fn_name 0 (String.length fn.Tir.fn_name - 9) in
                let stop = actor ^ Tir_names.actor_on_stop_suffix in
                if List.exists (fun (f : Tir.fn_def) -> f.fn_name = stop) m.Tir.tm_fns then
                  Printf.bprintf b
                    "  call void @march_dispatch_set_initial_on_stop(i32 %d, ptr @%s)\n"
                    id (Llvm_builtins.mangle_extern stop)
              end;
              (* Register name→ID mapping for the reload server. *)
              let name_g = Printf.sprintf "@.hr_name%d" id in
              Buffer.add_string shared_globals
                (Printf.sprintf
                   "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
                   name_g (String.length fn.Tir.fn_name + 1)
                   (Llvm_ctx.llvm_escape_string fn.Tir.fn_name));
              Printf.bprintf b
                "  call void @march_dispatch_register_name(i32 %d, ptr %s)\n"
                id name_g
        ) m.Tir.tm_fns;
        (* Start the reload server if MARCH_HOT_RELOAD_SOCKET is set. *)
        Buffer.add_string shared_globals
          "@.hr_sock_env = private unnamed_addr constant [24 x i8] c\"MARCH_HOT_RELOAD_SOCKET\\00\"\n";
        Buffer.add_string b
          "  %hr_sock_ptr = call ptr @getenv(ptr @.hr_sock_env)\n\
          \  call void @march_reload_server_start(ptr %hr_sock_ptr)\n";
        Buffer.contents b
      end
  in

  let out = Buffer.create 8192 in
  Llvm_toplevel.emit_preamble ~target out;
  let preamble_declared = Llvm_toplevel.emit_extern_declares ~target facts out m.Tir.tm_externs in
  Buffer.add_string out p.Llvm_prepass.p_type_decls;
  Buffer.add_buffer out shared_globals;
  List.iter (fun u -> Buffer.add_string out u.Llvm_unit.u_preamble) units;
  List.iter (fun u -> Buffer.add_string out u.Llvm_unit.u_body) units;

  (* Distributed OTP L4 — Compiler-emitted enroll/stub.
     Scan for functions whose name ends in "__rpc_stub".  For each one, emit
     string constants for the base function's impl_hash / sig_hash (if known
     from the CAS pipeline) and collect a march_remote_register call that goes
     inside @main, between march_remote_init() and march_spawn_main(). *)
  let stub_suffix = "__rpc_stub" in
  let stub_suffix_len = String.length stub_suffix in
  let stub_setup =
    let b = Buffer.create 256 in
    List.iteri (fun i (fn : Tir.fn_def) ->
      let name = fn.Tir.fn_name in
      let nlen = String.length name in
      if nlen > stub_suffix_len &&
         String.sub name (nlen - stub_suffix_len) stub_suffix_len = stub_suffix
      then begin
        let base = String.sub name 0 (nlen - stub_suffix_len) in
        match Hashtbl.find_opt facts.Llvm_ctx.remote_impl_hashes base,
              Hashtbl.find_opt facts.Llvm_ctx.remote_sig_hashes base with
        | Some impl_h, Some sig_h when String.length impl_h > 0 ->
          let mangled_stub = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern name) in
          let impl_esc = Llvm_ctx.llvm_escape_string impl_h in
          let sig_esc  = Llvm_ctx.llvm_escape_string sig_h in
          Printf.bprintf out
            "@.rpc_impl_%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
            i (String.length impl_h + 1) impl_esc;
          Printf.bprintf out
            "@.rpc_sig_%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
            i (String.length sig_h + 1) sig_esc;
          Printf.bprintf b
            "  call i32 @march_remote_register(ptr @.rpc_impl_%d, ptr @.rpc_sig_%d, ptr @%s)\n"
            i i mangled_stub
        | _ -> ()
      end
    ) m.Tir.tm_fns;
    Buffer.contents b
  in

  (* Find the entry: a bare "main", else the last "ModName.main" (the entry
     file's declarations are injected last into mod_decls, so its functions
     appear last in tm_fns).  [Tir_names.entry_main_of_names] is the one rule
     every backend and [Lower]'s launch call use. *)
  let main_fn_name =
    Tir_names.entry_main_of_names (List.map (fun (fn : Tir.fn_def) -> fn.Tir.fn_name) m.Tir.tm_fns) in

  (* Entry point: for native targets emit @main calling march_main + scheduler;
     for WASM browser target (Wasm32Unknown), emit exported island entry points
     that the JS runtime can call. *)
  (match target with
   | Llvm_toplevel.Wasm32Unknown ->
     (* For WASM islands, export the render/update functions.
        The island name is derived from the module name.
        The user's module must define render(state) and update(state, msg). *)
     (* Find a function by base name, handling mono suffixes like render$String.
        Only matches the user's own module (tm_name.suffix) or bare names —
        NOT functions from other modules like Vault.update. *)
     let find_fn suffix =
       List.find_opt (fun (fn : Tir.fn_def) ->
         let n = fn.Tir.fn_name in
         (* Strip monomorphization suffix (e.g. render$String → render) *)
         let base = match String.index_opt n '$' with
           | Some i -> String.sub n 0 i
           | None -> n
         in
         base = suffix ||
         base = m.Tir.tm_name ^ "." ^ suffix
       ) m.Tir.tm_fns
     in
     (* WASM's explicit export attribute preserves the browser entry points
        without making the linker retain unrelated public stdlib functions. *)
     let emit_island_export export_name march_fn_name params ret_ty =
       let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern march_fn_name) in
       let param_decls = String.concat ", " (List.mapi (fun i ty ->
           Printf.sprintf "%s %%%d" ty i) params) in
       let param_refs = String.concat ", " (List.mapi (fun i ty ->
           Printf.sprintf "%s %%%d" ty i) params) in
       Buffer.add_string out
         (Printf.sprintf "\ndefine dllexport %s @%s(%s) \"wasm-export-name\"=\"%s\" {\nentry:\n  %%r = call %s @%s(%s)\n  ret %s %%r\n}\n"
            ret_ty export_name param_decls export_name ret_ty mangled param_refs ret_ty)
     in
     (match find_fn "render" with
      | Some fn ->
        emit_island_export "march_island_render" fn.Tir.fn_name ["ptr"] "ptr"
      | None -> ());
     (match find_fn "update" with
      | Some fn ->
        emit_island_export "march_island_update" fn.Tir.fn_name ["ptr"; "ptr"] "ptr"
      | None -> ());
     (* march_island_init: if there's an init() function, export it;
        otherwise generate a stub that returns null (use SSR state). *)
     (match find_fn "init" with
      | Some fn ->
        let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn.Tir.fn_name) in
        Buffer.add_string out
          (Printf.sprintf "\ndefine dllexport ptr @march_island_init() \"wasm-export-name\"=\"march_island_init\" {\nentry:\n  %%r = call ptr @%s()\n  ret ptr %%r\n}\n" mangled)
      | None ->
        Buffer.add_string out
          "\ndefine dllexport ptr @march_island_init() \"wasm-export-name\"=\"march_island_init\" {\nentry:\n  ret ptr null\n}\n");
     (* Re-export march_alloc and march_free for JS glue *)
     Buffer.add_string out
       "\ndefine dllexport void @march_dealloc(ptr %p) \"wasm-export-name\"=\"march_dealloc\" {\nentry:\n  call void @march_free(ptr %p)\n  ret void\n}\n";
     Buffer.add_string out
       "\ndefine dllexport ptr @march_alloc_export(i64 %sz) \"wasm-export-name\"=\"march_alloc_export\" {\nentry:\n  %r = call ptr @march_alloc(i64 %sz)\n  ret ptr %r\n}\n";
     Buffer.add_string out
       "\ndefine dllexport ptr @march_string_lit_export(ptr %s, i64 %len) \"wasm-export-name\"=\"march_string_lit_export\" {\nentry:\n  %r = call ptr @march_string_lit(ptr %s, i64 %len)\n  ret ptr %r\n}\n";
     (* march_island_render_html: calls render + iolist_flatten, returns a flat String *)
     (match find_fn "render" with
      | Some fn ->
        let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn.Tir.fn_name) in
        Buffer.add_string out
          (Printf.sprintf "\ndeclare ptr @march_iolist_flatten(ptr)\ndeclare i32 @march_string_length_i32(ptr)\ndeclare ptr @march_string_data_ptr(ptr)\n\ndefine dllexport ptr @march_island_render_html(ptr %%state) \"wasm-export-name\"=\"march_island_render_html\" {\nentry:\n  %%iolist = call ptr @%s(ptr %%state)\n  %%str = call ptr @march_iolist_flatten(ptr %%iolist)\n  ret ptr %%str\n}\n\ndefine dllexport i32 @march_island_string_length(ptr %%str) \"wasm-export-name\"=\"march_island_string_length\" {\nentry:\n  %%r = call i32 @march_string_length_i32(ptr %%str)\n  ret i32 %%r\n}\n\ndefine dllexport ptr @march_island_string_data(ptr %%str) \"wasm-export-name\"=\"march_island_string_data\" {\nentry:\n  %%r = call ptr @march_string_data_ptr(ptr %%str)\n  ret ptr %%r\n}\n" mangled)
      | None -> ());
     (* march_island_msg_from_name: construct a Msg variant from its name string.
        Emits a chain of string comparisons for all zero-field (enum) Msg constructors.
        Variants with fields are not supported here — use JSON wire format instead. *)
     let msg_type_opt = List.find_opt (fun td ->
       match td with
       | Tir.TDVariant (name, _) ->
         (* Strip module prefix, e.g. "Counter.Msg" -> "Msg" *)
         let base = match String.rindex_opt name '.' with
           | Some i -> String.sub name (i+1) (String.length name - i - 1)
           | None -> name
         in
         (* Strip mono suffix like Msg$0 *)
         let base2 = match String.index_opt base '$' with
           | Some i -> String.sub base 0 i
           | None -> base
         in
         base2 = "Msg"
       | _ -> false
     ) m.Tir.tm_types in
     (match msg_type_opt with
      | Some (Tir.TDVariant (_, ctors)) ->
        (* Filter to enum constructors (no fields) *)
        let enum_ctors =
          List.mapi (fun tag (name, fields) -> (tag, name, fields)) ctors
          |> List.filter_map (fun (tag, name, fields) ->
              if fields = [] then Some (name, tag) else None) in
        if enum_ctors <> [] then begin
          let buf2 = Buffer.create 512 in
          (* Emit string constants for each constructor name *)
          List.iter (fun (name, _) ->
            (* Strip module prefix from ctor name *)
            let base_name = match String.rindex_opt name '.' with
              | Some i -> String.sub name (i+1) (String.length name - i - 1)
              | None -> name
            in
            Buffer.add_string buf2
              (Printf.sprintf "@.msg_name_%s = private constant [%d x i8] c\"%s\\00\"\n"
                 base_name (String.length base_name + 1) base_name)
          ) enum_ctors;
          Buffer.add_string buf2
            "\ndefine dllexport ptr @march_island_msg_from_name(ptr %data, i32 %len) \"wasm-export-name\"=\"march_island_msg_from_name\" {\nentry:\n";
          (* Allocate a temporary string for the input *)
          Buffer.add_string buf2
            "  %ilen = sext i32 %len to i64\n  %tmp = call ptr @march_string_lit(ptr %data, i64 %ilen)\n";
          List.iteri (fun i (name, tag) ->
            let base_name = match String.rindex_opt name '.' with
              | Some j -> String.sub name (j+1) (String.length name - j - 1)
              | None -> name
            in
            let nlen = String.length base_name in
            Buffer.add_string buf2
              (Printf.sprintf "  %%slit%d = call ptr @march_string_lit(ptr @.msg_name_%s, i64 %d)\n"
                 i base_name nlen);
            Buffer.add_string buf2
              (Printf.sprintf "  %%eq%d = call i64 @march_string_eq(ptr %%slit%d, ptr %%tmp)\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  %%b%d = icmp ne i64 %%eq%d, 0\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  br i1 %%b%d, label %%match%d, label %%next%d\n" i i i);
            Buffer.add_string buf2
              (Printf.sprintf "match%d:\n  %%cell%d = call ptr @march_alloc(i64 16)\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  %%tp%d = getelementptr i8, ptr %%cell%d, i64 8\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  store i32 %d, ptr %%tp%d\n  ret ptr %%cell%d\nnext%d:\n" tag i i i)
          ) enum_ctors;
          (* Default: return null (unknown message) *)
          Buffer.add_string buf2 "  ret ptr null\n}\n";
          Buffer.add_string out (Buffer.contents buf2)
        end
      | _ -> ());
     (* If there's a main function, still call it for module-level init *)
     (match main_fn_name with
      | Some name ->
        let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern name) in
        Buffer.add_string out
          (Printf.sprintf "\ndefine dllexport void @_start() \"wasm-export-name\"=\"_start\" {\nentry:\n  call void @%s()\n  ret void\n}\n" mangled)
      | None -> ())
   | _ ->
     (* Native / WASI: test-runner @main (when tm_tests populated) or standard @main.
        Suppressed when emit_main=false (--compile-so: patch shared library). *)
     if not emit_main && hot_reload <> None then begin
       (* Phase 9: exported init function so the reload server can stamp the epoch.
          Only emitted when --hot-reload is active; a plain --compile-so build
          without --hot-reload must not export a spurious epoch entry point. *)
       (* It also resolves the patch's slot-ID cells by name against the
          running table (Llvm_ctx.hr_slot_id), through @__march_hcr_resolve:
          the reload server calls __march_init after dlopen, before
          activating anything in the .so, and an activation that registers
          new slots calls __march_hcr_resolve again after publishing their
          names (march_hcr_unit.resolve_fn), so this image's calls to a
          function it introduces go through the new slot. *)
       let cells =
         List.concat_map (fun u -> u.Llvm_unit.u_hr_so_slots) units
         |> List.sort compare
       in
       let resolve = Buffer.create 256 in
       List.iteri (fun i (n, g) ->
         Printf.bprintf out "%s = private global i32 0\n" g;
         Printf.bprintf out
           "@.hr_slotname%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
           i (String.length n + 1) (Llvm_ctx.llvm_escape_string n);
         (* resolve_cell leaves the cell alone (0: the direct path to this
            image's own copy) when the name is unknown, and stores a known
            name's id atomically: the image may already be running. *)
         Printf.bprintf resolve
           "  call void @march_dispatch_resolve_cell(ptr @.hr_slotname%d, ptr %s)\n" i g)
         cells;
       Buffer.add_string out
         ("\ndefine void @__march_hcr_resolve() {\nentry:\n"
          ^ Buffer.contents resolve
          ^ "  ret void\n}\n");
       Buffer.add_string out
         ("\ndefine void @__march_init(i32 %epoch) {\nentry:\n\
          \  store i32 %epoch, ptr @__march_hcr_epoch\n\
          \  call void @__march_hcr_resolve()\n"
          (* The patch's own closure capture-release and record shape drops,
             as main's prologue registers the base's: without them a closure
             type the patch introduces leaks its captures whenever it is
             released outside its apply.  The keys point into this image,
             which is never unloaded (march_dispatch_retain_image), so they
             stay valid.
             specs/progress/2026-10-13-hcr-patch-closures-not-in-drop-table.md *)
          ^ "  call void @march_clo_drops_register()\n"
          ^ "  ret void\n}\n"
          ^ Llvm_toplevel.clo_drop_registration
              ~rec_drops m);
       (* The slot ABI hash of every boundary function this patch defines,
          one "<name> <hash>\n" line each: the reload server records it as
          the activated version's sig_hash (runtime/march_reload.c,
          activate_items), so ABI_QUERY reports the RUNNING version's ABI
          after a deploy, not "(none)", and the next deploy's gate compares
          against it.  Covered by ACTIVATE7's signed digest of the bytes. *)
       let sig_lines = Buffer.create 256 in
       List.iter (fun (fn : Tir.fn_def) ->
           match Hot_reload.Name_table.id_of hr_names fn.Tir.fn_name,
                 Hashtbl.find_opt hr_sig_hashes fn.Tir.fn_name with
           | Some _, Some h when String.length h = 64 ->
             Printf.bprintf sig_lines "%s %s\n" fn.Tir.fn_name h
           | _ -> ())
         m.Tir.tm_fns;
       let tbl = Buffer.contents sig_lines in
       Printf.bprintf out
         "@__march_hcr_sigs = constant [%d x i8] c\"%s\\00\"\n"
         (String.length tbl + 1) (Llvm_ctx.llvm_escape_string tbl)
     end else
     if m.Tir.tm_tests <> [] then begin
       (* --test mode: emit a @main that calls the test harness.
          For each test fn we emit a string constant for its display name and
          call march_test_run(fn_ptr, name_ptr, setup_or_null).
          setup_all and per-test setup are optional and may not exist. *)
       let has_setup_all = List.exists (fun (fn : Tir.fn_def) ->
           fn.Tir.fn_name = Tir_names.setup_all_fn_name) m.Tir.tm_fns in
       let has_setup = List.exists (fun (fn : Tir.fn_def) ->
           fn.Tir.fn_name = Tir_names.setup_fn_name) m.Tir.tm_fns in
       (* Emit test name string constants directly to out (preamble was already
          flushed to out above, so ctx.preamble writes would be lost). *)
       List.iteri (fun i (_fn_name, display_name) ->
         (* Use the same escaper as intern_string (llvm_escape_string): percent-
            encodes every byte outside printable ASCII and encodes " as \22 and
            \ as \5C.  LLVM parses these three-byte forms back to one byte, so
            String.length display_name + 1 remains the correct array size.
            The previous ad-hoc escaper only handled '\n' → \0A, leaving literal
            " and \ in place; LLVM's C-string parser then interpreted them as
            escape sequences, collapsing two-byte sequences to one byte so the
            actual payload was shorter than nbytes, and clang rejected the IR
            with "constant expression type mismatch". *)
         let escaped = Llvm_ctx.llvm_escape_string display_name in
         let nbytes = String.length display_name + 1 in
         Printf.bprintf out
           "@.test_name_%d = private constant [%d x i8] c\"%s\\00\"\n"
           i nbytes escaped
       ) m.Tir.tm_tests;
       let buf2 = Buffer.create 1024 in
       Buffer.add_string buf2
         "\ndeclare void @march_process_argv_init(i32 %argc, ptr %argv_ptr)\n";
       Buffer.add_string buf2
         "define i32 @main(i32 %argc, ptr %argv_ptr) {\nentry:\n";
       Buffer.add_string buf2
         "  call void @march_process_argv_init(i32 %argc, ptr %argv_ptr)\n";
       Buffer.add_string buf2 "  call void @march_clo_drops_register()\n";
       Buffer.add_string buf2
         "  call void @march_test_init(i32 %argc, ptr %argv_ptr)\n";
       if has_setup_all then
         Buffer.add_string buf2
           (Printf.sprintf "  call void @march_test_setup_all(ptr @%s)\n"
              (Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern Tir_names.setup_all_fn_name)));
       let setup_arg = if has_setup then
         Printf.sprintf "ptr @%s" (Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern Tir_names.setup_fn_name))
       else "ptr null" in
       List.iteri (fun i (fn_name, _display_name) ->
         let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn_name) in
         Printf.bprintf buf2
           "  call void @march_test_run(ptr @%s, ptr @.test_name_%d, %s)\n"
           mangled i setup_arg
       ) m.Tir.tm_tests;
       Buffer.add_string buf2 "  %rc = call i32 @march_test_report()\n";
       Buffer.add_string buf2 "  ret i32 %rc\n}\n";
       Buffer.add_string buf2
         (Llvm_toplevel.clo_drop_registration ~rec_drops m);
       Buffer.add_buffer out buf2
     end else if !Llvm_toplevel.c_exports <> [] then begin
       fn_table_wanted := true;
       Buffer.add_string out (c_library_entries facts m);
       Buffer.add_string out (Llvm_toplevel.clo_drop_registration ~rec_drops m)
     end else begin
       (match main_fn_name with
        | Some name ->
          let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern name) in
          (* [main] takes no parameters ([Desugar.check_main_signature]
             and [Typecheck_retire] reject any), which is [march_spawn_main]'s
             runtime ABI: a bare 0-argument, void-returning function pointer
             (runtime/march_runtime.c's [main_fn_green_thread]).  A
             parameterised entry spawned through it was a SIGBUS once; the
             0-arg thunk that supplied erased capabilities went with the
             `Cap`-parameter form of `main`. *)
          let spawn_target = Printf.sprintf "@%s" mangled in
          (* The function table (see fn_table_block): native targets only,
             the wasm runtime has no crash observers. *)
          let fn_table_setup =
            if Llvm_toplevel.is_wasm_target target then ""
            else begin
              fn_table_wanted := true;
              "  call void @march_fn_table_register(ptr @march_fn_table, \
               ptr @march_fn_table_len, ptr @march_text_end)\n"
            end in
          Buffer.add_string out
            (Printf.sprintf "\ndeclare void @march_process_argv_init(i32 %%argc, ptr %%argv_ptr)\n\
             declare void @march_spawn_main%s(ptr %%fn)\n\
             %s\
             define i32 @main(i32 %%argc, ptr %%argv_ptr) {\nentry:\n\
               call void @march_process_argv_init(i32 %%argc, ptr %%argv_ptr)\n\
               call void @march_clo_drops_register()\n\
             %s\
               call void @march_remote_init()\n\
             %s%s\
               call void @march_spawn_main%s(ptr %s)\n\
               call void @march_run_scheduler()\n\
               ret i32 0\n}\n" (if !Llvm_toplevel.pin_main then "_pinned" else "")
                (if fn_table_setup = "" then ""
                 else "declare void @march_fn_table_register(ptr, ptr, ptr)\n")
                fn_table_setup hr_setup stub_setup
                (if !Llvm_toplevel.pin_main then "_pinned" else "") spawn_target);
          Buffer.add_string out
            (Llvm_toplevel.clo_drop_registration ~rec_drops m)
        | None ->
          (* Library module with no user-defined main: emit a stub @main so
             clang can link a valid binary (forge build type-checks libraries). *)
          Buffer.add_string out
            "\ndefine i32 @main(i32 %argc, ptr %argv_ptr) {\nentry:\n  ret i32 0\n}\n")
     end);

  (* The @march_atom_to_string reverse table, after the units' on-demand
     helpers (a no-op unless the program calls one of the table's callers).
     Every body has been emitted, so the atom names are complete. *)
  (* With more than one unit the on-demand helpers are `linkonce_odr`, and the
     linker may keep another unit's copy: they go after the function table's
     end marker instead (below), outside this unit's bounds. *)
  if not multi then
    List.iter (fun u -> Buffer.add_string out u.Llvm_unit.u_extra_fns) units;
  (let wanted =
     if Llvm_toplevel.atom_table_scans ~jit:false facts.Llvm_ctx.extern_map
     then List.exists (fun u -> u.Llvm_unit.u_atom_table_scan) every
     else List.exists is_called Llvm_toplevel.atom_table_callers in
   let wasm32 = facts.Llvm_ctx.wasm32 in
   if wanted || wasm32 then begin
     let names : (int64, string) Hashtbl.t = Hashtbl.create 64 in
     List.iter (fun u ->
         List.iter (fun (h, n) -> Hashtbl.replace names h n) u.Llvm_unit.u_atom_names)
       every;
     if wasm32 then Llvm_toplevel.check_wasm32_atoms names;
     if wanted then
       Buffer.add_string out
         (Llvm_toplevel.atom_table_ir ~jit:false ~native_rt:facts.Llvm_ctx.native_rt
            ~wasm32 names)
   end);
  List.iter (fun u -> Buffer.add_string out u.Llvm_unit.u_ctor_desc) units;

  (* An embedder can link C implementations beyond the small WASM runtime
     preamble. LLVM still needs a declaration for each referenced symbol,
     even when the linker will later discard the calling function.  Some arms
     write a runtime symbol into the IR themselves, so the text is read too. *)
  if Llvm_toplevel.is_wasm_target target then begin
    let declared = Hashtbl.copy preamble_declared in
    List.iter (fun (ed : Tir.extern_decl) ->
        Hashtbl.replace declared ed.ed_c_name ()) m.Tir.tm_externs;
    List.iter (fun (fn : Tir.fn_def) ->
        Hashtbl.replace declared
          (Llvm_builtins.c_symbol_of_march_name fn.Tir.fn_name) ()) m.Tir.tm_fns;
    let ir = Buffer.contents out in
    let ident c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '_' in
    let rec written from acc =
      match String.index_from_opt ir from '@' with
      | None -> acc
      | Some i ->
        let j = ref (i + 1) in
        while !j < String.length ir && ident ir.[!j] do incr j done;
        written !j (String.sub ir (i + 1) (!j - i - 1) :: acc) in
    List.sort_uniq String.compare (called_c_symbols () @ written 0 [])
    |> List.iter (fun symbol ->
        if not (Hashtbl.mem declared symbol) then
          Option.iter (fun signature ->
              Buffer.add_string out signature;
              Buffer.add_char out '\n')
            (Llvm_builtins.c_declare_signature symbol))
  end;

  (* Capability markers (specs/2026-08-03-forge-cap-audit-design.md §4.3, C).
     Derived from the C symbols the emitted code actually resolved through
     [Llvm_builtins.mangle_extern] — NOT from the declare preamble, which
     lists every builtin unconditionally and would mark every cap in every
     binary.  Emitted after the extra_fns flush so closure wrappers
     (fn-as-value, including builtins routed through closures) have finished
     mangling.  Pinned via @llvm.used so DCE/-dead_strip cannot drop them: a
     marker's absence must always mean "capability unused", never "optimizer
     removed it". *)
  (let caps =
     called_c_symbols ()
     |> List.filter_map March_caps.Cap_symbols.cap_of_symbol
     (* FFI is self-declaring: extern decls mean the module contains C code
        the cap analysis cannot see.  The audit renders IO.Foreign as a
        scope limitation, not a capability row (design §5.2) — but the
        marker must exist in the binary or a stripped-manifest binary could
        hide its foreign code entirely. *)
     |> (fun l ->
          if m.Tir.tm_externs = [] then l
          else
            "IO.Foreign"
            :: (if List.exists (fun (ed : Tir.extern_decl) -> ed.ed_blocking)
                     m.Tir.tm_externs
                then [ "IO.Foreign.Blocking" ] else [])
            @ l)
     |> List.sort_uniq String.compare
   in
   let mangle_cap c = String.map (fun ch -> if ch = '.' then '_' else ch) c in
   (* Per-module attribution (see cap_attrib.mli).  Computed pre-inline by the
      driver and handed in, because by the time we are here the inliner has
      already dissolved the module boundaries this needs.

      Filtered against [caps]: attribution is computed on the pre-opt TIR, so
      a call site that cprop/fold later proves dead would otherwise be
      reported as a capability the final binary does not have.  Intersecting
      guarantees the owner rows are a subset of the flat markers.

      A flat cap with no owner row is UNATTRIBUTED, not absent — indirect
      calls through closures have no statically known callee.  Consumers
      compute that difference themselves rather than reading a sentinel. *)
   let attrib =
     cap_attrib
     |> List.filter (fun (cap, owner) ->
            owner <> "" && List.mem cap caps)
     |> List.sort_uniq compare
   in
   let attributed_owners =
     List.sort_uniq compare (List.map snd attrib)
   in
   let decls_emitted =
     cap_decls
     |> List.filter (fun (_, owner) -> List.mem owner attributed_owners)
     |> List.sort_uniq compare
   in
   if caps <> [] then begin
     List.iter
       (fun cap ->
          Buffer.add_string out
            (Printf.sprintf "@__march_cap_%s = constant i8 1\n"
               (mangle_cap cap)))
       caps;
     (* Distinct prefix, NOT a longer @__march_cap_ name: the forge reader
        matches that prefix and takes the whole remainder as the cap path, so
        @__march_cap_IO_FileRead__BigLib would decode as a bogus capability
        named "IO_FileRead__BigLib".  "__march_capfrom_" shares no prefix with
        "__march_cap_" (they differ at the 12th character).  Cap paths never
        contain "__", so splitting the remainder on the FIRST "__" recovers
        (cap, owner) unambiguously.

        The OWNER is emitted verbatim — LLVM global names permit dots, and
        mangling them would be irreversible: a module named My_Mod and a
        nested module My.Mod would collide on one encoding. *)
     List.iter
       (fun (cap, owner) ->
          Buffer.add_string out
            (Printf.sprintf "@__march_capfrom_%s__%s = constant i8 1\n"
               (mangle_cap cap) owner))
       attrib;
     (* Declared needs, per module.  Same encoding, separate prefix: with
        both channels in the artifact, `forge cap inspect --strict` can
        re-check the capability ceiling on a binary it did not build, which
        the attribution channel alone cannot do (it shows what a module USES,
        never what it PROMISED).  Emitted only for modules that actually have
        attributed use, so this stays proportional to the report rather than
        to the program's module count. *)
     List.iter
       (fun (cap, owner) ->
          Buffer.add_string out
            (Printf.sprintf "@__march_capdecl_%s__%s = constant i8 1\n"
               (mangle_cap cap) owner))
       decls_emitted
   end;
   (* Declared path-scope manifest (specs/todos/2026-08-04-path-scope-
      followups.md): MARCHCAP\x01 <u32 le length> <json>, the blob
      forge/lib/cap_binary.ml scans for.  Only present when some filesystem
      declaration carries a scope, so an unscoped program's IR is unchanged.
      The symbol prefix "__march_capscope_" differs from the flat-marker
      prefix "__march_cap_" at the 12th character, so the marker reader
      cannot decode it as a capability named "manifest". *)
   let manifest_ref =
     match cap_manifest with
     | None -> []
     | Some json ->
       let len = String.length json in
       let blob =
         "MARCHCAP\x01"
         ^ String.init 4 (fun i -> Char.chr ((len lsr (8 * i)) land 0xff))
         ^ json
       in
       let esc = Buffer.create (String.length blob * 2) in
       String.iter
         (fun c ->
            let k = Char.code c in
            if k >= 0x20 && k < 0x7f && c <> '"' && c <> '\\' then
              Buffer.add_char esc c
            else Buffer.add_string esc (Printf.sprintf "\\%02X" k))
         blob;
       Buffer.add_string out
         (Printf.sprintf
            "@__march_capscope_manifest = constant [%d x i8] c\"%s\"\n"
            (String.length blob) (Buffer.contents esc));
       [ "ptr @__march_capscope_manifest" ]
   in
   let refs =
     (if caps = [] then []
      else
        List.map
          (fun cap -> Printf.sprintf "ptr @__march_cap_%s" (mangle_cap cap))
          caps
        @ List.map
            (fun (cap, owner) ->
               Printf.sprintf "ptr @__march_capfrom_%s__%s" (mangle_cap cap)
                 owner)
            attrib
        @ List.map
            (fun (cap, owner) ->
               Printf.sprintf "ptr @__march_capdecl_%s__%s" (mangle_cap cap)
                 owner)
            decls_emitted)
     @ manifest_ref
   in
   if refs <> [] then
     Buffer.add_string out
       (Printf.sprintf
          "@llvm.used = appending global [%d x ptr] [%s], section \
           \"llvm.metadata\"\n"
          (List.length refs) (String.concat ", " refs)));

  if !fn_table_wanted then begin
    let tir_names : (string, string) Hashtbl.t = Hashtbl.create 256 in
    List.iter (fun (fn : Tir.fn_def) ->
        Hashtbl.replace tir_names (Llvm_builtins.mangle_extern fn.Tir.fn_name) fn.Tir.fn_name)
      m.Tir.tm_fns;
    Buffer.add_string out
      (Llvm_toplevel.fn_table_block (Buffer.contents out) (Hashtbl.find_opt tir_names))
  end;
  if multi then
    List.iter (fun u -> Buffer.add_string out u.Llvm_unit.u_extra_fns) units;
  Llvm_ctx.repr_audit_report ();
  (if Tir_verify.enabled () then
     match Llvm_toplevel.check4_findings facts m with
     | [] -> ()
     | fs -> raise (Tir_verify.Failed ("llvm-emit", fs)));
  if !Llvm_toplevel.debug_info then begin
    Buffer.add_string out (Llvm_toplevel.dbg_module_block ());
    Llvm_toplevel.attach_call_dbg (Buffer.contents out)
  end else
    Buffer.contents out
