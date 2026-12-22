# CI: a mirror that slows down after the probe no longer uses up the setup budget — DONE (2026-12-22)

`sanitize-gate (2/3)` on #1636 (run 51075225256) failed in "Set up toolchain" after its full
30 minutes: `azure.archive.ubuntu.com` answered the mirror check's 1.5 MB probe in time, then
served `setup-ocaml`'s packages at about 20 kB/s.

`.github/actions/apt-mirror-fallback` now also downloads the packages the job is about to
install (`apt-get install --download-only`) under a 180 s limit. Running out of time counts as a
slow mirror and takes the existing fallback path; a fallback mirror must pass the same test. The
later `apt-get install` steps, `setup-ocaml`'s included, find the files in apt's cache. Any other
download failure changes nothing: the install step reports it as before.

The package names come from the callers (`packages` on the action, `extra-apt-packages` on
`opam-deps`). `setup-ocaml`'s own list is repeated in `opam-deps`; a name missing there is only
not downloaded ahead.

Tested in `ubuntu:24.04` arm64 containers: healthy mirror, no packages named, an unknown package,
no mirror fast enough (the image's files are put back), and a default mirror that runs out of time
followed by a fallback that works. The x86-64 path runs first on the PR's CI.
