(** Scrub forgepm-shaped API keys (`fpm_` + 64 hex, specs §14.5) from text
    before it is shown. Defence in depth for messages that come from a server
    or subprocess: forge never formats a key into output itself. *)

let is_hex c = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')

let keys s =
  let n = String.length s in
  let b = Buffer.create n in
  let rec go i =
    if i >= n then ()
    else if i + 68 <= n && String.sub s i 4 = "fpm_"
            && (let ok = ref true in
                for j = i + 4 to i + 67 do if not (is_hex s.[j]) then ok := false done;
                !ok)
    then begin
      Buffer.add_string b "fpm_[redacted]";
      go (i + 68)
    end else begin
      Buffer.add_char b s.[i];
      go (i + 1)
    end
  in
  go 0;
  Buffer.contents b
