---
name: author-flutter-pr
description: >-
  Structured workflow for authoring, testing, simplifying, self-reviewing, and
  opening draft pull requests in flutter/* repositories (Flutter engine,
  Impeller, or framework integration tests). Use when implementing a bug fix,
  writing regression tests, preparing a branch for review, or opening a Flutter
  PR. Don't use for reviewing someone else's PR (use review-flutter-pr),
  running one-off CI lookups, or pure disk cleanup.
---

# Author Flutter PR

Use this skill when authoring a bug fix or feature pull request in `flutter/*` repositories.

## 1. Framing, Scope, and Worktree Setup

Before writing code on any change that touches core object lifetimes, concurrency, multi-surface state, or cross-layer interfaces, pause and confirm the simplest valid framing with the user:

- Check sibling backends and layers (such as Metal, Vulkan, OpenGL ES, or Skia vs. Impeller) to confirm which layer owns the responsibility and whether a simpler framing avoids invasive changes.
- Keep the PR cohesive and minimally scoped, especially when targeting a release cherry-pick. Split unrelated refactors into separate PRs.
- Create a dedicated sibling worktree using `git-worktree-management` and isolate engine dependencies via `flutter-engine-build`.

## 2. Implementation, Static Checks, and Validation Layers

Build engine targets through `flutter-engine-build` and run local host validation via `validate-engine-pr`.

Apply these guardrails before pushing:

- **C++, Objective-C, and GN:** Run `engine/src/flutter/bin/et format --dry-run` and `engine/src/flutter/bin/et lint` locally to catch include ordering, formatting, unnecessary copies, and use-after-move warnings before CI.
- **Android and Kotlin:** Prefer positive SDK version checks (`Build.VERSION.SDK_INT >= ...`) over inverted early returns so Android Lint's `NewApi` check statically recognizes guarded APIs.
- **Vulkan and hardware-buffer paths:** Verify both fixes and hardware repros with Vulkan Validation Layers (VVL) enabled and confirm zero validation errors before treating the change or repro as complete.
- **Post-rebase diff check:** After every rebase or merge conflict resolution, inspect the full `git diff upstream/master...HEAD` before pushing to catch duplicate symbols or conflict leftovers.
- **Reviewer suggestions and local verification:** When addressing a reviewer's concrete suggestion, implement it directly unless you verify a real compiler, linter, or behavioral flaw locally before proposing an alternative.
- **Drafting review replies:** Write replies to incoming PR comments in first-person ("I"), keep routine confirmations brief without repeating details visible in the diff, and omit commit hashes unless needed to disambiguate between multiple commits when prose would be awkward.

## 3. Test Quality, Negative Verification, and Golden Fixtures

Every new or updated test must meet three standards:

- **Negative verification:** Temporarily revert the production fix, rebuild, and confirm that every new regression test deterministically fails without the fix and passes once the fix is restored. Report the exact pre-fix failure mode (crash, assertion, or validation error).
- **Explicit assertions and readability:** Keep test setup, action, and assertions clear without adding generic `// Setup.`, `// Act.`, or `// Assert.` comments or noisy temporary snapshot locals; write comments only when explaining domain-specific intent. Assert concrete postconditions rather than relying only on "does not crash," and avoid silencing meaningful return values (such as frame presentation or command submission results) with `[[maybe_unused]]` in tests.
- **Prefer `gmock` in C++ engine tests:** Use GoogleMock (`MOCK_METHOD`, `NiceMock`) instead of hand-rolled mock subclasses when mocking existing C++ engine interfaces.
- **Impeller golden and unit test style:** Avoid adding pixel-readback unit tests unless strictly necessary, as they are brittle and hard to read. Prefer crisp golden tests using high-contrast fixtures over soft or out-of-focus images so visual diffs stand out clearly, and visually inspect before-and-after PNG outputs.

## 4. Automatic Scope, Splitting, and Simplification Audit

Before committing or opening the pull request, proactively audit the complete diff against `upstream/master` and present a brief report answering two questions:

1. Should this diff be split into more than one PR for cleaner review or cherry-picking?
2. What code, flags, defensive checks, or test boilerplate can be removed or simplified while still achieving the fix's goal and preserving invariants?

Apply any agreed simplifications, re-run formatting, linting, and targeted tests, and confirm all tests still pass.

## 5. Multi-Model Adversarial Self-Review

Before graduating a non-trivial PR from draft, run an independent adversarial review across two distinct top-tier model families at high reasoning effort when multi-model review tooling is available (or suggest running one if the diff touches lifetimes or concurrency). Follow `review-flutter-pr` when available so both reviewers receive the same comprehensive full-diff mandate rather than splitting concerns between them, and keep their reviews independent so neither anchors on the other. Ask both reviewers to perform a complete review of the net diff and tests with extra focus on:

- Object lifetimes, teardown ordering, and cross-thread data races.
- False-positive unit tests that would still pass if the fix were removed.
- Cross-backend contract mismatches across graphics backends and degenerate or boundary inputs relevant to the subsystem.

Verify every reported issue directly in source code before changing code, note where both models converged, and re-run affected tests after applying fixes.

## 6. Commit Hygiene, Draft PR Creation, and Lease Release

When the user approves committing and opening or updating the PR:

1. **Commit hygiene before vs. during review:** Before external review starts (including draft iterations), amend or squash to a single commit on the branch (unless maintaining intentionally stacked PRs) and push with `--force-with-lease` when updating an already-pushed pre-review branch. Once external review has started, add a new commit for each round of review feedback instead of amending previously reviewed commits or force-pushing so GitHub preserves inline review comments and per-round diffs. While addressing a round locally before pushing, iterate on and amend that single new unpushed commit so all responses for the round land together cleanly. Verify pre-push formatting passes cleanly and run `gh auth status` before pushing over HTTPS so expired credentials do not hang on an interactive prompt.
2. **Check base-commit age (read-only):** For `flutter/flutter` PRs, verify that the branch's base commit (`git show -s --format=%ci "$(git merge-base upstream/master HEAD)"`, or `gh api "repos/flutter/flutter/commits/$(gh pr view <PR> -R flutter/flutter --json baseRefOid -q .baseRefOid)" --jq .commit.author.date` for an open PR) is within the 7-day `@auto-submit` limit before opening, promoting from draft, or landing, so any needed merge or rebase happens before review approvals would be dismissed.
3. **Open as a draft PR without triggering full CI:** Run `gh pr create --draft` so the user can inspect the diff in GitHub UI and iterate without burning LUCI CI capacity. Never apply the `CICD` or `autosubmit` labels automatically; treat both as requiring explicit human confirmation (or manual action). When promoting a draft PR to ready (`gh pr ready`) or observing `Awaiting CICD label` queued on a ready PR, note that `flutter-dashboard[bot]` does not auto-add `CICD` on draft promotion (and `Tree_analyze` / `Mac_arm64_verify_binaries` may need a rerun if `Wait for Engine Build` timed out after 130 minutes) and ask whether to apply `CICD`.
4. **Write a self-contained public PR description:** Explain the symptom, root cause, fix, and test verification clearly for external reviewers, describing the net change anew rather than in chronological edit order. Avoid bare `#N` notation for non-issue numbers (such as "Step `#1`") so GitHub does not auto-link unrelated issues, keep private or internal-only tracking details out of the PR text, and only check PR template boxes that actually apply.
5. **Release the engine build lease** as soon as local builds and tests finish or the PR is pushed, following `flutter-engine-build`.
