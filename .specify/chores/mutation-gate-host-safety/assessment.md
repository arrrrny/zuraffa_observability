# Chore Assessment: Bound and scope the 100% mutation gate so it cannot starve a host

- **Slug**: mutation-gate-host-safety
- **Created**: 2026-12-20T16:05:20Z
- **Source**: pasted text (pool incident + CI evidence gathered in this session)
- **Verdict**: in scope
- **Size**: medium

## Report (verbatim or summarized)

Whenever a forklift pool worker runs `PRISTINE BASE GREEN arrrrny/zuraffa_observability`,
the machine it runs on becomes unreachable. It has happened on a 4-core/16GB Linux
host with no other task running, and repeatedly.

Evidence gathered against this checkout and the live pool:

- `mutation-scope.xml` sweeps 9 files = **314 mutants**, and every mutant re-runs the
  same six-suite command `dart test -j 2 ...` with `timeout="300"`.
- A 2-mutant survey took 14.8s here (~7s/mutant), so the full sweep is ~37 min on a
  fast 16-core host and 2-4h+ on a constrained 4-core host.
- Pool task `96dd4bc8` (PRISTINE BASE GREEN) ran from 11:46 to 15:37 on host
  `medellin` before the host was lost (row later paused; merge task `578e027a`
  failed with "base-red lock stuck past 120m with no live PRISTINE BASE GREEN
  repair"). That ~4h window matches a full sweep, not the test suite.
- GitHub run 50400741712 (master push) died in the mutation job after 1h3m with
  the runner annotation: *"The hosted runner lost communication with the server.
  Anything in your workflow that terminates the runner process, starves it for
  CPU/Memory, or blocks its network access can cause this error."*
- `.github/workflows/ci.yml:61-79` caps that job at `timeout-minutes: 120`, so on
  master the sweep is cancelled/failed by construction. A red mutation check keeps
  the base red, which keeps minting PRISTINE BASE GREEN repairs, each of which
  re-runs the sweep somewhere.
- The plain suite is innocent: `dart test -j 2` is green in 11-22s at ~200MB peak RSS
  (measured), and the live repair on this host ran it green in 22s.

## Summary

The repo's only multi-hour, all-core workload is the full mutation sweep; every
host that runs the repo's gate (CI runners and pool hosts doing a base repair)
runs it, and constrained hosts are starved into unreachability by it. Fixing the
gate's cost and wiring is CI/tooling maintenance, not a product bug or a feature.

## Constitution Check

`.specify/memory/constitution.md` is the untouched scaffold (placeholder
principles, no ratification), so nothing there constrains the approach.
The fleet `AGENTS.md` rules that do bind:

- Test concurrency is capped at 2 on shared hosts (`dart test -j 2`).
- Work happens in a `/tmp` clone; a PR is opened, never merged by the agent.
- The mutation gate fails closed below 100%; the fix must keep that verdict.

## Affected Paths

- `mutation-scope.xml:35` — the six-suite `<command timeout="300">`: the bound on a
  single mutant's test run.
- `.github/workflows/ci.yml:61-79` — the single full-scope mutation job on every
  push and PR, with a 120-minute cap it cannot meet.
- `dart_test.yaml` (absent) — with no repo default, a plain `dart test` (no `-j`)
  fans out to the host's core count instead of the fleet cap of 2.
- `AGENTS.md` `local-ci` section — documents how lanes run the gate; needs the
  "mutation is CI's, full sweeps are sharded" rule.
- `scripts/local_ci.sh` — no edit expected: it parses the workflow at run time, so
  the CI change lands locally automatically.

## Proposed Approach

**Preferred**:

1. **Scope the mutation job by diff on push/PR** in `.github/workflows/ci.yml`:
   `zmutation_gate --run mutation-scope.xml --changed-only --base <base> --head HEAD`
   (`github.event.pull_request.base.sha || github.event.before`, falling back to
   `HEAD~1`). A merge to master then sweeps an empty diff and skips, so master
   stops going red on every push. Keep `timeout-minutes` realistic (30).
2. **Keep the 100% gate honest with a weekly full sweep**: a scheduled
   (and `workflow_dispatch`) job that shards via the gate's first-class support:
   `--emit-shard-config i/4 --emit-out shard-i.xml`, sweep each shard with
   `dart run mutation_test -f all -o shard-out shard-i.xml`, then
   `--aggregate-shards mutation-out --shards 4`. Commit `mutation-weights.txt`
   (`--measure-weights mutation-weights.txt`, a 2s dry census) so the partition is
   mass-balanced. Mirror the canonical recipe in
   `arrrrny/zuraffa_mutation_gate/.github/workflows/reusable-mutation.yml`.
3. **Bound the per-mutant command**: `mutation-scope.xml` timeout `300` -> `90`
   (the whole six-suite run is ~7-11s warm; 90s is generous under contention and
   stops a hung mutant from holding a core for five minutes).
4. **Cap test concurrency repo-wide**: add `dart_test.yaml` with `concurrency: 2`.
5. Document in `AGENTS.md`: a lane host runs the diff gate, never an unsharded
   full sweep; a full sweep is sharded in CI.

**Alternatives**:
- Swap the upstream `mutation_test ^1.8.1` for the fleet fork
  `zuraffa_mutation_test ^2.0.0` (on pub.dev), which supports
  `--select-tests=imports`, `--cache` and `--fail-fast-tests` so a mutant only
  runs the suites that import it. It is the fleet-canonical engine, but it changes
  the engine's verdict and needs a full re-baseline sweep to validate — follow-up,
  not this chore.
- Keep one unsharded full job and only raise the timeout cap: does not stop host
  starvation and still runs for hours.

**Paths likely to change**:
- `.github/workflows/ci.yml`
- `mutation-scope.xml`
- `dart_test.yaml` (new)
- `mutation-weights.txt` (new)
- `AGENTS.md`

**Verification to run**:
- `./scripts/local_ci.sh --plan --event pull_request` and `--event schedule` to
  prove the jobs expand as intended.
- `./scripts/local_ci.sh --job dart` and `--job api` (the real green gate).
- `./scripts/local_ci.sh --job mutation` on the chore branch: the diff touches no
  scoped file, so the sweep skips and exits 0 fast.
- `dart format --set-exit-if-changed lib test`, `dart analyze --fatal-infos lib test`.
- Explicitly NOT the full sweep.

## Risks & Considerations

- Diff-scoped sweeps can miss a pre-existing survivor; the weekly full sharded
  sweep is the backstop.
- Unweighted shard partitions round-robin files and can put the 108-mutant
  `otel_log_exporter.dart` alone on one shard; committing the weights table fixes
  the balance.
- The aggregate fails closed on a stale head, a missing shard or a union that is
  not the scope: artifacts must keep the `mutation-test.xunit.xml`,
  `mutation-shard-files` and `mutation-run.head` layout the canonical workflow uses.
- A shard owning no file exits 3 at emit time and uploads nothing; the aggregate
  accepts fewer artifacts when the union covers the manifest.

## Open Questions

- [NEEDS CLARIFICATION] Shard count: 4 (per shard ~78 mutants, ~40 min on a runner)
  is the default; 6 is the fleet's Tier-1 example. Starting with 4.
