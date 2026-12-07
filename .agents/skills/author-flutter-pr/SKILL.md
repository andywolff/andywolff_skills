---
name: author-flutter-pr
description: >-
  Structured workflow for authoring, testing, simplifying, self-reviewing, and
  opening draft pull requests in flutter/* repositories (especially Flutter
  engine and Impeller C++ or Android/Kotlin changes). Use when implementing a
  bug fix, writing regression tests, preparing a branch for review, or opening
  a Flutter PR. Do not use for reviewing someone else's PR (use
  review-flutter-pr), running one-off CI lookups, or pure disk cleanup.
---

# Author Flutter PR

Use this skill when authoring a bug fix or feature pull request in `flutter/*` repositories (including `flutter/flutter` engine C++ under `engine/src/flutter/`, Impeller backends, and Android/Kotlin integration tests).

## 1. Framing, Scope, and Worktree Setup

Before writing code on any change that touches core object lifetimes, concurrency, multi-surface state, or cross-layer interfaces, pause and confirm the simplest valid framing with the user:

- Check sibling backends and layers (for example, Metal vs. Vulkan vs. OpenGL ES, or Skia vs. Impeller) to confirm which layer owns the responsibility and whether a simpler framing avoids invasive changes.
- Keep the PR cohesive and minimally scoped, especially if the fix may be cherry-picked to a release branch. Split unrelated refactors into separate PRs.
- Create a dedicated sibling worktree named after the branch (`git -C flutter worktree add -b <branch> <parent>/<branch> upstream/master`). For engine worktrees, ensure `<worktree>/.gclient` exists with `"name": "."` before syncing dependencies (`engine_build.dart` bootstraps this automatically).

## 2. Implementation, Static Checks, and Validation Layers

Build engine targets through `flutter-engine-build` (`engine_build.dart`) and validate on the host platform using `validate-engine-pr`.

Apply these language and backend guardrails before pushing:

- **C++, Objective-C, and GN:** Run `engine/src/flutter/bin/et format --dry-run` and `engine/src/flutter/bin/et lint` locally to catch include ordering, formatting, unnecessary copies, and use-after-move warnings before CI.
- **Kotlin and Android:** Use positive SDK version checks (`Build.VERSION.SDK_INT >= Build.VERSION_CODES.O`) so Android Lint's `NewApi` check statically recognizes guarded APIs. Minimize helper visibility to `private`, avoid long inline lambdas or expression bodies, and check boolean conditions directly (`== false` rather than `!= false` with inverted guards).
- **Vulkan and hardware-buffer paths:** Verify both fixes and hardware repros with Vulkan Validation Layers (VVL) enabled and confirm zero validation errors before treating the change or repro as complete.
- **Post-rebase diff check:** After every rebase or merge conflict resolution, inspect the full `git diff upstream/master...HEAD` before pushing to catch duplicate symbols or conflict leftovers.

## 3. Test Quality, Negative Verification, and Golden Fixtures

Every new or updated test must meet three standards:

- **Mandatory negative verification:** Temporarily revert the production fix, rebuild, and confirm that every new regression test deterministically fails without the fix and passes once the fix is restored. Report the exact pre-fix failure mode (crash, assertion, or validation error).
- **Explicit assertions:** Keep Setup, Act, and Assert clear and self-contained. Assert concrete postconditions rather than relying only on "does not crash," and never silence meaningful return values (such as `Present()` or `Submit()`) with `[[maybe_unused]]` in tests.
- **Impeller golden and unit test style:** Avoid adding pixel-readback unit tests unless strictly necessary, as they read poorly and are brittle. Prefer crisp golden tests using high-detail fixtures (such as `boston.jpg` rather than blurry bokeh images) and visually inspect before-and-after PNG outputs.

## 4. Automatic Scope, Splitting, and Simplification Audit

Before committing or opening the pull request, proactively audit the complete diff against `upstream/master` and present a brief report answering two questions:

1. Should this diff be split into more than one PR for cleaner review or cherry-picking?
2. What code, flags, defensive checks, or test boilerplate can be removed or simplified while still achieving the fix's goal and preserving invariants?

Apply any agreed simplifications, re-run formatting, linting, and targeted tests, and confirm all tests still pass.

## 5. Multi-Model Adversarial Self-Review

Before graduating a non-trivial PR from draft, run an independent adversarial review against the net diff and tests (when working in a multi-agent review session). Focus reviewers on:

- Object lifetimes, teardown ordering, and cross-thread data races.
- False-positive unit tests that would still pass if the fix were removed.
- Cross-backend contract mismatches (Vulkan, Metal, OpenGL ES) and edge cases such as empty sizes, zero offsets, or wrap-around counters.

Fix any verified issues and re-run affected tests before moving to PR submission.

## 6. Draft Single-Commit PR Hygiene and Lease Release

When the user approves committing and opening the PR:

1. **Squash to one commit** on the branch (unless maintaining intentionally stacked PRs) and ensure pre-push formatting passes cleanly.
2. **Always open as a draft PR** (`gh pr create --draft`) so CI can run and the user can do a final pass before requesting human review.
3. **Write a self-contained public PR description:** Explain the symptom, root cause, fix, and test verification clearly for external reviewers. Do not reference private or internal-only tracking details, and only check pre-launch checklist boxes that actually apply (for example, do not check the issue-link box unless a public issue is linked).
4. **Release the engine build lease** as soon as local builds and tests finish or the PR is pushed:
   ```sh
   dart .agents/skills/flutter-engine-build/scripts/engine_build.dart \
     --release --workspace <branch> --session-id <session-id> --notify-waiters
   ```
