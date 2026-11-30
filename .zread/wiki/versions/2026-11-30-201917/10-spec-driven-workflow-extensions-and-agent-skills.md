This page documents the architectural infrastructure that transforms natural language feature descriptions into production code through a structured, constitution-governed pipeline. The system combines **Spec Kit** (the core workflow engine), **Kimi Skills** (agent-executable command definitions), and **Extensions** (modular capability injectors) into a cohesive development environment where every artifact is traceable, every gate is enforceable, and every transformation is auditable.

## System Architecture Overview

The Spec-Driven Development (SDD) infrastructure operates as a four-layer architecture where each layer has distinct responsibilities and clear dependency directions. The **Integration Layer** (Kimi) provides the agent runtime that executes commands. The **Workflow Layer** orchestrates multi-step sequences with review gates. The **Extension Layer** injects cross-cutting capabilities through hooks. The **Skill Layer** defines atomic, agent-executable command behaviors.

```mermaid
graph TB
    subgraph "Integration Layer"
        KIMI[Kimi Agent Runtime]
        MANIFEST[kimi.manifest.json]
    end
    
    subgraph "Workflow Layer"
        WF[workflow.yml<br/>Full SDD Cycle]
        REG[workflow-registry.json]
    end
    
    subgraph "Extension Layer"
        EXT[extensions.yml<br/>Hook Registry]
        GIT[git Extension]
        TDD[tdd Extension]
        GYM[gym Extension]
        BUG[bug Extension]
    end
    
    subgraph "Skill Layer"
        SKILLS[42 Agent Skills<br/>.kimi-code/skills/]
        SPEC[speckit-specify]
        PLAN[speckit-plan]
        TASKS[speckit-tasks]
        IMPL[speckit-implement]
    end
    
    subgraph "Foundation"
        CONST[constitution.md<br/>Governance]
        TEMPLATES[templates/<br/>Artifact Templates]
        SCRIPTS[scripts/bash/<br/>Prerequisites & Setup]
    end
    
    KIMI --> MANIFEST
    KIMI --> SKILLS
    WF --> REG
    WF --> KIMI
    EXT --> GIT
    EXT --> TDD
    EXT --> GYM
    EXT --> BUG
    SKILLS --> SPEC
    SKILLS --> PLAN
    SKILLS --> TASKS
    SKILLS --> IMPL
    SPEC --> CONST
    PLAN --> CONST
    TASKS --> CONST
    IMPL --> CONST
    SPEC --> TEMPLATES
    PLAN --> TEMPLATES
    TASKS --> TEMPLATES
    SKILLS --> SCRIPTS
```

Sources: [.specify/integration.json](.specify/integration.json#L1-L16), [.specify/workflows/speckit/workflow.yml](.specify/workflows/speckit/workflow.yml#L1-L78), [.specify/extensions.yml](.specify/extensions.yml#L1-L211)

## The Integration Layer: Kimi as Agent Runtime

The integration layer binds the SDD infrastructure to a specific AI agent runtime. This project uses **Kimi** (version 0.12.8), configured through `.specify/integration.json` with the script interpreter set to `sh` and command invocation using hyphen-separated skill names (e.g., `speckit-specify` rather than `speckit.specify`). The integration manifest at `.specify/integrations/kimi.manifest.json` maintains SHA256 checksums for every installed skill file, enabling drift detection and integrity verification.

The **initialization contract** in `.specify/init-options.json` captures the foundational decisions: AI runtime selection (`kimi`), skill generation flag (`ai_skills: true`), feature numbering strategy (`sequential`), and the target spec-kit version (`0.12.8`). These options are immutable after initialization and determine how all downstream commands resolve paths, generate identifiers, and invoke extensions.

Sources: [.specify/integration.json](.specify/integration.json#L1-L16), [.specify/init-options.json](.specify/init-options.json#L1-L9), [.specify/integrations/kimi.manifest.json](.specify/integrations/kimi.manifest.json#L1-L18)

## The Workflow Layer: Orchestration with Gates

The workflow layer defines multi-step sequences that coordinate multiple skills with human review gates. The canonical workflow is the **Full SDD Cycle** (`speckit`), which executes the sequence: `specify → review-spec → plan → review-plan → tasks → implement`. Each review gate presents approve/reject options, and rejection aborts the workflow immediately.

The workflow definition at `.specify/workflows/speckit/workflow.yml` declares version requirements (`speckit_version: ">=0.8.5"`), input parameters with defaults (`integration: "auto"` resolves to the project's initialized integration), and step definitions where each step either invokes a command or presents a gate. The registry at `.specify/workflows/workflow-registry.json` tracks installed workflows with timestamps and source attribution (`bundled` vs custom).

**Critical design property**: Workflows are integration-agnostic. The `requires.integrations.any` list (claude, copilot, gemini, opencode) is advisory—the workflow runs against any integration that provides the four core commands (`specify`, `plan`, `tasks`, `implement`), including Kimi.

Sources: [.specify/workflows/speckit/workflow.yml](.specify/workflows/speckit/workflow.yml#L1-L78), [.specify/workflows/workflow-registry.json](.specify/workflows/workflow-registry.json#L1-L13)

## The Extension Layer: Modular Capability Injection

Extensions are the mechanism for injecting cross-cutting concerns into the SDD pipeline without modifying core skills. Each extension is a self-contained directory under `.specify/extensions/` with a manifest (`extension.yml`), command definitions (`commands/*.md`), optional configuration templates, and optional scripts. The **extension registry** at `.specify/extensions/.registry` tracks all installed extensions with version, source, manifest hash, enabled state, and registered commands per integration.

### Extension Taxonomy

| Extension | Version | Commands | Primary Purpose | Hook Points |
|-----------|---------|----------|-----------------|-------------|
| **git** | 1.0.0 | 5 | Branch creation, validation, auto-commit | All phases (before/after) |
| **tdd** | 1.1.2 | 4 | Red-green-refactor loop enforcement | after_tasks, before_implement, after_implement |
| **gym** | 1.0.0 | 5 | Operator training and gate control | before_implement (optional) |
| **bug** | 1.1.0 | 6 | Bug triage, fix, and validation | None (standalone workflow) |
| **chore** | 1.0.0 | 5 | Maintenance task management | None (standalone workflow) |
| **gh-triage** | 1.2.0 | 2 | GitHub issue classification and routing | None (delegates to bug/chore/feature) |
| **spec-stats** | 1.2.0 | 5 | Portfolio dashboard and metrics | None (reporting only) |

Sources: [.specify/extensions/.registry](.specify/extensions/.registry#L1-L128), [.specify/extensions/git/extension.yml](.specify/extensions/git/extension.yml#L1-L143), [.specify/extensions/tdd/extension.yml](.specify/extensions/tdd/extension.yml#L1-L69)

### The Hook System

The hook system in `.specify/extensions.yml` is the coordination layer that determines when extension commands execute relative to core skills. The configuration declares **hook points** (e.g., `before_specify`, `after_plan`, `before_implement`) and associates each with one or more extension commands. Each hook entry specifies:

- **extension**: Which extension provides the command
- **command**: The command identifier (e.g., `speckit.git.commit`)
- **enabled**: Toggle for conditional execution
- **optional**: If `true`, the agent prompts the user; if `false`, execution is mandatory and blocking
- **priority**: Execution order when multiple hooks target the same point
- **prompt**: User-facing question for optional hooks
- **description**: Explanation of what the hook does
- **condition**: Reserved for future conditional logic (currently unused)

**Example: The TDD before_implement Hook**

The TDD extension registers a mandatory `before_implement` hook that executes `speckit.tdd.run` before `/speckit.implement` is allowed to proceed. This is marked `optional: false` because the entire purpose is to prevent the implementation command from writing a feature in one pass without test-first discipline. The hook description explicitly states: "Run the loop over every behavior on the feature's tdd/test-list.md, one failing test at a time with the red recorded, ticking the tasks each behavior completes so /speckit.implement then covers only the work that is not a behavior change."

Sources: [.specify/extensions.yml](.specify/extensions.yml#L1-L211), [.specify/extensions/tdd/extension.yml](.specify/extensions/tdd/extension.yml#L35-L54)

## The Skill Layer: Agent-Executable Commands

Skills are the atomic units of work in the SDD system. Each skill is a directory under `.kimi-code/skills/` containing a `SKILL.md` file with YAML frontmatter (name, description, compatibility, metadata) and a markdown body that defines the skill's execution contract. The project has **42 installed skills**, all generated from the same source templates but customized for the Kimi integration.

### Core Skill Sequence

The four foundational skills form the **Minimum Viable SDD Cycle**:

| Skill | Input | Output | Prerequisites Script | Key Behavior |
|-------|-------|--------|---------------------|--------------|
| `speckit-specify` | Natural language description | `specs/NNN-name/spec.md` + checklist | `create-new-feature.sh` | Generates spec from template, validates quality, creates requirements checklist |
| `speckit-plan` | spec.md | `plan.md`, `research.md`, `data-model.md`, `contracts/`, `quickstart.md` | `setup-plan.sh` | Executes Phase 0 (research) and Phase 1 (design), runs Constitution Check |
| `speckit-tasks` | spec.md + plan.md + design artifacts | `tasks.md` | `setup-tasks.sh` | Generates dependency-ordered task list organized by user story |
| `speckit-implement` | tasks.md + all design artifacts | Working code + git commits | `check-prerequisites.sh` | Executes tasks phase-by-phase, respects [P] parallel markers, marks [X] completion |

Sources: [.kimi-code/skills/speckit-specify/SKILL.md](.kimi-code/skills/speckit-specify/SKILL.md#L1-L346), [.kimi-code/skills/speckit-plan/SKILL.md](.kimi-code/skills/speckit-plan/SKILL.md#L1-L168), [.kimi-code/skills/speckit-tasks/SKILL.md](.kimi-code/skills/speckit-tasks/SKILL.md#L1-L215), [.kimi-code/skills/speckit-implement/SKILL.md](.kimi-code/skills/speckit-implement/SKILL.md#L1-L224)

### Skill Anatomy: The Hook Protocol

Every core skill follows an identical **hook execution protocol** with three phases:

1. **Pre-Execution Checks**: Read `.specify/extensions.yml`, filter hooks by `enabled` state, transform command names (dots → hyphens), emit hook blocks based on `optional` flag, execute mandatory hooks and wait for completion
2. **Main Execution**: Run the skill's primary workflow (e.g., generate spec, create plan, produce tasks)
3. **Mandatory Post-Execution Hooks**: Repeat the hook protocol for `after_<skillname>` hooks before reporting completion

The hook protocol is **self-contained within each skill**—there is no external hook executor. The agent reads the YAML, interprets the configuration, and executes hooks inline. This design keeps skills portable across integrations while maintaining consistent behavior.

**Hook Name Transformation**: Commands in `.specify/extensions.yml` use dot notation (`speckit.git.commit`), but Kimi skills use hyphens (`speckit-git-commit`). The skill instructions explicitly state: "When constructing slash commands from hook command names, replace dots (`.`) with hyphens (`-`)."

Sources: [.kimi-code/skills/speckit-specify/SKILL.md](.kimi-code/skills/speckit-specify/SKILL.md#L19-L53), [.kimi-code/skills/speckit-plan/SKILL.md](.kimi-code/skills/speckit-plan/SKILL.md#L19-L53)

## The Foundation Layer: Governance and Templates

### The Constitution: Non-Negotiable Governance

The project constitution at `.specify/memory/constitution.md` is the **supreme governance document** that supersedes all other practices. Currently in template form with placeholders (`[PRINCIPLE_1_NAME]`, `[PROJECT_NAME]`), it defines:

- **Core Principles** (typically 3-7): Declarative, testable rules that all work must satisfy
- **Additional Constraints**: Technology stack, compliance, performance standards
- **Development Workflow**: Review process, quality gates, approval procedures
- **Governance**: Amendment procedure, versioning policy (semver), compliance review

The constitution is **enforced at multiple points**:
- `speckit-plan` runs a Constitution Check gate before Phase 0 and re-checks after Phase 1
- `speckit-analyze` treats constitution violations as CRITICAL severity findings
- `speckit-converge` produces remediation tasks for code that violates MUST principles
- `speckit-constitution` skill itself ensures template propagation to all dependent files

Sources: [.specify/memory/constitution.md](.specify/memory/constitution.md#L1-L51), [.kimi-code/skills/speckit-constitution/SKILL.md](.kimi-code/skills/speckit-constitution/SKILL.md#L1-L157)

### Templates: Artifact Scaffolding

Templates in `.specify/templates/` provide the structural foundation for all generated artifacts. Each template uses placeholder tokens that skills replace with concrete content:

| Template | Used By | Key Sections | Validation Rules |
|----------|---------|--------------|------------------|
| `spec-template.md` | speckit-specify | User Scenarios (prioritized P1/P2/P3), Requirements (FR-###), Success Criteria (SC-###), Key Entities, Assumptions | Max 3 [NEEDS CLARIFICATION] markers, all requirements testable |
| `plan-template.md` | speckit-plan | Technical Context, Constitution Check, Project Structure, Complexity Tracking | Gates must pass or violations justified |
| `tasks-template.md` | speckit-tasks | Phases (Setup, Foundational, User Stories, Polish), Task format `[ID] [P?] [Story?] Description` | Every task has checkbox, ID, file path |
| `checklist-template.md` | speckit-checklist | Quality dimensions (Completeness, Clarity, Consistency, Coverage) | Items test requirements, not implementation |
| `constitution-template.md` | speckit-constitution | Core Principles, Governance, Version | Semantic versioning, ISO dates |

Sources: [.specify/templates/spec-template.md](.specify/templates/spec-template.md#L1-L132), [.specify/templates/plan-template.md](.specify/templates/plan-template.md#L1-L114), [.specify/templates/tasks-template.md](.specify/templates/tasks-template.md#L1-L253)

### Scripts: Prerequisite Validation

The bash scripts in `.specify/scripts/bash/` provide the **filesystem and git context** that skills need:

- **`common.sh`**: Shared utilities for path resolution, JSON output, error handling
- **`create-new-feature.sh`**: Creates feature directory, resolves numbering (sequential/timestamp), outputs JSON with paths
- **`setup-plan.sh`**: Validates spec.md exists, copies plan template, outputs JSON with FEATURE_SPEC, IMPL_PLAN, SPECS_DIR, BRANCH
- **`setup-tasks.sh`**: Validates plan.md exists, copies tasks template, outputs JSON with FEATURE_DIR, TASKS_TEMPLATE, AVAILABLE_DOCS
- **`check-prerequisites.sh`**: General-purpose validator with flags (`--json`, `--require-tasks`, `--include-tasks`, `--paths-only`)

All scripts output **JSON to stdout** for deterministic parsing by agents. This allows skills to remain shell-agnostic—they parse JSON and proceed with the execution workflow.

Sources: [.specify/scripts/bash/](.specify/scripts/bash/), [.kimi-code/skills/speckit-plan/SKILL.md](.kimi-code/skills/speckit-plan/SKILL.md#L57-L59)

## Extension Deep Dive: The Git Extension

The **git extension** (v1.0.0) is the most pervasive, registering hooks at every phase transition. It provides five commands:

1. **`speckit.git.initialize`**: Creates git repo with initial commit (before_constitution, mandatory)
2. **`speckit.git.feature`**: Creates feature branch with sequential/timestamp numbering (before_specify, mandatory)
3. **`speckit.git.commit`**: Auto-commits changes (before/after all other phases, optional)
4. **`speckit.git.validate`**: Validates branch naming conventions (standalone)
5. **`speckit.git.remote`**: Detects GitHub remote URL (standalone)

The extension's config defaults specify `branch_numbering: sequential`, empty `branch_template` and `branch_prefix`, and init commit message `"[Spec Kit] Initial commit"`. The `.specify/extensions.yml` overrides these with actual hook registrations—17 total hook entries covering all before/after combinations.

Sources: [.specify/extensions/git/extension.yml](.specify/extensions/git/extension.yml#L1-L143), [.specify/extensions.yml](.specify/extensions.yml#L76-L211)

## Extension Deep Dive: The TDD Extension

The **tdd extension** (v1.1.2) enforces test-driven development through four commands and three strategic hooks:

**Commands**:
- `speckit.tdd.setup`: Detects test stack, writes `.specify/memory/tdd-profile.md` with verified commands
- `speckit.tdd.plan`: Derives `specs/<feature>/tdd/test-list.md` from spec+plan, makes test tasks mandatory
- `speckit.tdd.run`: Executes red-green-refactor loop one behavior at a time, records evidence in `cycle-log.md`
- `speckit.tdd.verify`: Audits TDD discipline, writes `verification.md` with mutation results

**Hook Strategy**:
- `after_tasks` (optional): Offers to generate test list and reorder tasks
- `before_implement` (**mandatory**): Blocks implementation until all behaviors have failing tests
- `after_implement` (optional): Offers to audit TDD discipline

The extension requires `speckit_version: ">=0.11.9"` because earlier versions only printed hook directives without actually invoking them. The before_implement hook is intentionally non-optional—the comment states: "spec-kit only waits for a hook whose optional flag is false; an optional pre-hook prints its offer and /speckit.implement writes the whole feature in the same run, which is the exact failure this hook exists to prevent."

Sources: [.specify/extensions/tdd/extension.yml](.specify/extensions/tdd/extension.yml#L1-L69), [.specify/extensions.yml](.specify/extensions.yml#L21-L75)

## Skill Deep Dive: speckit-clarify

The **speckit-clarify** skill (286 lines) is the most sophisticated quality gate, designed to run between `specify` and `plan`. Its purpose is to **detect and reduce ambiguity** through a structured taxonomy and interactive questioning.

**The Clarification Taxonomy** (12 categories):
1. Functional Scope & Behavior (user goals, out-of-scope, personas)
2. Domain & Data Model (entities, identity, lifecycle, scale)
3. Interaction & UX Flow (journeys, error states, accessibility)
4. Non-Functional Quality Attributes (performance, scalability, reliability, observability, security, compliance)
5. Integration & External Dependencies (APIs, formats, protocols)
6. Edge Cases & Failure Handling (negative scenarios, rate limiting, conflicts)
7. Constraints & Tradeoffs (technical constraints, rejected alternatives)
8. Terminology & Consistency (glossary, synonyms)
9. Completion Signals (acceptance testability, DoD indicators)
10. Misc / Placeholders (TODOs, ambiguous adjectives)

**The Questioning Protocol**:
- Maximum 5 questions per session
- Each question must be answerable with ≤5 words OR multiple-choice (2-5 options)
- Questions prioritized by `(Impact × Uncertainty)` heuristic
- **One question at a time**, with recommended answer presented first
- After each answer, immediately integrate into spec and save to disk
- Stop when: all critical ambiguities resolved, user signals completion, or 5 questions reached

**Integration Mechanism**: The skill maintains an in-memory representation of the spec, appends clarifications to a `## Clarifications` section with session date subheadings, and applies each answer to the appropriate spec section (Functional Requirements, User Stories, Data Model, Success Criteria, Edge Cases, Terminology). Every write is atomic to minimize context loss risk.

Sources: [.kimi-code/skills/speckit-clarify/SKILL.md](.kimi-code/skills/speckit-clarify/SKILL.md#L1-L286)

## Skill Deep Dive: speckit-analyze

The **speckit-analyze** skill (260 lines) is a **read-only cross-artifact consistency checker** that runs after `tasks` and before `implement`. It performs six detection passes:

**A. Duplication Detection**: Identifies near-duplicate requirements, marks lower-quality phrasing
**B. Ambiguity Detection**: Flags vague adjectives (fast, scalable, secure) lacking measurable criteria
**C. Underspecification**: Finds requirements with verbs but missing objects, tasks referencing undefined components
**D. Constitution Alignment**: Detects conflicts with MUST principles, missing mandated sections
**E. Coverage Gaps**: Maps requirements to tasks, identifies zero-coverage requirements
**F. Inconsistency**: Finds terminology drift, data entity mismatches, task ordering contradictions

**Severity Assignment**:
- **CRITICAL**: Violates constitution MUST, missing core artifact, zero-coverage requirement blocking baseline
- **HIGH**: Duplicate/conflicting requirement, ambiguous security/performance, untestable acceptance
- **MEDIUM**: Terminology drift, missing non-functional task coverage, underspecified edge case
- **LOW**: Style improvements, minor redundancy

**Output Format**: Markdown report with findings table (ID, Category, Severity, Location, Summary, Recommendation), coverage summary table, constitution alignment issues, unmapped tasks, and metrics (total requirements, total tasks, coverage %, ambiguity/duplication/critical counts).

The skill is **strictly read-only**—it never modifies files. It provides an optional remediation plan that the user must explicitly approve before any manual follow-up editing commands are invoked.

Sources: [.kimi-code/skills/speckit-analyze/SKILL.md](.kimi-code/skills/speckit-analyze/SKILL.md#L1-L260)

## Skill Deep Dive: speckit-converge

The **speckit-converge** skill (278 lines) is the **gap closure mechanism** that runs after `implement` to assess what remains unbuilt. It operates on an **append-only** principle—its only write is appending a `## Phase N: Convergence` section to `tasks.md`.

**The Convergence Algorithm**:
1. Build intent inventory from spec (FR-###, SC-###, user stories), plan (architecture, data model, phases), tasks (existing task IDs)
2. Map intent to code scope using file paths from plan/tasks + keyword search
3. Classify each gap by type:
   - **`missing`**: Required work absent from code
   - **`partial`**: Work exists but incomplete
   - **`contradicts`**: Code conflicts with intent or constitution MUST
   - **`unrequested`**: Code exists that spec/plan/tasks didn't call for
4. Assign severity (CRITICAL/HIGH/MEDIUM/LOW)
5. Present in-session findings summary (no file writes yet)
6. Append new tasks for each finding, continuing task ID sequence and phase numbering
7. If codebase satisfies everything, leave `tasks.md` byte-for-byte unchanged

**Critical Constraint**: The skill MUST NOT modify `spec.md` or `plan.md`, rewrite/renumber/reorder/delete existing tasks, or modify application code. Completing the appended tasks is the job of `/speckit.implement`.

Sources: [.kimi-code/skills/speckit-converge/SKILL.md](.kimi-code/skills/speckit-converge/SKILL.md#L1-L278)

## Extension Deep Dive: The GYM Extension

The **gym extension** (v1.0.0) introduces **operator training and gate control**—a novel concept that treats the human operator as a trainable agent. It provides five commands:

- `speckit.gym.init`: Scaffolds starter curriculum (warmup reps + graded exercises)
- `speckit.gym.run`: Full training session (warmup → exercises → gate decision)
- `speckit.gym.warmup`: Warmup only (skip graded exercises)
- `speckit.gym.gate`: Query current gate state (open/closed)
- `speckit.gym.drop`: Record a "drop card" from a mis-fire

The extension requires `node` (not optional) and stores curriculum under `gym/` and `exercises/` by default. The `before_implement` hook (optional) can block implementation until the operator clears the GYM gate. Configuration includes `exercise_timeout_sec: 60`, `warmup_only: false`, and `drop_stores: [local, ledger]`.

This extension is **experimental and optional**—it's installed but the hook is marked optional, meaning the agent will prompt the user rather than automatically enforcing the gate.

Sources: [.specify/extensions/gym/extension.yml](.specify/extensions/gym/extension.yml#L1-L64)

## Workflow Execution Example: Full SDD Cycle with Hooks

To illustrate the complete system in action, consider executing the `speckit` workflow with the input `"Add user authentication with OAuth2"`:

**Step 1: speckit.specify**
- Pre-hook: `speckit.git.feature` (mandatory) → creates branch `001-user-auth`
- Main: Generates `specs/001-user-auth/spec.md` from template, creates `checklists/requirements.md`
- Post-hook: `speckit.git.commit` (optional) → commits spec

**Step 2: review-spec gate**
- User reviews spec, approves or rejects

**Step 3: speckit.plan**
- Pre-hook: `speckit.git.commit` (optional) → commits any outstanding changes
- Main: Runs `setup-plan.sh`, generates `plan.md`, `research.md`, `data-model.md`, `contracts/`, `quickstart.md`
- Constitution Check: Validates against `.specify/memory/constitution.md`
- Post-hook: `speckit.git.commit` (optional) → commits plan

**Step 4: review-plan gate**
- User reviews plan, approves or rejects

**Step 5: speckit.tasks**
- Pre-hook: `speckit.git.commit` (optional)
- Main: Runs `setup-tasks.sh`, generates `tasks.md` organized by user story
- Post-hook: `speckit.tdd.plan` (optional) → generates `tdd/test-list.md`, reorders tasks
- Post-hook: `speckit.git.commit` (optional)

**Step 6: speckit.implement**
- Pre-hook: `speckit.gym.gate` (optional) → prompts "Require an open GYM gate?"
- Pre-hook: `speckit.tdd.run` (**mandatory**) → executes red-green-refactor loop, blocks until complete
- Pre-hook: `speckit.git.commit` (optional)
- Main: Executes tasks phase-by-phase, marks [X] completion
- Post-hook: `speckit.tdd.verify` (optional) → writes `tdd/verification.md`
- Post-hook: `speckit.git.commit` (optional)

Sources: [.specify/workflows/speckit/workflow.yml](.specify/workflows/speckit/workflow.yml#L42-L78), [.specify/extensions.yml](.specify/extensions.yml#L1-L211)

## Design Principles and Architectural Insights

**1. Separation of Concerns**: The four-layer architecture cleanly separates integration (agent runtime), workflow (orchestration), extensions (cross-cutting concerns), and skills (atomic work). This allows swapping Kimi for Claude without modifying workflows, or adding a new extension without touching core skills.

**2. Declarative Hook Configuration**: Extensions declare their hook points in `extension.yml`, and `.specify/extensions.yml` aggregates them into a single registry. Skills read this registry at runtime and execute hooks inline. This avoids a centralized hook executor and keeps skills self-contained.

**3. Constitution as Invariant**: The constitution is not just documentation—it's an **enforced invariant** checked at plan time (Constitution Check gate), analyze time (CRITICAL findings), and converge time (remediation tasks). This ensures governance is not optional.

**4. Progressive Disclosure**: Skills load only the minimal context needed. `speckit-analyze` uses "progressive disclosure" to load spec/plan/tasks sections on-demand rather than dumping full files. This keeps agent context windows efficient.

**5. Append-Only Convergence**: The `speckit-converge` skill's append-only constraint ensures that gap closure never destroys existing work. It can only add tasks, never rewrite or delete. This makes the operation safe and auditable.

**6. Test-First Enforcement**: The TDD extension's mandatory `before_implement` hook is the enforcement mechanism for test-driven development. By making it non-optional, the system prevents the "write everything at once" anti-pattern.

**7. Human-in-the-Loop Gates**: The workflow layer's review gates (`review-spec`, `review-plan`) ensure human approval at critical decision points. The `on_reject: abort` behavior means rejection halts the workflow immediately.

**8. Multi-Integration Abstraction**: The `integration: "{{ inputs.integration }}"` parameter with `default: "auto"` allows workflows to run against any integration that provides the core commands. The `requires.integrations.any` list is advisory, not restrictive.

## Next Steps

To deepen your understanding of the SDD infrastructure:

- **[Running the Real CI Gate Locally with local_ci.sh](9-running-the-real-ci-gate-locally-with-local_ci-sh)**: Learn how the CI pipeline validates the observability package
- **[Sibling Core Checkout and Dependency Override Resolution](8-sibling-core-checkout-and-dependency-override-resolution)**: Understand the local development setup that precedes SDD
- **[Releasing to pub.dev Under the Fleet Mono Version Policy](11-releasing-to-pub-dev-under-the-fleet-mono-version-policy)**: Discover how SDD artifacts flow into the release process

For hands-on exploration, examine the extension manifests in `.specify/extensions/*/extension.yml` to see how commands and hooks are declared, or read the skill definitions in `.kimi-code/skills/*/SKILL.md` to understand the execution contracts in detail.