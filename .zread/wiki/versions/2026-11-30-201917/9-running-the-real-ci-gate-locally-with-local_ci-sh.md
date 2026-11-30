GitHub Actions is billing-blocked on this repo's private hosting: every workflow run terminates in roughly three seconds with **zero steps executed**. A red check produced under those conditions carries no information about your change, and a green one carries even less. `scripts/local_ci.sh` exists to restore meaning to the question "is CI green?" by executing the *same* gate on your machine — not a hand-maintained imitation of it, but the workflow file itself, parsed at run time. This page covers the script's execution model, every flag, the fidelity boundaries it declares out loud, and how to read its report. It is a **development-environment** page: for the dependency layout the gate depends on, see [Sibling Core Checkout and Dependency Override Resolution](8-sibling-core-checkout-and-dependency-override-resolution).

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1-L12), [AGENTS.md](AGENTS.md#L153-L173)

## The Single-Source-of-Truth Design

The script's central architectural decision is that **it holds no copy of the gate**. It reads `.github/workflows/*.yml` at run time, selects the workflow whose triggers match the event being simulated, and executes that workflow's jobs and steps in declaration order. The consequence is structural: edit the workflow and the local run changes with it, because there is no second artifact that could drift. A conventional "run CI locally" script fails this test — it encodes the steps in shell, and the two copies diverge the first time someone edits the YAML.

To read the workflow without a YAML dependency, the script embeds a small indentation-based parser covering the subset GitHub Actions files actually use: mappings, sequences, flow lists and maps, block scalars (`|` and `>`), quoted and plain scalars, and comments. It is deliberately not a YAML implementation; anything it cannot read raises `YamlError` with a line number rather than guessing. This repo's gate is small enough to sit entirely inside that subset — one job named `dart` on `ubuntu-latest`, six steps: two checkouts, an override rewrite, `setup-dart`, then `dart pub get`, `dart format --set-exit-if-changed`, `dart analyze`, and `dart test`.

```mermaid
flowchart TD
    A["./scripts/local_ci.sh"] --> B["resolve LOCAL_CI_ROOT<br/>(env, git toplevel, ../, script dir)"]
    B --> C["exec python3 with heredoc body"]
    C --> D["workflow_files()<br/>.github/workflows/*.yml"]
    D --> E{"--workflow given?"}
    E -- yes --> F["use that path"]
    E -- no --> G["pick_workflow(files, event)<br/>trigger match + gate-name heuristics"]
    F --> H["parse_workflow()<br/>embedded YAML subset"]
    G --> H
    H --> I["Runner.run()<br/>job_order() honours needs"]
    I --> J["run_combo()<br/>expand strategy.matrix"]
    J --> K["run_step() per step"]
    K --> L["summary() + exit 0/1"]
```

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L58-L76), [scripts/local_ci.sh](scripts/local_ci.sh#L114-L119), [scripts/local_ci.sh](scripts/local_ci.sh#L349-L365), [scripts/local_ci.sh](scripts/local_ci.sh#L1964-L2015), [.github/workflows/ci.yml](.github/workflows/ci.yml#L1-L40)

## First Run: Plan, Then Execute

The safest entry point is `--plan`, which prints every step that would run — including the expanded `run:` body and its working directory — and executes nothing. Read the plan once to confirm the script picked the workflow you expected, then run for real.

```bash
./scripts/local_ci.sh --plan    # print the step list, run nothing
./scripts/local_ci.sh           # run every job of the pull_request workflow
```

The startup banner is part of the contract, not decoration. It names the resolved repository root, the chosen workflow and its `name:`, the simulated event, and the platform divergence (CI runs `ubuntu-latest`; this runs on `darwin`). It also warns when your working tree has uncommitted changes — CI checks out the committed tree, so an uncommitted fix can make a local run green and a CI run red. When the checkout carries gitignored or untracked paths that CI's clean clone would not have, the banner says how many there are and how to list them.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L14-L24), [scripts/local_ci.sh](scripts/local_ci.sh#L1381-L1390), [scripts/local_ci.sh](scripts/local_ci.sh#L2097-L2153)

## Flag Reference

| Flag | Effect | Implementation |
| --- | --- | --- |
| *(none)* | Run every job of the selected workflow, in dependency order | `Runner.run` → `job_order` |
| `--plan`, `--dry-run` | Print each step and its command; execute nothing | `run_step` returns before `stream_command` |
| `--list` | Print workflows, their triggers, and their job ids | `do_list` |
| `--job <id>` | Run a single job by id; unknown id exits 2 | `Runner.run` filter |
| `--event <name>` | Simulate a different trigger (default `pull_request`) | `pick_workflow` trigger match |
| `--workflow <path>` | Force a specific workflow file | `run` explicit path |
| `--keep-going` | Continue past failures instead of stopping at the first | `fail` skips `sys.exit(1)` |
| `--strict` | Count local-only failures as real failures | `run_step` bypasses `ci_absent_hits` |
| `--allow-outside-clone` | Permit a step that would clone over an existing sibling checkout | `run_step` skips the `clone_targets` guard |
| `-v`, `--verbose` | Echo each expanded command before running it | `run_step` print branch |
| `-h`, `--help` | Print the embedded documentation | `main` |

Exit status is **0 when every executed step passed, 1 otherwise**, and 2 for argument or workflow-resolution errors. That makes the script usable directly as a pre-push or pre-commit gate.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L14-L24), [scripts/local_ci.sh](scripts/local_ci.sh#L2032-L2071), [scripts/local_ci.sh](scripts/local_ci.sh#L2154-L2158)

## How the Workflow Is Selected

Workflow choice is a two-stage decision. First, the script keeps only the workflows whose `on:` triggers include the simulated event. Then it separates **gates** from **automation**: a name matching `ci|test|check|build|lint|analyze|validate|quality|gate|pipeline|dart|flutter|…` is a check of your change, while a name matching `claude|codex|copilot|coderabbit|review|label|release|publish|deploy|stale|bot|dependabot|…` is machinery around a pull request. Running the latter locally would call a bot, publish a package, or relabel an issue — never what "is CI green?" means. Preference goes to the gate-looking name; the choice is announced in the banner whenever the heuristic had to break a tie.

For this repository the decision is trivial and deterministic: `.github/workflows/ci.yml` declares `on: push (branches: [master])` and `on: pull_request`, its stem `ci` matches the preferred pattern, and it is the only workflow file present. Both `--event push` and the default `--event pull_request` therefore select it.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1972-L2015), [scripts/local_ci.sh](scripts/local_ci.sh#L1952-L1961), [.github/workflows/ci.yml](.github/workflows/ci.yml#L3-L6)

## Inside a Step: Two Dispatch Paths

Every step goes through the same preamble — evaluate `if:`, build the expression context, then branch on whether the step is a `uses:` action or a `run:` shell body. Before either branch runs, the preamble enforces CI's implicit `if: success()`: once a job has an unsoftened failed step, later steps without an explicit `if:` are skipped, exactly as GitHub skips them, even inside a job-level `continue-on-error` job.

```mermaid
flowchart TD
    S["step"] --> IF{"if: verdict"}
    IF -- "not true" --> SKIP["SKIP with reason"]
    IF -- true --> U{"uses:?"}
    U -- yes --> UA{"action family"}
    UA -- "checkout" --> CH["emulate_checkout<br/>symlink if with: path:"]
    UA -- "cache / artifact / codecov" --> NOOP["note: no-op locally"]
    UA -- "setup-dart, setup-node,<br/>flutter-action, rust-toolchain, …" --> ASSERT["assert_toolchain<br/>local version vs pinned"]
    UA -- "anything else" --> SKIP
    U -- no --> R["run: body"]
    R --> EXP["expand ${{ }}"]
    EXP -- "unresolved ref" --> SKIP
    EXP -- resolved --> GUARDS["apt probe · outside-clone guard<br/>cargo cross-target verdict"]
    GUARDS --> EXEC["bash -e -o pipefail -c<br/>stream output, mask secrets"]
```

### `uses:` steps become assertions, not executions

The script never runs a GitHub Action. It classifies the action instead. Toolchain setups become a **version assertion** against the locally installed tool: `dart-lang/setup-dart` checks `dart --version`, `flutter-action` checks `flutter --version`, `setup-node`/`setup-python`/`setup-go`/`setup-java` and eleven others follow the same pattern. A pin of `stable`, `beta`, `dev`, `latest`, or `current` is accepted with the local banner printed; a concrete pin is compared with a short-pin-aware matcher, so a workflow pinning `22` matches a local `22.4.1`. A missing tool is a **failure**, because that step would fail in CI too. A version mismatch is **advisory** — flagged, not fatal. `actions/checkout` is emulated (a `with: path:` input becomes a self-referential symlink removed at exit, so `working-directory: <path>` steps resolve), and cache/artifact/coverage actions are noted as no-ops.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1180-L1214), [scripts/local_ci.sh](scripts/local_ci.sh#L1449-L1504), [scripts/local_ci.sh](scripts/local_ci.sh#L969-L992), [scripts/local_ci.sh](scripts/local_ci.sh#L1527-L1573)

### `run:` steps execute with a synthesized GitHub environment

A `run:` body is expanded, guarded, and then executed under `bash -e -o pipefail -c` (or `sh -e -c` when the step declares `shell: sh`). Output is streamed live and simultaneously captured, with every locally supplied secret value replaced by `***` on each line — the same masking GitHub applies in a run log. The child environment receives `CI=true`, `GITHUB_ACTIONS=true`, `GITHUB_WORKSPACE`, `GITHUB_REPOSITORY`, `GITHUB_REF_NAME`, `GITHUB_EVENT_NAME`, and forced `RUNNER_TEMP` / `RUNNER_OS` / `RUNNER_ARCH` / `RUNNER_TOOL_CACHE`. These are forced rather than defaulted deliberately: an ambient `RUNNER_TEMP` from your shell is not a runner-provided value, and honouring it would fork the two spellings a workflow may read.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1216-L1233), [scripts/local_ci.sh](scripts/local_ci.sh#L1343-L1379), [scripts/local_ci.sh](scripts/local_ci.sh#L1690-L1714)

## What It Refuses to Fake

The script's most valuable property is that **it never guesses**. Each unreproducible dimension is either verified against a local probe or skipped with the reason printed. This is what separates a signal from a plausible-looking lie.

| Dimension | Local behaviour | Verdict class |
| --- | --- | --- |
| Linux packages (`sudo apt-get install`) | Mapped through `APT_EQUIVALENTS` to a local presence probe (`pkg-config`, `openssl`, `sqlite3`, `cc`, …) | verified, warned, or skipped |
| `${{ secrets.* }}` | Resolved for real from `LOCAL_CI_SECRET_<NAME>` or `LOCAL_CI_SECRETS` | real, or blanked to `""` |
| `${{ inputs.* }}`, `${{ vars.* }}`, `${{ steps.* }}`, `${{ needs.* }}`, `${{ github.event.* }}` | No local context exists | step **skipped**, reason printed |
| `uses:` actions | Toolchain assertion / no-op note / skip by name | checked or skipped |
| `container:` jobs | Run on the host toolchain | noted |
| `runs-on: windows-*` | Cannot be reproduced on this host | job **skipped** |
| `strategy.matrix` | Cross product, then `include` merge, then `exclude` drop | expanded |
| `continue-on-error: true` | Advisory, as in CI | advisory |
| `cargo … --target <triple>` | Verified against local rustup toolchains | run, override, skip, or fail |
| Untracked/gitignored paths | A failure naming only those is local-only | local-only unless `--strict` |

### Secrets are the one context you can supply for real

Blanking every unresolvable reference is correct for `inputs.` and `vars.`, but it creates an inversion for registry credentials: the gate blanks the variable, the package manager demands it, and the run goes red behind an infrastructure error on a tree that is green in CI. The operator running the gate locally *has* the value, so the script accepts it. `LOCAL_CI_SECRET_PUB_ZUZU_TOKEN=… ./scripts/local_ci.sh` resolves `${{ secrets.PUB_ZUZU_TOKEN }}` to that value; `LOCAL_CI_SECRETS="PUB_ZUZU_TOKEN" ./scripts/local_ci.sh` reads the name from your ambient environment instead. Matching is case-insensitive, as GitHub's is. A listed name with no ambient value is named at startup and stays blanked. Only **names** are ever printed — the summary reports which secrets resolved for real and which were blanked, and any value a step echoes is masked to `***`.

An `env:` entry that needs unavailable context is exported as the **empty string**, not as its literal `${{ … }}` text. That distinction matters: GitHub resolves an undefined secret to `""`, so the variable is present-but-empty in CI. Dropping it would make a step under `set -u` or `${VAR:?}` fail locally while passing in CI — the same inversion one layer down.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L26-L55), [scripts/local_ci.sh](scripts/local_ci.sh#L370-L441), [scripts/local_ci.sh](scripts/local_ci.sh#L526-L545), [scripts/local_ci.sh](scripts/local_ci.sh#L1113-L1162), [scripts/local_ci.sh](scripts/local_ci.sh#L1239-L1252), [scripts/local_ci.sh](scripts/local_ci.sh#L1680-L1687)

### The outside-clone guard protects your sibling checkout

A CI checkout starts empty, so bootstrapping steps clone sibling repositories into `../`. Locally those paths are your **real** working trees. Cloning over one fails, and the follow-up `git -C <sibling> checkout` would move someone else's `HEAD`. The script detects `git clone <url> <dst>` destinations that exist outside the repository root and skips the step loudly. `--allow-outside-clone` overrides this, and should be used only when you intend to overwrite the sibling tree. The related `actions/checkout` emulation covers this repo's own gate: `Checkout core zuraffa into the workspace` (`path: zuraffa-core`) becomes a temporary symlink to the checkout root, removed via `atexit` when the run ends — which is what lets the subsequent `sed` override rewrite and `dart pub get` resolve against a core tree.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1263-L1274), [scripts/local_ci.sh](scripts/local_ci.sh#L1853-L1867), [scripts/local_ci.sh](scripts/local_ci.sh#L93-L108), [.github/workflows/ci.yml](.github/workflows/ci.yml#L15-L22)

## Reading the Report

The summary line is a census, and each category carries a distinct claim: `ran` steps executed and passed; `checked/pinned` covers toolchain assertions and no-op notes; `targets` counts verified rust cross targets; `skipped` are dimensions the host cannot answer; `advisory` are `continue-on-error` outcomes and version mismatches; `local-only` are failures confined to paths CI's clean clone lacks; `failed` are real gate failures. Only `failed` affects the exit status.

| Symbol | Meaning | Affects exit code |
| --- | --- | --- |
| `✓` | Step passed, or toolchain/target verified | no |
| `⚠` | Advisory, local-only, or skipped | no |
| `✗` | Real failure | **yes** |
| `–` | No-op noted (checkout at root, cache/artifact) | no |

The **local-only** classification deserves attention because it prevents a common false alarm. Whole-tree commands such as `dart analyze .` see gitignored and untracked paths that CI never has. When a failing step's diagnostic names *only* such paths, the run reports it as local-only rather than as a CI failure — but regenerated-everywhere directories (`build/`, `.dart_tool/`, `node_modules/`, `__pycache__/`) are explicitly excluded from that leniency, so a failure naming one of those is a real failure. `--strict` removes the leniency entirely.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1666-L1687), [scripts/local_ci.sh](scripts/local_ci.sh#L1717-L1741), [scripts/local_ci.sh](scripts/local_ci.sh#L1744-L1806), [scripts/local_ci.sh](scripts/local_ci.sh#L1402-L1409)

## Troubleshooting

| Symptom | Cause | Resolution |
| --- | --- | --- |
| `no .github/workflows in this repo` | Run from outside a checkout, or `LOCAL_CI_ROOT` points elsewhere | Run inside the repo, or set `LOCAL_CI_ROOT` explicitly |
| Step skipped: `needs GitHub context: secrets.X` | Unresolvable reference; no local value supplied | Supply `LOCAL_CI_SECRET_X=…`, or accept the skip |
| `env set empty locally: TOKEN (secrets.X)` | Same cause, at the `env:` layer | Supply the secret; the empty export matches CI's behaviour |
| `✗ dart is NOT installed` | Toolchain assertion found no local `dart` | Install the Dart SDK; this step would fail in CI too |
| `⚠ local dart is 3.9.0, workflow pins 3.11.0` | Version mismatch, advisory only | Align the SDK if you want CI-identical results |
| `SKIP would clone over an existing local checkout` | The outside-clone guard fired | Normal — your sibling checkout already exists; only pass `--allow-outside-clone` deliberately |
| `SKIP no local toolchain carries the wasm32-wasip2 target` | Host toolchain lacks the cross target | `rustup target add <target>`, or put a rustup-managed cargo first on `PATH` |
| `✗ cargo is NOT installed` | No rust toolchain at all — a missing toolchain, not a missing target | Install rust; the step fails in CI too |
| `⚠ LOCAL ONLY: every path in the output is under .zread/` | Failure confined to a path CI's clean clone lacks | Not a CI failure; use `--strict` to count it |
| `note: working tree has uncommitted changes` | CI runs the committed tree | Commit, or accept that your local run tests more than CI will |
| `unknown argument '--foo'` | Typo, or a flag from a newer script version | Check `--help`; the canonical copy lives in `arrrrny/forklift` |

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L1502-L1504), [scripts/local_ci.sh](scripts/local_ci.sh#L1555-L1573), [scripts/local_ci.sh](scripts/local_ci.sh#L1303-L1308), [scripts/local_ci.sh](scripts/local_ci.sh#L2151-L2153), [AGENTS.md](AGENTS.md#L213-L214)

## Where to Go Next

The gate is only as meaningful as the dependency graph beneath it. [Sibling Core Checkout and Dependency Override Resolution](8-sibling-core-checkout-and-dependency-override-resolution) explains why `pubspec.yaml` declares a hosted `zuraffa: ^7.6.1` constraint with no committed path override, and how the `sed` step in this workflow fits that model. For the agent-facing workflow that surrounds the gate — spec-driven planning, extensions, and skills — continue to [Spec-Driven Workflow, Extensions, and Agent Skills](10-spec-driven-workflow-extensions-and-agent-skills). To ship what the gate has just validated, read [Releasing to pub.dev Under the Fleet Mono Version Policy](11-releasing-to-pub-dev-under-the-fleet-mono-version-policy).