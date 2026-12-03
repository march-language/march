type ancestry = (int * int) list

let root = []

let enter (a : ancestry) (dir : string) : ancestry option =
  match Unix.stat dir with
  | exception (Unix.Unix_error _ | Sys_error _ | Failure _) -> Some a
  | st ->
    let id = (st.Unix.st_dev, st.Unix.st_ino) in
    if List.mem id a then None else Some (id :: a)
