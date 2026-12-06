# ADR 0021: The accessibility audit shows why its snapshots failed

Status: accepted

## Context

PR #20 (libarrie#14: the "Private" badge and the account-wide default for new notebooks) was opened before CI ran the test suites. Once ADR 0019 (tests in CI, libarrie#21) landed on `main`, the PR's merge with `main` failed one check, `web-tests / accessibility` (run 47696052251). Every other suite passed, and the same job passes on `main`. The owner asked on libarrie#14 for the failure to be investigated and fixed.

What is known:

- The job failed in the first step of `clients/web/scripts/a11y.sh`, where the server test suite renders the HTML snapshots that axe later checks. The script sends that run's output to `/dev/null`, so the job log ends with `Process completed with exit code 1` and does not say which test failed. Playwright and axe never ran.
- Locally, the exact merge CI tested (5718f34) passes every time: 14 snapshot runs (warm and fresh stacks, and 10 runs on 2 CPUs), and 3 full audits with 50 of 50 axe checks. It could not be rerun on CI or under x86 emulation from the build box.
- The PR also adds `docs/adr/0019-private-badge-and-new-notebook-default.md`, while `main` has since added `docs/adr/0019-tests-in-ci.md`. Merged as is, two ADRs would share one number.

So the cause of the failure is unknown, and the script hides the evidence that would show it. Guessing at a fix, for example by loosening the PR's new snapshot checks, would weaken the audit with nothing to show it helps.

## Decision

1. **Make the audit's snapshot step report its failures.** In `a11y.sh`, the snapshot run's test report (`gleam test`'s stdout, the part that went to `/dev/null`) goes to a file in the script's existing temporary directory. If the run fails, the script writes that report to stderr, under the line `a11y.sh: rendering the snapshots failed; the server test run's output follows.`, then exits 1. If it passes, the script's output is the same as today: compile progress and warnings on stderr, no test report. `migrate` stays a separate step that fails the script on its own, so the header appears only when the tests themselves failed. Nothing else in the audit changes: no check is removed or loosened, and no axe rule is disabled. `clients/web/scripts/screens.sh` has the same quiet snapshot step, and it is left as is on purpose: it is a developer tool that CI does not run.
2. **Bring PR #20 up to date with `main` by merging, not rebasing.** The branch gets a merge commit from `main`, and PR #20 is updated in place without a force push.
3. **Renumber the PR's ADR to 0020.** `main` took 0019 first. The badge ADR becomes `docs/adr/0020-private-badge-and-new-notebook-default.md`. Every reference that means it, including those where "ADR" and the number fall on different lines (code comments, the 0004 migration's comment, the OpenAPI descriptions, the docs, ADR 0017's cross-links, and comments in the iOS and Android code) says ADR 0020. References to tests in CI (the workflows, `server/README.md`) keep ADR 0019.
4. **CI decides the rest.** After the push, if `web-tests / accessibility` passes, the earlier failure was intermittent and the PR is green. If it fails, the log now names the failing test and assertion, and that root cause is fixed on the same branch before the PR is called done.

## Alternatives

- **Guess and change the snapshot checks or the badge markup.** Rejected: nothing reproduces, and the PR's checks match the rendered markup on every local run. Loosening them weakens the audit's guarantee that the badge and the default form are covered.
- **Rerun the failed job.** It would show whether the failure is intermittent, but it fixes nothing: a later failure would be just as opaque, and the ADR clash would stay. (The build box cannot rerun jobs. A person still can.)
- **Drop `>/dev/null` and always print the test output.** Simpler, but it adds about 1,000 lines to every passing audit log, which the script was written to avoid.
- **Upload the output as a workflow artifact.** It needs a workflow change and a download to read, when a few hundred log lines in the job are enough.
- **Rebase PR #20 onto `main`.** It needs a force push to an open PR and rewrites its history.
- **Keep two ADR 0019s, or use 0019a.** ADRs here are numbered one per number, and references by number would become ambiguous.

## Consequences

- Any future failure of the audit's snapshot step, on this PR or on `main`, shows its cause in the CI log. On failure, the printed output contains only synthetic test data and the development stack's fixed throwaway credentials, the same kind the `browser` job's public Playwright traces already hold. No CI secrets are present in that step. The script's header says the output is printed on failure, so that no real credential is ever added to its environment: the test suite reads its settings, secrets included, from the environment, and a failed assertion can print them.
- PR #20 gains a merge commit, so its history is not linear. That is the cost of not force-pushing.
- The badge ADR's number changes from 0019 to 0020 before it merges, so no merged reference breaks.
- If CI passes, the original cause stays unknown. A recurrence will be readable rather than silent, and the follow-up is to fix whatever it names.
