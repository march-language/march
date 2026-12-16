# CI: march-setup no longer pulls alpine from Docker Hub on a z3 cache hit

`[P1]` CI infrastructure. Done 2026-12-16.

## Bug

`.github/actions/march-setup/action.yml`'s step "Build the pinned z3 (cache miss only)"
ran `docker run ... alpine:3.21 ... install-z3.sh` on every Linux job, cache hit or not.
`install-z3.sh` does nothing when the z3 is already there, but `docker run` still pulls
`alpine:3.21` from Docker Hub first. On 2026-12-16 Docker Hub refused those pulls
(`unauthorized: incorrect username or password`, then `toomanyrequests`), so the first
Linux job of every PR run failed at setup with exit 125 and the first-failure step
cancelled the rest. The job logs show `Cache hit for: z3-Linux-X64-release-...` right
before the failed pull.

## Fix

The step checks for `$HOME/.cache/march-z3/z3` first and skips the build, and Docker,
when it is there. This is the guard the copy of this step in `ci.yml` (the
`refine-agreement` setup) already had.

## Not changed

A cache miss still needs Docker Hub, as before.
