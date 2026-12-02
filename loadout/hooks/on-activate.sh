# Activation for the `claude` loadout. POSIX sh, no shebang. Every step is
# guarded and the script always exits 0: a failing on_activate costs the
# whole session, and none of this is worth that. Output lands in the
# activation log.
set -u

say() { echo "claude: $*"; }

# Abort a stalled transfer instead of holding activation until the timeout.
export GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=15

# --- git identity: the host's, from install.sh, unless the session already
# has one (another loadout may have set it). Global, so a repository that
# carries its own identity still wins. cd / first: a worktree's .git file
# names a host path, and git refuses to run from there.
idf=$HOME/.config/claude-loadout/gitidentity
if [ -f "$idf" ] && ! (cd / && git config --global user.email >/dev/null 2>&1); then
    if n=$(git config --file "$idf" user.name) && e=$(git config --file "$idf" user.email) \
        && (cd / && git config --global user.name "$n" && git config --global user.email "$e"); then
        say "git identity: $n <$e>"
    else
        say "could not set the git identity from $idf"
    fi
fi

# --- state: clone the state remote, link this project's memories as
# -workbench/memory and copy in its recent transcripts (cwd -> /workbench).
# claude-state logs its own one-line reason when there is nothing to load.
cs=$HOME/.local/bin/claude-state
if [ -x "$cs" ]; then
    "$cs" session-activate || say "claude-state session-activate failed; the session starts without synced state"
else
    say "$cs missing; the session starts without synced state"
fi

# --- onboarding, and workspace trust only when asked for: trusting
# /workbench runs the project's own .claude hooks and MCP servers without a
# prompt, with this session's credentials. Merged into whatever is there
# (another loadout may already have registered MCP servers in this file).
cj=$HOME/.claude.json
[ -s "$cj" ] || echo '{}' > "$cj"
ver=$(claude --version 2>/dev/null | awk '{print $1}')
if jq --arg v "${ver:-0}" --arg trust "${CLAUDE_LOADOUT_TRUST_WORKBENCH:-}" '
    .hasCompletedOnboarding = true
    | .lastOnboardingVersion = (.lastOnboardingVersion // $v)
    | .projects["/workbench"].hasCompletedProjectOnboarding = true
    | if $trust == "1" then .projects["/workbench"].hasTrustDialogAccepted = true else . end
' "$cj" > "$cj.tmp"; then
    mv "$cj.tmp" "$cj"
else
    rm -f "$cj.tmp"; say "could not update $cj"
fi

# --- plugins named in settings.json. enabledPlugins alone does not install
# anything on a fresh machine, so add each marketplace and install here.
settings=$HOME/.claude/settings.json
if [ -f "$settings" ] && command -v claude >/dev/null 2>&1; then
    jq -r '.extraKnownMarketplaces // {} | to_entries[]
           | .value.source | select(.source == "github") | .repo' "$settings" 2>/dev/null \
    | while read -r repo; do
        claude plugin marketplace add "$repo" >/dev/null 2>&1 || say "marketplace $repo: add failed"
    done
    jq -r '.enabledPlugins // {} | to_entries[] | select(.value == true) | .key' "$settings" 2>/dev/null \
    | while read -r p; do
        if claude plugin install "$p" --scope user >/dev/null 2>&1; then
            say "plugin $p installed"
        else
            say "plugin $p: install failed"
        fi
    done
fi

# --- send state when Claude Code exits. Leaving the box by exiting its shell
# runs no lifecycle hook, and `min box rm` of a stopped or exited box sends
# nothing, so work since the last detach would otherwise stay in the box.
if [ -x "$cs" ]; then
    [ -s "$settings" ] || echo '{}' > "$settings"
    cmd="$cs session-push >/dev/null 2>&1 || true"
    if jq --arg c "$cmd" '
        if [.hooks.SessionEnd[]?.hooks[]?.command] | index($c) then .
        else .hooks.SessionEnd = (.hooks.SessionEnd // []) + [{hooks: [{type: "command", command: $c, timeout: 30}]}] end
    ' "$settings" > "$settings.tmp"; then
        mv "$settings.tmp" "$settings"
    else
        rm -f "$settings.tmp"; say "could not add the SessionEnd push to $settings"
    fi
fi

exit 0
