When you contribute to `zuraffa_observability` or run its test suite locally, you need a clear mental model of how Dart's Pub package manager resolves `zuraffa` core and transitive dependencies across three distinct environments: your local machine, the local CI gate (`scripts/local_ci.sh`), and GitHub Actions CI. This guide explains why `pubspec.yaml` declares a hosted `zuraffa: ^7.6.1` constraint without a committed path override, how the fleet-wide `xml: 7.1.0` override works, how to link a sibling `../zuraffa` checkout when developing core features, and how CI automatically stages the core repository.

Sources: [pubspec.yaml](pubspec.yaml#L1-L24), [README.md](README.md#L164-L182), [PUBLISH.md](PUBLISH.md#L1-L25)

## How Dependency Resolution Is Structured
First principles in Dart tell us that `pubspec.yaml` defines three categories of dependencies: **direct main dependencies** shipped to consumers, **direct dev dependencies** used for testing, and **`dependency_overrides`** that force the version of a package across the entire transitive dependency graph. In `zuraffa_observability`, `zuraffa` is a direct main dependency constrained to `^7.6.1` alongside `dartastic_opentelemetry: 1.1.0-beta.17` and `logging: ^1.3.0`, while `http: ^1.6.0` and `test: ^1.33.0` are dev dependencies. Crucially, the `dependency_overrides` block in `pubspec.yaml` contains **only** the fleet-wide `xml: 7.1.0` pin and **no** local path override for `zuraffa`.

Sources: [pubspec.yaml](pubspec.yaml#L8-L24)

The diagram below illustrates how `dart pub get` resolves packages across local development, local CI emulation, and remote GitHub Actions workflows:

```mermaid
flowchart TD
    P["pubspec.yaml<br/>zuraffa: ^7.6.1<br/>dependency_overrides: xml: 7.1.0"] --> R{"Resolution Context"}
    R -->|"Default (Local / CI)"| H["Hosted pub.dev Cache<br/>(.dart_tool/package_config.json)"]
    R -->|"Sibling Core Development"| O["pubspec_overrides.yaml<br/>or temporary path: ../zuraffa"]
    O --> S["Local Sibling Checkout<br/>../zuraffa"]
    R -->|"GitHub Actions CI"| C["Checkout arrrrny/zuraffa<br/>into ./zuraffa-core"]
    C --> SED["sed re-points ../zuraffa -> zuraffa-core<br/>(if override stanza exists)"]
    H --> L["pubspec.lock + .dart_tool/package_config.json"]
    S --> L
    SED --> L
```

Sources: [.github/workflows/ci.yml](.github/workflows/ci.yml#L11-L30), [.dart_tool/package_config.json](.dart_tool/package_config.json#L1-L10), [PUBLISH.md](PUBLISH.md#L5-L19)

| Mechanism | Location | Committed to Git? | Purpose in `zuraffa_observability` |
|---|---|---|---|
| **Hosted constraint** | `pubspec.yaml` (`zuraffa: ^7.6.1`) | Yes | Standard resolution from `pub.dev`; used by default and at publish time |
| **Fleet transitive override** | `pubspec.yaml` (`xml: 7.1.0`) | Yes | Forces `xml` 7.1.0 across the fleet so graphs pulling `minio` (xml 6.x) resolve cleanly |
| **Local sibling override** | `pubspec_overrides.yaml` or temporary `pubspec.yaml` edit | No (`pubspec_overrides.yaml` is gitignored) | Maps `zuraffa` to `../zuraffa` when testing unreleased core changes |
| **CI sibling checkout** | `.github/workflows/ci.yml` (`path: zuraffa-core` + `sed`) | Yes | Checks out `arrrrny/zuraffa` inside the workspace and re-points any `../zuraffa` path override |

Sources: [pubspec.yaml](pubspec.yaml#L11-L23), [.github/workflows/ci.yml](.github/workflows/ci.yml#L15-L22), [README.md](README.md#L166-L180)

## Why `pubspec.yaml` Never Commits a `zuraffa` Path Override
In the initial standalone release (`0.1.0`, split from the `zuraffa` monorepo under issue `#1690` §4), `pubspec.yaml` temporarily carried a development override pointing `zuraffa` to `../zuraffa`. That design forced maintainers to manually strip the path override before running `dart pub publish` and restore it immediately afterward. If a developer forgot to strip the override, `dart pub publish` failed or published an unusable package; if they forgot to restore it, a fresh clone without a sibling checkout failed at `dart pub get`. By release `0.1.1` and across the `7.x` fleet mono-version policy, all local-sibling path overrides were permanently removed from `pubspec.yaml` so that a fresh clone resolves `zuraffa` directly from `pub.dev` with zero manual toggling.

Sources: [CHANGELOG.md](CHANGELOG.md#L91-L108), [PUBLISH.md](PUBLISH.md#L5-L10)

`PUBLISH.md` codifies this as a strict release invariant: the `dependency_overrides` block that used to point `zuraffa` at `../zuraffa` has been removed for good, meaning there is nothing to delete before `dart pub publish --dry-run` and nothing to restore afterward. Notice also that even though `README.md` mentions the historical sibling checkout requirement, the actual committed `pubspec.yaml` relies on the hosted `zuraffa: ^7.6.1` constraint, which resolves cleanly in `.dart_tool/package_config.json` and `pubspec.lock`.

Sources: [PUBLISH.md](PUBLISH.md#L5-L19), [README.md](README.md#L166-L181), [pubspec.lock](pubspec.lock#L660-L667)

## The Fleet-Wide `xml: 7.1.0` Override
While path overrides for `zuraffa` are forbidden in published packages, `pubspec.yaml` does maintain one permanent entry under `dependency_overrides`: `xml: 7.1.0`. This override exists because of a fleet-wide transitive dependency policy: some packages in the broader graph still transitively reference the abandoned `minio` package, which pins `xml` to the older `6.x` series. Pinning `xml: 7.1.0` in `dependency_overrides` forces Pub's version solver to unify on `xml 7.1.0` across the entire dependency tree. In `pubspec.lock`, this is recorded explicitly with `dependency: "direct overridden"` at version `7.1.0`, and in `.dart_tool/package_config.json`, `xml` points to `xml-7.1.0` in the Pub cache.

Sources: [pubspec.yaml](pubspec.yaml#L20-L23), [pubspec.lock](pubspec.lock#L628-L635), [.dart_tool/package_config.json](.dart_tool/package_config.json#L472-L477), [CHANGELOG.md](CHANGELOG.md#L80-L89)

## Setting Up a Sibling Core Checkout at `../zuraffa`
When you are modifying the `zuraffa` core package and need `zuraffa_observability` to compile and test against your local core working tree rather than the published `pub.dev` version, you place the two repositories side by side in the same parent directory. Because fleet rules strictly prohibit cloning into `~/Developer` for pull requests or issues (work happens in `/tmp` clones) while keeping primary sibling checkouts in `~/Developer`, the canonical layout for a persistent sibling checkout is:

```text
~/Developer/
├── zuraffa/                # core checkout (any branch)
└── zuraffa_observability/  # this repository
```

Sources: [README.md](README.md#L170-L178), [AGENTS.md](AGENTS.md#L135-L151)

Once `../zuraffa` exists on disk, you have two ways to point `zuraffa_observability` at it without violating the `PUBLISH.md` rule against committing path overrides to `pubspec.yaml`:

1. **Using `pubspec_overrides.yaml` (Recommended for Local Development)**: Create a file named `pubspec_overrides.yaml` in the root of `zuraffa_observability`. Dart's `pub get` automatically reads `pubspec_overrides.yaml` and merges its `dependency_overrides` on top of `pubspec.yaml` without modifying `pubspec.yaml` or `pubspec.lock`:
   ```yaml
   dependency_overrides:
     zuraffa:
       path: ../zuraffa
   ```
2. **Temporarily Adding the Override to `pubspec.yaml` (Never Commit)**: If a workflow or script expects the override inside `pubspec.yaml` itself, add `zuraffa` with `path: ../zuraffa` under `dependency_overrides:` in `pubspec.yaml`, run `dart pub get`, and make sure that stanza is removed before committing or releasing.

Sources: [PUBLISH.md](PUBLISH.md#L5-L10), [.github/workflows/ci.yml](.github/workflows/ci.yml#L21-L22)

## How CI and `local_ci.sh` Handle Core Checkout and Overrides
In GitHub Actions (`.github/workflows/ci.yml`), the `dart` job executes five setup and verification stages in sequence. First, it checks out `zuraffa_observability` (`actions/checkout@v4`). Second, it checks out `arrrrny/zuraffa` into a subdirectory named `zuraffa-core` inside the workspace because GitHub Actions runners reject `path: ../zuraffa` outside `$GITHUB_WORKSPACE` (fixed in commit `392aacb`). Third, it runs `sed -i 's|path: \.\./zuraffa|path: zuraffa-core|' pubspec.yaml` to rewrite any `../zuraffa` path override to `zuraffa-core`—which safely evaluates as a no-op on the current `pubspec.yaml` while still supporting branches that temporarily add a sibling path override. Finally, it installs the stable Dart SDK, runs `dart pub get`, checks formatting on `lib test`, runs `dart analyze lib test`, and executes `dart test`.

Sources: [.github/workflows/ci.yml](.github/workflows/ci.yml#L8-L40)

When you run `./scripts/local_ci.sh` on your machine, the script parses `.github/workflows/ci.yml` at runtime and emulates each step without needing GitHub Actions. For `actions/checkout` steps, `emulate_checkout` creates a temporary self-referential symlink at `zuraffa-core` (cleaned up automatically via `atexit` when the run finishes). Furthermore, if a step attempts to `git clone` a sibling repository outside the current checkout root (`clone_targets`), `local_ci.sh` detects the existing local directory and skips the clone step loudly unless you pass `--allow-outside-clone`, preventing your local `../zuraffa` working tree from being overwritten or having its `HEAD` moved.

Sources: [scripts/local_ci.sh](scripts/local_ci.sh#L93-L108), [scripts/local_ci.sh](scripts/local_ci.sh#L1263-L1274), [scripts/local_ci.sh](scripts/local_ci.sh#L1449-L1493), [scripts/local_ci.sh](scripts/local_ci.sh#L1853-L1867), [AGENTS.md](AGENTS.md#L206-L211)

## Step-by-Step Resolution Flow and Troubleshooting
Follow this sequence whenever you set up the repository or switch between testing published core versus sibling core:

```mermaid
flowchart TD
    A["Start in zuraffa_observability"] --> B{"Testing local zuraffa changes?"}
    B -->|"No (default)"| C["Run dart pub get<br/>Resolves zuraffa ^7.6.1 + xml 7.1.0 from pub.dev"]
    B -->|"Yes"| D["Clone/checkout zuraffa at ../zuraffa"]
    D --> E["Create pubspec_overrides.yaml<br/>with path: ../zuraffa"]
    E --> F["Run dart pub get<br/>Links ../zuraffa + xml 7.1.0"]
    C --> G["Run ./scripts/local_ci.sh"]
    F --> G
    G --> H{"All steps green?"}
    H -->|"Yes"| I["Ready to commit / PR"]
    H -->|"No"| J["Check troubleshooting table below"]
```

Sources: [README.md](README.md#L53-L57), [PUBLISH.md](PUBLISH.md#L12-L19), [scripts/local_ci.sh](scripts/local_ci.sh#L14-L24)

| Symptom / Error Message | Root Cause | Resolution |
|---|---|---|
| `Could not find a file named "zuraffa" in a package...` or version solve failure on `zuraffa` | `pubspec.lock` is stale relative to a mono-version bump (e.g. `^7.6.1` vs `7.6.0` in lockfile) | Run `dart pub get` (or `rm -f pubspec.lock && dart pub get`) to refresh the lockfile from `pub.dev` |
| `PathNotFoundException` / `../zuraffa` does not exist | A temporary `zuraffa: path: ../zuraffa` override is in `pubspec.yaml`, but `../zuraffa` is not checked out | Either clone `arrrrny/zuraffa` to `../zuraffa` or remove the `zuraffa` path override from `pubspec.yaml` |
| `Local sibling changes not picked up by analyzer/tests` | `zuraffa` is resolving from `.pub-cache` instead of `../zuraffa` | Add `pubspec_overrides.yaml` with `dependency_overrides: zuraffa: path: ../zuraffa` and re-run `dart pub get` |
| `local_ci.sh` skips a clone step with `would clone over an existing local checkout` | `../zuraffa` already exists on your machine, and `local_ci.sh` protects existing sibling checkouts | Normal behavior—your local `../zuraffa` is already in place; do not pass `--allow-outside-clone` unless you intentionally want to overwrite it |
| `dart pub publish --dry-run` warns about `dependency_overrides` | A local `zuraffa: path: ...` override was left inside `pubspec.yaml` | Remove the `zuraffa` path override from `pubspec.yaml`, keeping only `xml: 7.1.0` |

Sources: [PUBLISH.md](PUBLISH.md#L5-L19), [scripts/local_ci.sh](scripts/local_ci.sh#L1267-L1274), [AGENTS.md](AGENTS.md#L240-L253)

## Where to Go Next
Now that you understand how `zuraffa` core and the `xml` transitive override are resolved across your local environment and CI, continue in the **Development Environment** section of the catalog:

- [Running the Real CI Gate Locally with local_ci.sh](9-running-the-real-ci-gate-locally-with-local_ci-sh) — learn all flags and workflow emulation features of the local CI runner.
- [Releasing to pub.dev Under the Fleet Mono Version Policy](11-releasing-to-pub-dev-under-the-fleet-mono-version-policy) — see how mono-version bumps and `PUBLISH.md` rules keep all fleet packages aligned.
- [Why This Package Exists: Seam Ownership in Core Versus Companion](12-why-this-package-exists-seam-ownership-in-core-versus-companion) — understand the architectural boundary between `zuraffa` core's `TraceObserver` seam and `zuraffa_observability`.