Releasing `zuraffa_observability` is not a per-package decision. The zuraffa fleet ships **one version number for every package**, so a release here is the tail end of a fleet-wide version bump: the version in `pubspec.yaml`, the `zuraffa` caret constraint, the install line in `README.md`, and the top entry of `CHANGELOG.md` must all agree before `dart pub publish` runs. This page documents that coupling, the exact command sequence, the lockfile obligation the fleet rule adds on top, and the places where the repository's own release documentation has drifted from its declared state — all of which you must reconcile in the same change that cuts the version.

Sources: [PUBLISH.md](PUBLISH.md#L1-L25) · [pubspec.yaml](pubspec.yaml#L1-L23)

## The Mono Version Invariant

The policy is stated in one line at the bottom of the publishing guide: *every package in the zuraffa fleet shares one version number*, and the fleet is bumped with `../zuraffa/scripts/update_fleet.sh <version>`. The same line adds the obligation that makes the policy enforceable from this repository: whenever a version is updated, the install guide in `README.md` **must** be moved to that release version in the same change. Note that the sentence is truncated in the file itself (it ends mid-clause at "no"), so treat the operative rule as the legible part — README moves with the version, atomically.

Sources: [PUBLISH.md](PUBLISH.md#L24-L24)

Four surfaces carry the version, and a release is correct only when all four read the same value:

| Surface | File / location | Current value | Who writes it |
| --- | --- | --- | --- |
| Package version | `pubspec.yaml` → `version:` | `7.6.1` | `update_fleet.sh` |
| Core constraint | `pubspec.yaml` → `dependencies.zuraffa` | `^7.6.1` | `update_fleet.sh` |
| Install guide | `README.md` → "Requires `zuraffa: ^…`" | `^7.6.1` | `update_fleet.sh` (policy-mandated) |
| Release entry | `CHANGELOG.md` → topmost heading | `## 7.6.1 - 2026-11-20` | `update_fleet.sh` / release author |

Sources: [pubspec.yaml](pubspec.yaml#L3-L14) · [README.md](README.md#L51-L57) · [CHANGELOG.md](CHANGELOG.md#L1-L3)

The policy also overrides semantic intent. Commit `9c644b8` stamped a **`8.0.0`** release entry for the breaking `opentelemetry` → `dartastic_opentelemetry` migration; the next fleet alignment (`e451ff9`) rewrote that heading and the `pubspec.yaml` version down to **`7.6.0`**, keeping the "(breaking)" prose but dropping the major bump. A breaking change in this fleet therefore rides a **minor** fleet version, and the CHANGELOG text — not the number — is what signals the break.

Sources: [CHANGELOG.md](CHANGELOG.md#L5-L14) · [pubspec.yaml](pubspec.yaml#L3-L3)

## The Release Path

```mermaid
flowchart TD
    A["Fleet decision: next version V"] --> B["../zuraffa/scripts/update_fleet.sh V"]
    B --> C["pubspec.yaml: version + zuraffa: ^V"]
    B --> D["README.md install guide -> ^V"]
    B --> E["CHANGELOG.md top entry -> V"]
    C --> F["Lockfile dance: rm pubspec.lock && dart pub get"]
    F --> G["Align caret constraints to what resolved"]
    G --> H["dart pub outdated -> file upgrade chore issue"]
    H --> I["dart format --set-exit-if-changed . && dart analyze && dart test"]
    I --> J["dart pub publish --dry-run (no errors)"]
    J --> K["dart pub publish (publisher: zuraffa.com)"]
```

The script is the single writer for the version surfaces; the human obligations are everything the script cannot do — resolve, align, gate, dry-run, publish. `PUBLISH.md` enumerates them as six numbered steps, and the fleet policy note is appended after them rather than interleaved, which is why the README obligation is easy to miss when you follow the list top-to-bottom.

Sources: [PUBLISH.md](PUBLISH.md#L12-L24)

## Step 1 — Bump the Fleet, Not the Package

Run the fleet script from the sibling core checkout, passing the version as its single argument. Its commit message is the canonical description of its reach: *"Versions, zuraffa constraint ^7.6.1, xml override 7.1.0, README install guides and CHANGELOG refreshed by scripts/update_fleet.sh."* The script is idempotent to the point of being noisy — the 7.6.1 bump landed as **three** consecutive `chore(fleet): mono-version alignment to 7.6.1` commits (`e41e438`, `93c3502`, `99f4c52`), where the second and third changed nothing but a trailing blank line in `pubspec.yaml`. Re-running it is safe; re-running it without committing the result is what produces those empty commits.

Sources: [pubspec.yaml](pubspec.yaml#L20-L28)

One structural quirk to expect: `.dart_tool/` is **tracked** in this repository (`package_config.json`, `package_graph.json`, the `pub/bin` snapshot, the incremental kernel). A fleet bump that runs `dart pub get` therefore also rewrites generated resolution artifacts, and the alignment commit carries them — `e41e438` touched `.dart_tool/package_config.json` and `.dart_tool/package_graph.json` alongside the four authored files. Do not "clean up" those diffs; they are the record of what the resolver actually picked.

Sources: [.dart_tool/package_config.json](.dart_tool/package_config.json#L497-L501) · [.dart_tool/package_graph.json](.dart_tool/package_graph.json#L8-L8)

## Step 2 — The Lockfile Obligation

The fleet's dependency rule is stricter than "bump the constraint": **the lockfile is what ships**, so the declared constraint must be aligned to what actually resolved. The prescribed sequence is `rm -f pubspec.lock && dart pub get`, then set every caret constraint to the version the resolver chose. The rationale given is exact — a `pubspec.yaml` saying `^7.3.8` next to a resolved `7.4.2` only guarantees the next machine resolves to something else, so the release you just cut is not the release anyone else gets.

Sources: [AGENTS.md](AGENTS.md#L239-L252)

This repository is currently in exactly that state, and it is the first thing a release author must fix:

| Artifact | Declares / resolves | Value |
| --- | --- | --- |
| `pubspec.yaml` constraint | declares | `zuraffa: ^7.6.1` |
| `pubspec.lock` | resolves | `zuraffa 7.6.0` (sha `ef610afd…`) |
| `.dart_tool/package_config.json` | resolves to cache | `zuraffa-7.6.0` |
| `.dart_tool/package_graph.json` | records | `7.6.0` |

Sources: [pubspec.yaml](pubspec.yaml#L14-L14) · [pubspec.lock](pubspec.lock#L660-L667) · [.dart_tool/package_config.json](.dart_tool/package_config.json#L497-L501)

The drift is historical, not accidental: commit `e41e438` moved the lock from `7.5.1` to `7.6.0` in the same commit that set the constraint to `^7.6.1`, and no later commit re-resolved. Because `^7.6.1` cannot be satisfied by `7.6.0`, the next `dart pub get` must re-resolve rather than reuse the lock — which succeeds only if the fleet core version is published and reachable. Treat "constraint ahead of lock" as a hard pre-publish defect: it means the artifact you are about to upload was never resolved against the constraint you are publishing.

Then discharge the second half of the rule: `dart pub outdated` lists every package whose declared constraint refuses an available upgrade. Those are the upgrades this release did **not** take. The publish **continues as normal** — you do not block the release — but you **must** file a GitHub chore issue naming the packages, current and available versions, and whether a constraint or a transitive pin holds each one. A publish that silently leaves upgrades on the table is a publish nobody knows is stale.

Sources: [AGENTS.md](AGENTS.md#L254-L278)

## Step 3 — CHANGELOG Mechanics

New entries are **prepended to the top of the file, above the `# Changelog` H1**, which sits at line 91 — below every 7.x entry and above the historical `0.1.x` entries. This inverts the usual convention, and it is load-bearing: the fleet script finds and rewrites the topmost heading, so inserting your entry below the H1 hides it from the tooling and from any reader who assumes the file is ordered normally.

Sources: [CHANGELOG.md](CHANGELOG.md#L1-L3) · [CHANGELOG.md](CHANGELOG.md#L91-L108)

Two artifacts of script-generated entries are visible in the current file and are worth guarding against. The 7.6.1 body is a single truncated line ending in "deprecated fl", and the `installGlobalErrorCapture()` bullet appears **verbatim twice** — once under 7.6.0 and again under 7.5.1. When the fleet script writes the summary line, verify it is complete and that you have not duplicated the previous release's body into the new heading.

Sources: [CHANGELOG.md](CHANGELOG.md#L3-L3) · [CHANGELOG.md](CHANGELOG.md#L37-L56)

## Step 4 — The Pre-Publish Gate, and Why It Is Wider Than CI

The release gate is the four-command chain from `PUBLISH.md`: `dart format --set-exit-if-changed .`, `dart analyze`, `dart test`, then `dart pub publish --dry-run` which **must report no errors**. Note the scope difference from CI, which is the practical reason the local gate is not optional:

| Dimension | CI (`.github/workflows/ci.yml`) | Release gate (`PUBLISH.md`) |
| --- | --- | --- |
| Format | `dart format --set-exit-if-changed lib test` | `dart format --set-exit-if-changed .` |
| Analyze | `dart analyze lib test` | `dart analyze` (whole package) |
| Test | `dart test` | `dart test` |
| Dry-run publish | none — no publish job exists | `dart pub publish --dry-run`, zero errors required |
| Core dependency | sibling checkout rewritten by `sed` | published `zuraffa` per the constraint |

Sources: [.github/workflows/ci.yml](.github/workflows/ci.yml#L32-L39) · [PUBLISH.md](PUBLISH.md#L12-L19)

CI analyzes and formats `lib` and `test` only, so `example/README.md` — added fleet-wide for the pub.dev/pana score in 7.6.1 — is **outside** the automated gate while being inside the release gate's `.` scope. That file is the one most likely to fail your local run and pass CI. The repository also enables `strict-casts` in the analyzer config, so an implicit cast anywhere in the package fails `dart analyze` with no CI signal to warn you first.

Sources: [.github/workflows/ci.yml](.github/workflows/ci.yml#L32-L36) · [example/README.md](example/README.md#L1-L6) · [analysis_options.yaml](analysis_options.yaml#L1-L3)

To rehearse the CI half of the gate on your own machine before the release run, use the workflow-parsing local runner rather than a hand-copied command list — see [Running the Real CI Gate Locally with local_ci.sh](9-running-the-real-ci-gate-locally-with-local_ci-sh).

## Step 5 — Publish Shape: No Local Override to Remove

The publishing guide is explicit that the `dependency_overrides:` block pointing `zuraffa` at `../zuraffa` **has been removed for good**: the published core version resolves the dependency, so there is nothing to strip before publishing and nothing to restore afterwards. The only surviving override is the fleet-wide `xml: 7.1.0` pin, kept so graphs that still transitively pull the abandoned `minio` (xml 6.x) resolve cleanly. Publishing happens under the **zuraffa.com** publisher, and there is no automated publish job — the workflow file contains a single `dart` job.

Sources: [PUBLISH.md](PUBLISH.md#L3-L10) · [pubspec.yaml](pubspec.yaml#L20-L23) · [.github/workflows/ci.yml](.github/workflows/ci.yml#L8-L10)

Two consequences follow. First, CI's step *"Point the zuraffa override at the CI core checkout"* (`sed -i 's|path: ../zuraffa|path: zuraffa-core|'`) no longer matches anything in `pubspec.yaml` — it is a silent no-op, and the core checkout it stages is now unused by resolution. Second, no `git tag` is cut for releases: the repository's tags stop at `v0.1.0` and `v0.1.1`, and neither `PUBLISH.md` nor the workflow creates one, so the version in `pubspec.yaml` plus the CHANGELOG heading are the release record. For the development-time sibling-checkout story that the override used to serve, see [Sibling Core Checkout and Dependency Override Resolution](8-sibling-core-checkout-and-dependency-override-resolution).

Sources: [.github/workflows/ci.yml](.github/workflows/ci.yml#L15-L22) · [PUBLISH.md](PUBLISH.md#L12-L19)

## Documentation Drift to Fix in the Same Change

The mono version policy requires the README to move with the version, and the fleet script does move the two `^7.x.y` occurrences. What it does **not** fix is the surrounding prose, which still describes the removed override. Both drifts below are verifiable in the current tree and both should be corrected in the release change that bumps the version, because they misdescribe the publish shape at exactly the moment a consumer reads them.

| Location | Says | Reality |
| --- | --- | --- |
| `README.md` Development section | `pubspec.yaml` carries "a `dependency_overrides` entry resolving `zuraffa` to the local core checkout", and a sibling `../zuraffa` checkout "is required for `dart pub get`, `dart analyze`, and `dart test`" | The `zuraffa` path override was removed for good; only `xml: 7.1.0` remains |
| `PUBLISH.md` policy line | Sentence ends at "…in the same change — no" | The README obligation is stated but the clause is truncated |

Sources: [README.md](README.md#L164-L181) · [PUBLISH.md](PUBLISH.md#L24-L24)

## Troubleshooting

| Symptom | Cause | Action |
| --- | --- | --- |
| `dart pub get` re-resolves instead of reusing the lock | Declared `^V` is ahead of the locked core version | Re-run the lockfile dance; confirm the fleet core `V` is published |
| Version reads `7.6.1` but CHANGELOG says `8.0.0` | A pre-fleet entry survived the alignment | Re-run `update_fleet.sh V`; the script rewrites the topmost heading |
| `dart analyze` or format fails locally but CI is green | Gate scope is `.` locally vs `lib test` in CI — usually `example/` | Fix the example, or widen the CI paths deliberately |
| Two identical CHANGELOG bodies under different versions | Previous release body duplicated into the new heading | Keep one body per version; the script only rewrites the heading |
| Empty `chore(fleet): …` commit | Fleet script re-run without changes and committed | Amend or drop; the extra commit adds a blank line only |
| `dart pub outdated` lists held packages | Constraint or transitive pin refuses the upgrade | Publish anyway; file the chore issue with names and versions |

Sources: [AGENTS.md](AGENTS.md#L254-L265) · [.github/workflows/ci.yml](.github/workflows/ci.yml#L32-L39)

## Where to Go Next

Having cut the version, the surrounding mechanics are documented separately: the release is only meaningful once the seam and export behaviour it ships are understood — start with [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package) for what the published surface actually promises, then [The dartastic Migration: Replacing the Workiva opentelemetry Shim](15-the-dartastic-migration-replacing-the-workiva-opentelemetry-shim) for the breaking change that the 7.6.0 fleet minor carried. For the specification-driven workflow that governs how such a change is proposed before it is released, see [Spec-Driven Workflow, Extensions, and Agent Skills](10-spec-driven-workflow-extensions-and-agent-skills).