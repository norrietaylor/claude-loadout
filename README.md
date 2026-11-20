# claude-loadout

A [Minimal](https://minimal.dev) loadout that sets up Claude Code in `min` sessions and syncs its state through one private git remote, the **state remote**. Nothing wraps `min`: loadout lifecycle hooks sync the session, and Claude Code hooks sync the host, so sessions started by any tool (`min`, `min-warp`, `min-cmux`, …) behave the same.

- **Memory.** Every project's auto memory lives in the state remote, so it survives a wiped `~/.claude`. Whatever Claude writes is *pending* until you review it:
  - `/memories` inside Claude.
  - The prompt shown when `claude` exits.
  - `claude-mem review` from a shell.

  `discard` deletes. On the host, `keep` commits (signed) and pushes. In a session, `keep` commits and sends the memory to the host on a `session/<name>` branch, along with anything still pending when the session detaches or is destroyed. The host puts what arrives in a review inbox, and only what you keep there is published.
- **History.** The remote keeps a capped set of recent transcripts per repo. A session gets them at activation and attach, so `/resume` and `claude --resume <id>` work there, and the transcripts it writes come back to the host.
- **Sandbox settings.** Settings with no host-only hooks or paths, permission mode `auto`, no onboarding prompt, plugins installed from the marketplaces your settings name, and your host's git author identity.

## Requirements

- `git`, `jq`, `rsync` and an authenticated `gh` on the host.
- A Minimal build with the Box Egress Proxy (BEP; `min auth`, `min secret`), so the session reaches GitHub and the Claude API without holding a credential. The state clone, push and plugin installs use GitHub. Each project declares the grants; see [Credentials](#credentials).

## Install

```sh
git clone https://github.com/norrietaylor/claude-loadout ~/src/claude-loadout
~/src/claude-loadout/install.sh
```

`install.sh`:

1. Copies `loadout/` to `~/.config/minimal/loadouts/claude`. Re-run it after every edit. It also writes your global git `user.name` and `user.email` to `~/.config/claude-loadout/gitidentity`, which a session takes as its git identity unless it already has one.
2. Runs `claude-state init`, unless you pass `--no-init`. That creates the private repo `$CLAUDE_STATE_REPO` if it is missing, clones it to `$CLAUDE_STATE_DIR`, writes the remote URL to `~/.config/claude-loadout/remote`, and seeds it from `~/.claude/projects`.
3. Runs `claude-mem setup` if the clone's commits aren't signed yet. It uses an SSH key, `~/.ssh/id_ed25519.pub` by default. If it fails, run `claude-mem setup <key.pub>` and then re-run `install.sh`.
4. Links `claude-mem` and `claude-state` into `~/.local/bin` (or `$CLAUDE_LOADOUT_BIN_DIR`), so you can run them on the host. A file of that name it didn't create is left alone.
5. Adds the two host hooks to `~/.claude/settings.json`, or to `$CLAUDE_CONFIG_DIR/settings.json` if that is set. It writes a timestamped backup next to the file first. If the file is a symlink, the real file is edited in place. Re-running leaves one entry per event. Each hook checks that the script exists first, so a settings file shared with a machine without the loadout does nothing there.

`install.sh --uninstall` removes only those links and hook entries. The loadout, the clone and the remote stay.

### Credentials

Sign in once on the host, and store a Claude token for the proxy:

```sh
min auth login                                  # GitHub, kept in the host keychain
claude setup-token                              # prints a long-lived Claude token
min secret set claude-oauth --preset anthropic  # paste the token; writes the api.anthropic.com rule
```

A loadout cannot declare secrets, so each project that uses this loadout declares them in its `minimal.toml`:

```toml
[defaults.session.secrets.GH_TOKEN]
source = "broker"
scopes = ["github:user-token"]

[defaults.session.secrets.CLAUDE_CODE_OAUTH_TOKEN]
source = "store"
store = "keychain"
id = "claude-oauth"

[defaults.session.network.bep]
steering = "proxy_env"
# Hosts the box reaches directly. Under proxy_env every other HTTPS request
# goes to the proxy, which refuses any host it holds no credential for:
# list here what plugins' MCP servers, web fetches and registries need.
no_proxy = []
```

`source = "broker"` is BEP's name for the GitHub grant it mints from your `min auth` sign-in. `min box spec` in the project shows both grants and `steering proxy_env`. The box holds only sealed handles, which the proxy swaps for the real credentials on the way out.

The proxy sends a stored secret only to hosts the box's egress allows, and a box that shares the host's network (`host_ip`, the default) on a VM host cannot have an allow-list. So activate with its own address, allow everything, and name the credentialed hosts:

```sh
min session activate --loadout claude --network own_ip --credentialed-upstream \
  --allow-subnets 0.0.0.0/0 \
  --allow-dns-hosts github.com --allow-dns-hosts api.github.com \
  --allow-dns-hosts uploads.github.com --allow-dns-hosts codeload.github.com \
  --allow-dns-hosts api.anthropic.com
```

`--credentialed-upstream` lets the box reach the proxy. Once an allow-list exists, the GitHub hosts must be on it too. `min box audit <session>` lists what the proxy admitted and refused.

If your session shell is bash rather than zsh, or doesn't put `~/.local/bin` first on PATH, source `~/.config/claude-loadout/shellrc.sh` from its rc. Otherwise the exit-time review wrapper isn't picked up.

## How it works

### Remote layout (branch `main`)

```
index.json                              repo key -> host slugs and paths; tracked slug -> path
repos/<key>/memory/*.md                 key = normalized origin, e.g. github.com/owner/repo
repos/<key>/transcripts/<uuid>.jsonl    (+ <uuid>/ sidecar dirs)
local/<slug>/memory/*.md                projects with no origin
local/<slug>/transcripts/<uuid>.jsonl   tracked projects with no origin
```

Clones of the same repo share one `repos/<key>`. On the host each project's `~/.claude/projects/<slug>/memory` is a symlink into the clone. A session finds its project by the origin of `/workbench`.

A project with no origin syncs once you track it: `claude-state track <dir>` on the host. A session can't see its host path, so `track` writes the project's slug to `<dir>/.claude/claude-state-id`, and the session upload carries it to `/workbench`. Only sessions read that file. The host decides which project a session belongs to from the session's project path in `min session list`, and imports only into slugs that `index.json` lists. A transcript keeps the cwd of whoever wrote it, and each reader rewrites it to its own path on import: `/workbench` in a session, the project path on the host.

### Hooks

| Side | Hook | Runs | Does |
|---|---|---|---|
| host | Claude Code `SessionStart` | `claude-state pull --hook` | Signed `claude-mem sync` of `main`. For each `session/*` branch: import its transcripts into the project's primary host slug, file its memories in the review inbox (`claude-mem recover`), and delete the branch. |
| host | Claude Code `SessionEnd` | `claude-state push --hook` | In the background, publish the transcripts of the project you were in to `repos/<key>/transcripts` (or `local/<slug>/transcripts` for a tracked project) within the caps. Then make a signed commit and run `claude-mem sync`. |
| session | `on_activate` | `claude-state session-activate` | Sparse clone of `repos/<key>` (or the tracked `local/<slug>`) into `~/.claude-state`, link `-workbench/memory` to it, and copy in the transcripts. Also onboarding, opt-in trust and plugins. |
| session | `on_attach` | `claude-state session-attach` | Rebase the clone onto `origin/main` (pending memories survive), then copy in transcripts that are new or that extend the session's copy. |
| session | `on_detach`, `on_destroy` | `claude-state session-teardown` | Force-push one commit holding the session's memories (kept and pending) and transcripts to `session/<name>`. |

Host memories publish through `claude-mem keep`, as before.

### Trust boundary

A session gets your GitHub access through BEP's `github:user-token` grant, so it can push anywhere you can, including the state remote's `main`. Nothing on GitHub can tell its pushes from yours. The host therefore treats everything a session produces as untrusted:

- **`main`.** The host signs its commits. `claude-mem sync` refuses any upstream commit touching a checked-out path unless it is signed by a key in `~/.config/claude-loadout/allowed_signers`. That file lives only on the host. Add your other machines' keys there.
- **Session memories.** They arrive only through `recover`, which takes plain `*.md` blobs from `repos/<key>/memory/` and `local/<slug>/memory/` on `session/<name>` branches, never links or subdirectories. They land in `~/.local/state/claude-loadout/inbox/`. That inbox is outside every live memory dir, so host Claude never loads them before you review them. A session's `MEMORY.md` contributes only its new lines, each shown beside the memory it indexes.
- **Session transcripts.** `pull` takes only plain files, each capped at `CLAUDE_LOADOUT_FILE_MB`, and at most `CLAUDE_LOADOUT_PULL_MB` per branch. A transcript the host already has is accepted only when the session's copy extends it byte for byte. A transcript new to the host is still the session's own record, so read it before you resume it on the host.

## Configuration (host env vars)

| Var | Default | Meaning |
|---|---|---|
| `CLAUDE_STATE_REPO` | `<gh user>/claude-state` | GitHub repo (`owner/name`) that `claude-state init` creates, private. |
| `CLAUDE_STATE_DIR` | `~/.local/share/claude-state` | Host clone of the state remote. |
| `CLAUDE_LOADOUT_HISTORY_MAX` / `_MB` | `20` / `80` | Transcripts kept per repo key or tracked project: newest first, whichever cap is hit first. |
| `CLAUDE_LOADOUT_FILE_MB` | `50` | Largest single transcript stored. GitHub refuses files over 100 MB. |
| `CLAUDE_LOADOUT_PULL_MB` | `512` | Most transcript data taken from one session branch. |
| `CLAUDE_LOADOUT_SETTINGS` | `.config/minimal/loadouts/claude/settings.default.json` | Session `settings.json`, relative to `$HOME`. |
| `CLAUDE_LOADOUT_SKILLS` | `.claude/skills` | Skills dir. Symlinks are not followed, so point this at the real directory if yours is a symlink farm. |
| `CLAUDE_LOADOUT_OUTPUT_STYLES` | `.claude/output-styles` | Output styles dir. |
| `CLAUDE_LOADOUT_STATUSLINE` | `.config/minimal/loadouts/claude/statusline.sh` | Session `~/.claude/statusline.sh`, which settings' `statusLine` runs. The default is the loadout's own, which counts memories waiting for review; to show that count in yours, count the lines `claude-mem status --porcelain` prints. Yours runs in the box, so it can use only `bash`, `jq`, `git` and what your packages add. |
| `CLAUDE_LOADOUT_CLAUDE_MD` | `.claude/CLAUDE.md` | User `CLAUDE.md`. |
| `CLAUDE_LOADOUT_TRUST_WORKBENCH` | unset | `1` pre-accepts the workspace trust prompt for `/workbench`. That lets the project's own `.claude` hooks and MCP servers run unprompted with the session's credentials, so set it only if you activate projects you trust. |
| `CLAUDE_LOADOUT_SIGNING_KEY` | `~/.ssh/id_ed25519.pub` | Default key for `claude-mem setup`. |

The `CLAUDE_LOADOUT_*` path vars reach the session when they are set in the environment `min` runs in. Plugins are installed at activation from your settings' `extraKnownMarketplaces` (GitHub sources only) and `enabledPlugins`. The `claude` package already ships the Minimal plugin, so leave it out of the list.

## Commands

| Command | Where | Does |
|---|---|---|
| `claude-mem status` / `diff` | both | Pending memories for this project, and on the host the session inbox. |
| `claude-mem review` | both | Interactive keep/discard over the inbox, then local changes. Each memory is shown in full, with control characters made visible. |
| `claude-mem keep <f>… \| --all` | both | Host: commit and publish. Session: commit and send to the host on `session/<name>`. `MEMORY.md` is a file like any other, kept only when you keep it. |
| `claude-mem discard <f>… \| --all` | both | Delete, and remove the file's line from `MEMORY.md`. |
| `claude-mem setup [<key.pub>]` | host | Sign commits with an SSH key and add it to the trusted signers. |
| `claude-mem sync` | host | Take upstream commits if they are signed by a trusted key, then push. |
| `claude-mem link [--commit] [<slug>\|--all]` | host | Move `~/.claude/projects/<slug>/memory` into the clone and symlink it back. |
| `claude-mem recover --session <name> \| --all` | host | Copy memories on `session/*` branches into the review inbox and delete the branches. |
| `claude-state init` / `seed` | host | Create and clone the state remote, then seed it from `~/.claude/projects`. |
| `claude-state pull` / `push` | host | What the host hooks run, for running by hand. |
| `claude-state track [<dir>]` | host | Sync a project with no git origin (default: the current dir). Writes `<dir>/.claude/claude-state-id`, links its memory, and publishes its transcripts. |
| `claude-state key [<dir>]` | both | The repo key for a directory's origin. |

## Caveats

- `min stop`, a daemon shutdown or a crash runs no teardown hooks. That session's memories and transcripts stay in the box until you attach and detach, or destroy it.
- A project without an origin gets its memories backed up under `local/<slug>`. Its transcripts are published, and sessions load its state, only after `claude-state track`. Tracking is opt-in because `~/.claude/projects` collects many throwaway directories (scripted runs, temp dirs). `seed` lists projects with no origin that have memories in `index.json`, so `push` publishes their transcripts too, but their sessions load nothing until you track them.
- `track` identifies the project by its physical path (`pwd -P`). If you move the directory, its slug changes: run `track` again. The old `local/<slug>` stays on the remote.
- A project whose `minimal.toml` declares no GitHub grant gets no state: the clone fails, activation logs it, and the session starts empty. Without the Claude secret, `claude` asks you to log in.
- The grant's token reaches only repos in accounts where Minimal's GitHub App (`gominimal`) is installed. If the state remote is in an account without it, the clone fails with 403 "Write access to repository not granted". Install the app on that account, with access to the state repo.
- Under `proxy_env` the proxy refuses (`off_module` in `min box audit`) every HTTPS host that has no credential and is not in `[network.bep] no_proxy`, such as a plugin's remote MCP server or Claude Code's telemetry.
- The session's git identity is a copy taken when `install.sh` ran. Re-run it after changing `user.name` or `user.email`.
- `claude-state seed` takes a project only when one of its transcripts names a directory that still exists. Memory of a project with no transcripts left, or whose directory is gone, stays only in `~/.claude/projects`.
- `~/.claude/settings.json` may be a symlink into a config repo. `install.sh` edits the file it points to, so commit the hook change in that repo.
- Pending memories are untracked files in the clone, so `git clean` there deletes them.
- When `seed` or `link` finds a host memory that differs from the repo copy, it keeps the host version beside it as `<name>.host-<slug>.md`, pending. `keep` publishes that as a separate file: to make the host version win, move it over `<name>.md` first, then review.
- If `sync` refuses upstream, nothing is published until you resolve it. The message gives the commands for either case.
- Commits made elsewhere to checked-out paths, such as a GitHub web merge that touches a top-level file, are also unsigned. Merge them by hand after reading them.
