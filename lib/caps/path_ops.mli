(** The capability operations that take a filesystem PATH, at which
    argument, and the capability each path is checked under: one table for
    the compile-time literal check ([Typecheck_caps] [literal_path_uses]) and
    the run-time check of a module's own path scope
    ([March_desugar.Desugar_mod_scope]).

    The read/write builtins and the opens ([file_open], [file_open_write],
    [dir_open], [dir_open_write], [csv_open]) take the path at argument 0;
    [file_rename] and [file_copy] take two.  Everything that acts on an open
    file or directory gets no path check: since ocap phase 2 a handle is
    unforgeable. *)

val builtins : (string * (int * string) list) list
(** Builtin -> [(argument index, capability)] for each path argument. *)

val builtin_indices : (string * int list) list
(** [builtins] without the capabilities. *)

val entries : (string * (string * (int * string) list)) list
(** Each builtin's stdlib entry points ([Cap_ops] entries: [File.read] for
    [file_read], [Csv.read_all] for [csv_open], ...) -> the builtin and its
    path arguments.  Every entry takes its path(s) at the builtin's indices
    and returns [Result(_, CapError)]. *)
