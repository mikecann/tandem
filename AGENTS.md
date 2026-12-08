# Working on tandem

Tandem is a native macOS video editor with a CLI and MCP server. Work from
this repo root. It requires macOS 15 or newer and Xcode 26 or newer with Swift 6.

## Changes and checks

- Use test-first development for non-trivial behaviour changes. Write or
  update the relevant test first, then implement the change until it passes.
- When behaviour, UI copy, layout, persistence or startup contracts change,
  update affected tests and rerun them after the implementation.
- Before committing, run `swift test` and `bash tests/install-tests.sh`.
  Syntax-check launch and build scripts with `bash -n`.
- For an app change, run `bash restart.sh` after the tests and verify the
  actual interaction in the staged app. Set `TANDEM_APP_DIR` to stage an
  isolated app instead of replacing `~/Applications/Tandem.app`.
- When working on the app itself, drive and capture it with `tandem url`
  (the tandem skill's ban on links is for agents editing videos), as in
  `tandem url "simulate?click=600,700"` or
  `tandem url "screenshot?out=/tmp/shot.png"` (see `InputSimulator` and
  `AppURLCommand`). The app ignores a tandem:// link without this Mac's
  key, since any web page can open one; `tandem url` adds it.
- Keep private footage, API keys, generated apps, caches and build outputs
  out of git. Tests requiring footage, permission grants, live APIs or paid
  generation are opt-in through their existing `TANDEM_*` environment guards.
- For a feature Mike uses from the keyboard or the mouse, add a scenario to
  `tests/TandemAppTests/EditorBehaviourTests.swift`. `EditorHarness` opens a
  real editor window offscreen and drives it the way he does (keys through
  the keymap, clicks, drags and library drops), so a feature that passes its
  unit tests but no longer works from the UI fails there.
- A few frame-timing and slow-Vision tests call `skipTimingSensitiveTestOnCI()`:
  they run by default on a Mac and skip when `CI=true` unless `TANDEM_TIMING_TESTS=1`.
- CI runs `tests/ci-test.sh`: a test that fails runs once more, and one that
  passes then shows as a "Flaky on CI" warning on the run. If one keeps
  showing up there, fix it or skip it on CI as above.
- The privacy audit's longest render tests call `skipSlowPrivacyRenderOnCI()` the
  same way, with `TANDEM_PRIVACY_RENDER_TESTS=1`: they export whole films and
  take about half an hour on a shared runner. Run them on tinker-desk.
- `PlaybackCheckTests` draws random small timelines (ends off a frame,
  runs of one-frame freezes, HLG next to SDR, speed changes, transitions at
  the end, 29.97 next to 30 and 60 fps) through the player, stills, export
  and both check readers, and fails when they disagree. It runs six seeds
  by default (about 2 minutes on tinker-desk; two on CI); `TANDEM_PLAYBACK_SEEDS=50` runs a
  deep one and `TANDEM_PLAYBACK_SEED=<n>` replays a seed it printed. Seeds
  failing for bugs not fixed yet are in its `knownFailures`; take one out
  with its fix. When a render path changes, run a deep one on tinker-desk. `tests/nightly-playback.sh
  --install` runs it and `TimelinePropertyTests` with many seeds there each
  night, into `~/.cache/tandem-nightly/nights/<date>-<time>/summary.txt` (`nights/latest` is the newest).
- Preserve the bundle IDs and stable ad-hoc signing requirement in
  `build-app.sh`, so rebuilds retain macOS privacy permissions.
- `setup_mac.sh` builds the release app. `install.sh` links the `tandem`
  launcher into `~/.local/bin`, or an explicit directory. Rerun it after
  moving the clone. Existing source edits do not require reinstalling the link.
- Optional provider keys belong in macOS Keychain, as described in
  `docs/ASSETS.md`. The app does not load `.env` files.

## Architecture

- All clients use the same core edit commands, validation, undo and journal.
  Do not make CLI or MCP edits bypass the coordinator.
- Keep module boundaries in `Package.swift` and `docs/ARCHITECTURE.md`.
  Core model and time logic stay independent of UI and media frameworks.
- `docs/AGENTS.md` is the agents' entry point (keep it under about 25 KB),
  and `docs/agents/` holds its topic files: edit command semantics, JSON
  output, recipes, operations and troubleshooting. Keep them current when
  command behaviour changes. Put arguments, defaults and examples in the
  command schema and `Help.swift` (`tandem help <command>`) rather than
  repeating them in the docs; the docs carry what help can't. DocsTests
  decodes every JSON example in them.
- `sdk/` is a TypeScript client over the HTTP API for agents' bulk edits.
  When edit commands change, regenerate `sdk/commands.gen.ts` from a running
  server (`bun sdk/gen-types.ts <project.tandem>`) and run
  `cd sdk && bun run typecheck`.
- `skills/tandem/SKILL.md` is the short skill that teaches agents to edit
  with Tandem; it points at `docs/AGENTS.md`. Keep its rules and the
  commands it names current too: SkillCommandTests runs every `tandem`
  command line in it, the README and the agent guide through the CLI's
  usage check, so a removed or renamed command or option fails there. On Mike's Mac it's linked into
  `~/.agents/skills` (Codex) and `~/.claude/skills` (Claude Code).
- The asset library records licences and credits. Preserve that metadata
  through imports, project use and archives.

## Writing and UI

- Write plainly and personally in first person where appropriate. No em dashes.
- Add comments when they explain reasoning or unusual behaviour.
- Avoid eyebrows and kickers in new UI designs.
- Start PR descriptions with `## Why`, explaining what prompted the change
  and why it is worth making.
