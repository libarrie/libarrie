# ADR 0019: Tests in CI

Status: accepted

Every platform has a test suite, but until now CI only built the release
images (ADR 0010), linted the Helm chart (ADR 0014) and ran the decoder
sandbox self-tests (ADR 0008). Every other suite ran only when a developer
ran it by hand. The owner asked for all tests on all platforms to run in CI
(libarrie#21).

## Workflows

One workflow per suite, each filtered to the paths it depends on, including
transitive ones (DESIGN.md: "CI jobs run according to changed paths and
transitive dependencies"). Each workflow runs the same script a developer
runs, unchanged:

- **`server-tests.yml`:** `server/scripts/test.sh`, which runs every Gleam
  package and `apps/api` after migrations. `packages/web` and `packages/mcp`
  have no tests of their own; `apps/api` covers them.
- **`web-tests.yml`:** two jobs, so one failure doesn't hide the other:
  - `browser`: the Playwright browser tests against the real API and
    worker;
  - `accessibility`: `clients/web/scripts/a11y.sh`, the WCAG 2.2 A/AA audit.

  Both use the runner's installed Google Chrome, the browser the Playwright
  configs ask for.
- **`android-tests.yml`:** the `core-test` stage of
  `clients/android/Dockerfile`.
- **`ios-tests.yml`:** `clients/ios/scripts/test.sh` on `macos-26`.

The exact path lists live only in the workflows; each workflow's header
comment explains its non-obvious entries. Those entries are:

- **`contracts/`:** the API fixture test (`apps/api`) and the Android and
  iOS model tests read `contracts/fixtures/api`.
- **`clients/web/static/`:** for the server suite, because the API serves
  and renders it.
- **`deploy/docker-compose.yml`:** the stack the server and web jobs run
  against.

The sandboxed decoder tiers stay in `decoder-x86_64.yml`. Building the iOS
app against the iOS SDK in Xcode is libarrie#15.

## Development stack

`deploy/docker-compose.yml` is the one definition of the development stack,
for CI and developers alike: `docker compose -f deploy/docker-compose.yml up
-d --wait --wait-timeout 120`. The server README used to carry a second copy
as `docker run` lines.

- **Fixed names:** the containers are `libarrie-pg` and `libarrie-s3`, the
  names the scripts already address. `test.sh`, `a11y.sh`, `screens.sh` and
  `tests/serve.sh` `docker exec libarrie-pg`, and `test-linux.sh` reaches
  both by name on its own network. GitHub `services:` containers can't take
  fixed names, which is why CI uses compose instead.
- **Ready means usable:** Postgres is checked over TCP. On first boot the
  image's init server listens only on the Unix socket and then restarts, so
  a socket check could pass before the final server is up. RustFS is
  checked on `/health`. `--wait` therefore returns only when the tests can
  start, and fails the step if they never can.
- **Localhost only:** the published ports bind to `127.0.0.1`, so a
  developer's stack, which uses known credentials, isn't reachable from
  their network.

## Choices

- **Triggers:** pull requests, pushes to `main`, and manual runs. `push` is
  limited to `main`, as in `release-chart.yml`, because running on every
  branch would duplicate each pull request's run.
- **Toolchains:**
  - `erlef/setup-beam` installs OTP 29 and Gleam 1.19.1, matching the
    release image.
  - Only downloaded Hex packages (`~/.cache/gleam/hex`) are cached, never
    `build/` output, so every run compiles the checked-out source.
  - The iOS job runs on Xcode 26 (Swift 6.2+) and logs `swift --version`.
    The package had only been built with recent Command Line Tools, so the
    toolchain is a deliberate choice, not a runner default.
- **Repeated work:** a server change runs the `apps/api` suite three times:
  in `server-tests`, in the accessibility audit (which renders its snapshots
  with that suite), and as a compile and migrate in the browser job. This
  is accepted so that each suite stays independent and its failures are
  attributable. Repeated setup steps are likewise plain YAML, not a
  composite action.
- **Conventions for new workflows:**
  - `persist-credentials: false` on checkout, so test code and `npm ci`
    scripts can't read the job token;
  - a `timeout-minutes` on every job;
  - a concurrency group that cancels a pull request's superseded run.

  The existing workflows don't use these yet; adding them there is a separate
  change.

## Security

- **Token and triggers:** the workflows run on `pull_request`, never
  `pull_request_target`, with `permissions: contents: read` and no secrets.
  OCR and embeddings stay on mock providers, and the committed development
  credentials only work against throwaway containers.
- **Action versions:** third-party actions are pinned to major tags, like
  every other workflow here. A retagged action could at most poison the Hex
  cache on a push to `main`. That cache holds only package downloads.
- **Traces:** Playwright traces of failed browser tests are uploaded as an
  artifact, which is public on this repository and kept for 7 days. Traces
  include headers and cookies, so the tests must only ever use synthetic
  data and throwaway credentials.

## Known gaps

- **Not every pull request reports these checks:** a path-filtered workflow
  doesn't run on a pull request outside its paths. If these become required
  checks, those pull requests show them as pending.
- **Filters aren't exercised by tests:** the path filters are checked by
  reading what each suite uses. This change touches every path set, so its
  own run doesn't exercise them.
- **Root stack readiness:** the root `compose.yaml` (the try-it-out stack)
  still checks Postgres over the Unix socket and gates `migrate` on that
  check, with the same first-boot race. Follow-up.
- **`test-linux.sh`'s `apps/api` stage fails:** the stage needs `git` to
  fetch `gleam_mcp`, which the decoder's adapter-test image doesn't have.
  This predates this change, and `decoder-x86_64.yml` doesn't run that
  stage. Follow-up.
