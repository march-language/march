(** Cycle guard for recursive directory walks that follow symbolic links.

    A walk that descends into every entry [Sys.is_directory] accepts follows
    links to directories, so a link back to a directory already on the path
    (`sub -> .`, `a -> ../a`) is a cycle.  One such link only ends when the
    path grows too long; two in one directory double the walk at every level,
    and it never returns.  A walk threads an {!ancestry} through its
    recursion and enters a directory only when {!enter} allows it.  A link to
    a directory off the current path is still entered, so the files a walk
    finds are unchanged except for the ones it would have found forever. *)

type ancestry
(** The directories on the path from the walk's root to the current one,
    by identity (device and inode, so every spelling of one is the same). *)

val root : ancestry
(** No directory entered yet. *)

val enter : ancestry -> string -> ancestry option
(** [enter a dir]: [None] when [dir] is already in [a] (entering it again
    would loop), else [Some] of [a] with [dir] added.  A directory that cannot
    be examined is entered without being recorded, as before this guard. *)
