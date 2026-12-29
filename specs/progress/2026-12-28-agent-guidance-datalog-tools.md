# Agent guidance for the tools built on program facts

Logged 2026-12-28.

`forge facts`, `forge audit --paths` and `--narrow`, `forge test --affected` and `forge impact`
were missing from the agent guidance, so an agent read the source to answer what one command
knows.

**What landed.** A `forge-ask` skill (question to command, rule recipes, how to read the
answers), a short table of the commands in `CLAUDE.md`, an `AGENTS.md` that points other coding
agents to `CLAUDE.md` and the skills, and pointers from `forge-search`, `forge-add`,
`march-test`, `march-lang`, `march-debug` and `/build-test`. doc-lint reads the two new files.

**Checked by asking.** Fresh headless sessions got the same neutral questions about a generated
39-module project, once with the old guidance and once with the new. The questions named no
command. One run each, so read it as a check and not as a measurement.

| Question | Old guidance | New guidance |
|---|---|---|
| What would the newer netlib break? | `forge impact`, then a trial copy | `forge impact` |
| What does `main` never reach? | a script over the source, then `forge facts` | `forge facts --rules` |
| What is `IO.NetConnect` for? | read the source | `forge facts --why-cap` |
| Which tests can my edit affect? | `forge test --affected` | the same |
| Least authority for netlib? | `forge audit --narrow` | the same |
| Only Billing may call netlib | `rules.dl`, after reading the reference | `rules.dl` |
| Can two actors wait for each other? | read the source and ran a copy | `forge facts --actors` |
| What does `Billing.tax(3)` return? (control) | not asked | read the source, no skill loaded |

Every new-guidance run except the control loaded `forge-ask`.
