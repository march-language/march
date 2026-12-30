# `GITHUB_TOKEN` is not on a command line any more

2026-12-30.

`Toolchain.curl_get` sends `GITHUB_TOKEN` to the GitHub API, for its rate limit. It
did that with `curl -H 'Authorization: Bearer <token>'`:

- any user of the machine could read it in the process list;
- `capture` reports a command that failed with its whole text, so a rate limit, a
  tag that does not exist or a network error printed the token.

The token now goes to curl's stdin (`curl -K -`), written by the shell's own
`printf`, and the error says only which address could not be fetched. `install.sh`
does the same.

Test: `forge/test/test_forge.ml`, "GITHUB_TOKEN is not shown".
