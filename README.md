## Setting up a machine

```sh
git clone git@github.com:mr-myself/dotfiles.git ~/mr-myself/setup/dotfiles
cd ~/mr-myself/setup/dotfiles

brew bundle                  # the tools the configuration expects
./install.sh                 # link this repo into $HOME
npm install --prefix _deck   # deck's renderer
```

`./install.sh --dry-run` prints what it would do and changes nothing. It never
overwrites a real file: a path that already exists and is not a link into this
repo is reported and skipped, so a hand-written `~/.zshrc` is safe.

Then `exec zsh`, and in any tmux that is already running,
`tmux source-file ~/.tmux.conf`.

### What install.sh cannot do for you

It reports these at the end rather than doing them, because each one needs the
network or is a decision about `$HOME`:

- **The Claude Code CLI and `codex`.** squad, vet and deck all drive `claude`;
  squad's Advisor pane and vet's Reviewer B are `codex`. Neither installs
  through brew.
- **`gcalcli`** for `whatdid`'s calendar source: `pipx install gcalcli`.
- **delta as git's pager.** `_gitconfig.delta` holds the settings; add it to
  `~/.gitconfig` yourself:

  ```ini
  [include]
      path = /Users/<you>/mr-myself/setup/dotfiles/_gitconfig.delta
  ```

  The whole `.gitconfig` is deliberately NOT in this repo: it carries an email
  address and the paths of private repositories in its `safe.directory`
  entries, and this repo is public.

Nothing in `_zshrc` fails when a tool is missing - every block is behind a
`(( $+commands[...] ))` guard. That is why a half-installed machine is quiet
rather than broken, and also why `brew bundle` matters: without fzf and sesh,
`prefix w` and `t` simply do nothing instead of saying what they want.

### vimrc

If you update `_vimrc`, run `:NeoBundleInstall` in vim.

### Per-project takt

`install.sh` links the global `~/.takt`. A project that needs its own:

```sh
ln -s ~/mr-myself/setup/dotfiles/_takt/projects/track-manager \
      ~/mr-myself/organization/xmile/track-manager/.takt
```

## The commands

| command | what it does |
| --- | --- |
| `squad <task>` | A git worktree plus three AI agents in tmux panes: Manager and Coder (Claude Code), Advisor (Codex). Gated on RuboCop, Brakeman and the project's own gate command. |
| `vet <pr>` | Reviews a GitHub PR with two independent read-only reviewers and writes one `report.html`. Never edits code, never posts. |
| `deck <title>` | One agent interviews you in Japanese, writes the storyboard itself, and gates the result on measured geometry. |
| `whatdid [date]` | Collects what you did from git, squad, Claude logs, reviews and the calendar. |
| `t` | Pick a tmux session by name (running sessions, sesh projects, zoxide history). Outside tmux. |
| `prefix w` | Pick any window in any session. squad and deck name their windows after the run, so this is the index of work in flight. |
| `prefix C` | A new window in the MAIN repository rather than the squad worktree the pane is in. |
| `main` | The same jump, in the current shell. |
| `prefix [` then `v` / `y` | Copy out of one pane. iTerm's own drag takes whole screen rows, so in a three-pane squad it glues the neighbours on; copy mode knows where the pane ends, rejoins wrapped lines and pipes the result to `pbcopy`. |
| `tips` | What to reach for, indexed by the situation. `tips <word>` filters, `tips -r` is one at random, `tips --here` reads the directory and tmux you are in. |
| `ctrl-g` | Jump to any project directory by name. `proj-dirs` is the candidate list - fzf's own default walks $HOME and never finishes here. |
| `deck check` | Open a rendered deck's PDF. |

Run any of them with `--help`.

### How a squad is kept moving

The Manager is an interactive `claude` session, and an interactive session
does nothing between turns. Measured over the retained runs before this was
addressed, 76% of all squad wall-clock time was spent waiting on nobody: the
Manager had launched an agent, written "I'll check back", and ended its turn.
Three things in the generated run directory now make that structurally
impossible rather than merely forbidden:

- **`run-step`** launches a step in its pane and waits for it in ONE call
  (`run-step advisor`, `coder initial|fix`, `gates`, `reviews both`). The
  Manager's Bash tool timeout is raised to the squad's own wait timeout so
  the call is never cut off at ten minutes. `gates` runs RuboCop, Brakeman and
  the extra gate in one pane command; `reviews` runs the two lenses side by
  side from their two separate task files.
- **`stop-guard`**, a Claude Code `Stop` hook bound to the session through
  `--settings`, lets a turn end only after `await-po mark` (waiting for you)
  or `await-po done` (finished and reported), or when nothing is in flight -
  and sends the Manager back otherwise, three times at most.
- **`on-po-message`**, a `UserPromptSubmit` hook, lowers the badge and resets
  the guard when you type, so the Manager no longer has to.

The Manager prompt itself is split the same way a skill library is: an
always-on core of about 8KB (roles, how to end a turn, the hard rules) and one
`guide/<phase>.md` per phase that the Manager reads when it enters that phase.
The previous 51KB prompt was re-read on every turn, and the stall it
forbade in capital letters happened anyway; what stopped it was a mechanism.
Rules that can be mechanisms are: `run-step reviews` runs merge-reviews and
capture-review-baseline itself once the lenses return.

`await-po done` also notifies the desktop, so a finished squad says so. Fix
rounds start a **fresh Coder session** by default (`SQUAD_CODER_FIX_SESSION`),
the review lenses run at codex reasoning `high` (`SQUAD_REVIEW_REASONING`), and
a pass reached in a delta round is followed by one full-diff confirmation round.

A squad that coordinates other squads uses `launch-child`, `wait-child`,
`tell-child` and `ack-child` from its run directory; a child started that way reports to its
parent's `children/` directory every time it hands control over, and the
parent's own turn guard holds it until every waiting child has an answer.

## Tests

Four wiring harnesses assert the surface that squad, vet and deck *generate* -
Manager prompts, per-lens checklists, gates, helper scripts - and they are what
stands between a one-character edit to a 5,000-line generator and a squad that
silently reviews the wrong diff. Three runtime suites run squad's generated
helpers for real: `test-run-wait.sh` and `test-step-integration.sh` against a
private tmux server, `test-step-runner.sh` with stubbed agents.

```sh
./test-squad-wiring.sh
./test-step-runner.sh
./test-step-integration.sh
./test-run-wait.sh
./test-vet-wiring.sh
./test-vet-autoclose.sh
./test-deck-wiring.sh
npm test --prefix _deck     # the geometry fixtures, against real Chrome
```

`.github/workflows/harness.yml` runs all of it on every push, on macOS runners
because these are macOS tools.

## squad-herdr is FROZEN

`squad` on tmux is the one that is used. `squad-herdr` was the same pipeline
ported onto Herdr agents; Herdr lost to iTerm in practice and the port is no
longer run.

**It is kept, not maintained.** The two scripts share no code, so every change
to squad's pipeline used to have to be made twice, and that second edit is what
the freeze removes:

- A change to `squad` is NOT ported to `squad-herdr`. Let them diverge.
- The parity assertions in `test-squad-wiring.sh` (the "squad and squad-herdr
  generate an identical ..." block) are the only thing that still ties them
  together. When one of them fails because squad moved on, DELETE that
  assertion - do not change squad to keep the port happy.
- Nothing new is built on it. If Herdr ever comes back, start from today's
  `squad` rather than from this file.
