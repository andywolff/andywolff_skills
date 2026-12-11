---
name: author-flutter-rfc
description: >-
  Structured workflow for drafting, refining, diagramming, and cold-read
  verifying Flutter RFCs and RFC-shaped pull request descriptions in flutter/*
  repositories. Use when asked to write an RFC-shaped PR description, structure
  a design doc for a complex engine or framework change, add Mermaid lifecycle
  diagrams, or refine an existing RFC draft. Don't use for routine single-file
  PR descriptions (use author-flutter-pr) or reviewing someone else's PR (use
  review-flutter-pr).
---

# Author Flutter RFC

Use this skill when writing an RFC-shaped PR description in `flutter/*` repositories or collaboratively refining a human-authored RFC draft for `flutter/rfc`.

## 1. CLA and Authorship Boundary

Respect Flutter's CLA and `CONTRIBUTING.ai.md` policy:

- **Standalone `flutter/rfc` submissions:** Follow `flutter/rfc`'s `create-rfc` skill. The human contributor must author the proposal's substance and make every editorial decision. Assist by scaffolding, reviewing drafts as a colleague, tightening prose, fixing Mermaid or Markdown syntax, and fact-checking claims against the codebase.
- **RFC-shaped PR descriptions:** When a PR touches temporal coupling, threading, object lifetimes, or shutdown ordering, structure the PR description as a lightweight RFC directly alongside the code diff so reviewers have the design rationale and alternatives in one place.

## 2. Section Structure (`000.0003-rfc-template.md`)

Follow the official Flutter RFC template sections:

1. **Overview:** Two to three crisp sentences stating the symptom, impact, and high-level fix.
2. **Goals and Non-goals:**
   - Separate goals from the chosen implementation. Write the primary goal in prose anchored to the linked issue and desired outcome, with optional bullets for secondary goals.
   - Phrase `Non-goals` as a bulleted list in the negative (`Do not ...`), with a brief rationale for non-obvious exclusions.
3. **Background:** Explain the supported user or platform behavior, the pre-existing retention or failure chain, and any prior prerequisite PRs. Include baseline reproduction metrics here to ground the problem statement.
4. **Technical details:** Break into focused subsections covering the mechanism, locking invariants, and teardown or cross-thread synchronization.
   - For RFC-shaped PR descriptions, omit redundant pseudocode or C++ sketches when the live diff is right next to the description; point concisely to the exact files and symbols instead.
   - Relax strict symbol-free conceptual openings slightly when naming one or two core classes clarifies what is pre-existing versus newly introduced.
5. **Risks and limitations:** Explicitly quantify overhead with order-of-magnitude scale (for example, uncontended lock latency versus GPU allocation cost), note thread-affinity tradeoffs, and state subsystem boundaries or multi-engine interactions.
6. **Testing:** Summarize unit tests, end-to-end integration tests (including the exact assertion that fails during negative verification), and real-device verification in a table whose columns directly match the baseline metrics in `Background`.
7. **Alternatives considered:** Keep a single top-level section ordered from highest-level product and architectural options down to key implementation tradeoffs:
   - Include `Do nothing (unacceptable)` when illustrating ongoing leak or crash severity.
   - Include lower-scope options such as detect/warn or documentation-only approaches (linking any explored draft PRs) and removing support for the triggering use case.
   - Follow with key design tradeoffs (teardown timing, ownership model, synchronization choices). Avoid repeating full alternative essays inside `Technical details`.

## 3. Prose, Terminology, and Honesty

- Write in concise flowing prose paragraphs and headings (`Goals`, `Non-goals`, and `Risks and limitations` bullets are explicit exceptions). Avoid em dashes, semicolons, and parenthetical asides in prose.
- Expand non-obvious acronyms on first use (for example, `Vulkan Memory Allocator (VMA)`) and use consistent terminology throughout.
- Avoid unverified assumptions about caller behavior (such as claiming an API is "infrequent"). State the real tradeoff honestly, including which workloads are affected.
- Work in a dedicated draft artifact (such as `prfc.md`) so the user can review and comment iteratively before updating GitHub. When doing a major prose-simplification pass, offer a clean word-level or side-panel diff viewer if requested.

## 4. Mermaid Diagram Standards

- **Deterministic top-to-bottom ordering on GitHub:** Never rely on disconnected subgraphs inside a `flowchart LR` (GitHub's `dagre` layout often reverses their vertical order). Use an outer `flowchart TD`, put `direction LR` inside each subgraph, and connect stacked subgraphs with an invisible ordering link (`Cycle1 ~~~ Cycle2`, `Naive ~~~ Design`, `Before ~~~ After`).
- **Mirrored before-and-after symmetry:** Use the exact same actors and node positions in both subgraphs so the delta is immediately obvious. Highlight hazards or leaked state with `stroke:#d32f2f,stroke-width:3px` and fixes with `stroke:#2e7d32,stroke-width:3px` so contrast holds in both light and dark themes.
- **Accurate labeling:** Never label a naive-design failure mode as `"Before"` when upstream does not exhibit that behavior; label it `"Naive sweep"` or `"Naive design"`.
- **One concept per diagram:** Interleave small, single-concept diagrams directly with their paragraphs. Drop linear-sequence diagrams that merely repeat a step list without illuminating cross-thread or ownership interactions.

## 5. Adversarial Cold-Read Verification

Before updating the PR description or publishing a design doc, run an independent adversarial cold read (using `/swarm` multi-model review when the change involves lifetimes, concurrency, or shutdown ordering) directly against `git diff upstream/master...HEAD`:

- Verify every locking, thread-safety, and ownership claim in prose and diagrams directly against the code diff.
- Check for missed invariants or code bugs surfaced while explaining the protocol (for example, an unguarded method contradicting the stated locking model).
- Fix any verified code or doc discrepancies before pushing and posting replies.
