#!/bin/sh
# End-to-end test of claude-state and claude-mem: host -> remote -> session
# -> host, for a tracked project with no git origin and for a repo, with a
# fake `min`. Everything lives under $T. Usage: sh test/e2e.sh
set -u
SRC=${SRC:-$(cd "$(dirname "$0")/../loadout/bin" && pwd)}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
check() { d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$T/gitconfig
git config --file "$T/gitconfig" user.name Tester
git config --file "$T/gitconfig" user.email t@example.com
git config --file "$T/gitconfig" init.defaultBranch main
git config --file "$T/gitconfig" protocol.file.allow always

# A fake `min`: the box list is whatever boxes() last wrote, a hint goes to
# stderr as min's do, and it fails while $T/min-fail exists.
mkdir -p "$T/bin"
cat > "$T/bin/min" <<EOF
#!/bin/sh
echo "hint: a migration note" >&2
[ ! -e "$T/min-fail" ] || exit 1
case "\$*" in
    "session list --all -o json"|"box list "*) cat "$T/boxes.json" ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$T/bin/min"
PATH=$T/bin:$PATH
# boxes "ID NAME STATE" ...: session boxes, all on the tracked project $P.
boxes() {
    for b; do
        set -- $b
        printf '{"id":"%s","name":"%s","project":"%s","state":"%s","type":"session"}\n' "$1" "$2" "$P" "$3"
    done | jq -s . > "$T/boxes.json"
}
ID1=01a238a0-1111-4111-8111-000000000001
ID2=01a238a0-2222-4222-8222-000000000002
ID3=01a238a0-3333-4333-8333-000000000003

# Remote, with an initial index on main.
git init -q --bare "$T/remote.git"
git -C "$T/remote.git" config uploadpack.allowFilter true
H=$T/host
host() { HOME=$H XDG_STATE_HOME= XDG_CONFIG_HOME= CLAUDE_STATE_DIR=$H/state CLAUDE_LOADOUT_IN_SESSION= CLAUDE_STATE_WORKBENCH=$T/wb "$@"; }
mkdir -p "$H/.ssh"
ssh-keygen -q -t ed25519 -N '' -f "$H/.ssh/id_ed25519"
git clone -q "file://$T/remote.git" "$H/state" 2>/dev/null
printf '{"version":1,"repos":{},"local":{}}\n' > "$H/state/index.json"
git -C "$H/state" add index.json && git -C "$H/state" commit -q -m init && git -C "$H/state" push -q -u origin main
host sh "$SRC/claude-mem" setup >/dev/null

# A host project with no git, one transcript and one memory.
P=$T/proj; mkdir -p "$P"; P=$(cd "$P" && pwd -P)
S=$(printf '%s' "$P" | sed 's/[^a-zA-Z0-9]/-/g')
U1=11111111-1111-1111-1111-111111111111
mkdir -p "$H/.claude/projects/$S/memory"
printf '{"type":"user","cwd":"%s","timestamp":"2026-11-01T00:00:00.000Z"}\n{"type":"assistant","cwd":"%s","timestamp":"2026-11-01T00:00:01.000Z"}\n' "$P" "$P" \
    > "$H/.claude/projects/$S/$U1.jsonl"
echo "host memory" > "$H/.claude/projects/$S/memory/foo.md"
boxes "$ID1 t1 running"

echo "== track"
host sh "$SRC/claude-state" track "$P"
check "marker holds the slug" [ "$(cat "$P/.claude/claude-state-id")" = "$S" ]
check "index lists the project" [ "$(jq -r --arg s "$S" '.local[$s].path' "$H/state/index.json")" = "$P" ]
check "memory dir linked" [ -L "$H/.claude/projects/$S/memory" ]
check "remote has the memory" git -C "$T/remote.git" cat-file -e "main:local/$S/memory/foo.md"
check "remote has the transcript" git -C "$T/remote.git" cat-file -e "main:local/$S/transcripts/$U1.jsonl"
check "track commits signed" [ -z "$(git -C "$H/state" log --format='%G? %s' origin/main | grep -v ' init$' | grep -v '^G ')" ]

echo "== track refuses a repo with an origin and home"
mkdir -p "$T/repo" && git -C "$T/repo" init -q && git -C "$T/repo" remote add origin https://github.com/x/y
host sh "$SRC/claude-state" track "$T/repo" 2>&1 | grep -q 'has a git origin' && ok "origin refused" || bad "origin refused"
host sh "$SRC/claude-state" track "$H" 2>&1 | grep -q 'home directory' && ok "home refused" || bad "home refused"

echo "== session activate"
W=$T/wb; cp -R "$P" "$W"
SE=$T/sess
mkdir -p "$SE/.config/claude-loadout"
echo "file://$T/remote.git" > "$SE/.config/claude-loadout/remote"
# Hooks see the box id and name; other box processes only the name.
sess() { HOME=$SE XDG_STATE_HOME= XDG_CONFIG_HOME= CLAUDE_STATE_DIR= CLAUDE_LOADOUT_IN_SESSION=1 \
    CLAUDE_STATE_WORKBENCH=$W MINIMAL_SESSION_ID=$ID1 MINIMAL_SESSION_NAME=t1 "$@"; }
proc() { HOME=$SE XDG_STATE_HOME= XDG_CONFIG_HOME= CLAUDE_STATE_DIR= CLAUDE_LOADOUT_IN_SESSION=1 \
    CLAUDE_STATE_WORKBENCH=$W MINIMAL_SESSION_ID= MINIMAL_SESSION_NAME=${PNAME:-t1} "$@"; }
sess sh "$SRC/claude-state" session-activate
check "box id recorded" [ "$(cat "$SE/.config/claude-loadout/box-id")" = "$ID1" ]
WB=$SE/.claude/projects/-workbench
check "session memory linked to local/<slug>" [ "$(readlink "$WB/memory")" = "$SE/.claude-state/local/$S/memory" ]
check "session sees host memory" [ "$(cat "$WB/memory/foo.md" 2>/dev/null)" = "host memory" ]
check "transcript imported" [ -f "$WB/$U1.jsonl" ]
check "cwd rewritten to workbench" grep -q "\"cwd\":\"$W\"" "$WB/$U1.jsonl"
check "sparse: only this project" [ "$(git -C "$SE/.claude-state" sparse-checkout list)" = "local/$S" ]
sess sh "$SRC/claude-mem" status --porcelain >/dev/null 2>&1 && ok "claude-mem works in session" || bad "claude-mem works in session"

echo "== session writes and pushes"
echo "session memory" > "$WB/memory/bar.md"
U2=22222222-2222-2222-2222-222222222222
printf '{"type":"user","cwd":"%s","timestamp":"2026-11-02T00:00:00.000Z"}\n{"type":"assistant","cwd":"%s","timestamp":"2026-11-02T00:00:01.000Z"}\n' "$W" "$W" > "$WB/$U2.jsonl"
sess sh "$SRC/claude-state" session-push
check "branch is session/<box id>" [ "$(git -C "$T/remote.git" branch --list 'session/*' | tr -d ' ')" = "session/$ID1" ]
check "branch has the session memory" git -C "$T/remote.git" cat-file -e "session/$ID1:local/$S/memory/bar.md"
check "branch has the transcript" git -C "$T/remote.git" cat-file -e "session/$ID1:local/$S/transcripts/$U2.jsonl"

echo "== renamed box: a process with only the new name sends to the same branch"
boxes "$ID1 renamed running"
U2B=2222bbbb-2222-2222-2222-222222222222
printf '{"type":"user","cwd":"%s","timestamp":"2026-11-02T01:00:00.000Z"}\n{"type":"assistant","cwd":"%s","timestamp":"2026-11-02T01:00:01.000Z"}\n' "$W" "$W" > "$WB/$U2B.jsonl"
PNAME=renamed proc sh "$SRC/claude-state" session-push
check "still session/<box id>" [ "$(git -C "$T/remote.git" branch --list 'session/*' | tr -d ' ')" = "session/$ID1" ]
check "branch has the new transcript" git -C "$T/remote.git" cat-file -e "session/$ID1:local/$S/transcripts/$U2B.jsonl"
out=$(HOME=$SE CLAUDE_LOADOUT_IN_SESSION=1 CLAUDE_STATE_WORKBENCH=$W MINIMAL_SESSION_ID=../x MINIMAL_SESSION_NAME=x \
    sh "$SRC/claude-state" session-push 2>&1)
echo "$out" | grep -q 'no box id' && ok "invalid box id refused" || bad "invalid box id refused: $out"

echo "== host pull while min fails"
: > "$T/min-fail"
host sh "$SRC/claude-state" pull
check "branch kept" [ -n "$(git -C "$T/remote.git" branch --list "session/$ID1")" ]
check "nothing imported" [ ! -e "$H/.claude/projects/$S/$U2.jsonl" ]
check "nothing in the inbox" [ ! -e "$H/.local/state/claude-loadout/inbox" ]
rm -f "$T/min-fail"

echo "== host pull"
host sh "$SRC/claude-state" pull
check "transcript imported on host" [ -f "$H/.claude/projects/$S/$U2.jsonl" ]
check "cwd rewritten to host path" grep -q "\"cwd\":\"$P\"" "$H/.claude/projects/$S/$U2.jsonl"
ib=$H/.local/state/claude-loadout/inbox/local_$S
check "memory in review inbox" [ -f "$ib/bar.md" ]
check "renamed box's transcript imported" [ -f "$H/.claude/projects/$S/$U2B.jsonl" ]
check "branch consumed" [ -z "$(git -C "$T/remote.git" branch --list "session/$ID1")" ]

echo "== host push of a tracked project"
U3=33333333-3333-3333-3333-333333333333
printf '{"type":"user","cwd":"%s","timestamp":"2026-11-03T00:00:00.000Z"}\n{"type":"assistant","cwd":"%s","timestamp":"2026-11-03T00:00:01.000Z"}\n' "$P" "$P" > "$H/.claude/projects/$S/$U3.jsonl"
host sh "$SRC/claude-state" push "$P" "$S"
check "pushed transcript on remote" git -C "$T/remote.git" cat-file -e "main:local/$S/transcripts/$U3.jsonl"

echo "== attach with nothing new is quiet"
out=$(proc sh "$SRC/claude-state" session-attach 2>&1); echo "$out"  # takes U3, pushed by the host above
echo "$out" | grep -q "host took session/$ID1" && ok "attach sees the branch consumed" || bad "attach sees the branch consumed"
out=$(sess sh "$SRC/claude-state" session-attach 2>&1); echo "$out"
check "second attach prints nothing" [ -z "$out" ]
check "imported transcript keeps its timestamp as mtime" [ "$(TZ=UTC date -r "$WB/$U3.jsonl" +%Y-%m-%dT%H:%M:%S)" = 2026-11-03T00:00:01 ]

echo "== untracked project"
Q=$T/other; mkdir -p "$Q"
host sh "$SRC/claude-state" push "$Q" 2>&1 | grep -q 'not tracked' && ok "push skips untracked" || bad "push skips untracked"
W2=$T/wb2; mkdir -p "$W2"
SE2=$T/sess2; mkdir -p "$SE2/.config/claude-loadout"; echo "file://$T/remote.git" > "$SE2/.config/claude-loadout/remote"
out=$(HOME=$SE2 XDG_STATE_HOME= XDG_CONFIG_HOME= CLAUDE_LOADOUT_IN_SESSION=1 CLAUDE_STATE_WORKBENCH=$W2 sh "$SRC/claude-state" session-activate)
echo "$out" | grep -q 'not tracked\|claude-state track' && ok "activate explains untracked" || bad "activate explains untracked: $out"
check "no clone for untracked" [ ! -e "$SE2/.claude-state" ]

echo "== a planted marker on the host is not trusted"
git -C "$H/state" checkout -q -b evil
mkdir -p "$H/state/local/-not-tracked/transcripts"
cp "$H/.claude/projects/$S/$U1.jsonl" "$H/state/local/-not-tracked/transcripts/44444444-4444-4444-4444-444444444444.jsonl"
git -C "$H/state" add local && git -C "$H/state" -c commit.gpgsign=false commit -q -m evil && git -C "$H/state" push -q origin evil:session/gone
git -C "$H/state" checkout -q main && git -C "$H/state" branch -q -D evil
host sh "$SRC/claude-state" pull 2>&1 | grep -q 'not tracked here' && ok "untracked slug not imported" || bad "untracked slug not imported"
check "nothing written for it" [ ! -e "$H/.claude/projects/-not-tracked" ]

echo "== listed box (stopped) vs removed box, on a branch that touches two projects"
U6=66666666-6666-6666-6666-666666666666
git -C "$H/state" checkout -q -b two
mkdir -p "$H/state/local/$S/transcripts" "$H/state/local/-elsewhere/transcripts"
printf '{"type":"user","cwd":"/workbench","timestamp":"2026-11-05T00:00:00.000Z"}\n' > "$H/state/local/$S/transcripts/$U6.jsonl"
cp "$H/state/local/$S/transcripts/$U6.jsonl" "$H/state/local/-elsewhere/transcripts/$U6.jsonl"
git -C "$H/state" add local && git -C "$H/state" -c commit.gpgsign=false commit -q -m two
git -C "$H/state" checkout -q main
git -C "$H/state" push -q origin "two:session/$ID3"
boxes "$ID2 t2 stopped"
host sh "$SRC/claude-state" pull 2>&1 | grep -q 'box not listed' && ok "removed box: claim not trusted" || bad "removed box: claim not trusted"
check "removed box: nothing imported" [ ! -e "$H/.claude/projects/$S/$U6.jsonl" ]
check "removed box: branch consumed" [ -z "$(git -C "$T/remote.git" branch --list "session/$ID3")" ]
git -C "$H/state" push -q origin "two:session/$ID2"
host sh "$SRC/claude-state" pull
check "stopped box: its own project imported" [ -f "$H/.claude/projects/$S/$U6.jsonl" ]
check "stopped box: nothing for the other" [ ! -e "$H/.claude/projects/-elsewhere" ]
git -C "$H/state" branch -q -D two

echo "== regression: a repo with an origin"
R=$T/repo; R=$(cd "$R" && pwd -P); RS=$(printf '%s' "$R" | sed 's/[^a-zA-Z0-9]/-/g')
U5=55555555-5555-5555-5555-555555555555
mkdir -p "$H/.claude/projects/$RS"
printf '{"type":"user","cwd":"%s","timestamp":"2026-11-04T00:00:00.000Z"}\n{"type":"assistant","cwd":"%s","timestamp":"2026-11-04T00:00:01.000Z"}\n' "$R" "$R" > "$H/.claude/projects/$RS/$U5.jsonl"
host sh "$SRC/claude-state" push "$R" "$RS"
check "repo transcript on remote" git -C "$T/remote.git" cat-file -e "main:repos/github.com/x/y/transcripts/$U5.jsonl"
check "index repos entry" [ "$(jq -r '.repos["github.com/x/y"].paths[0]' "$H/state/index.json")" = "$R" ]
W3=$T/wb3; mkdir -p "$W3"; git -C "$W3" init -q; git -C "$W3" remote add origin git@github.com:x/y.git
SE3=$T/sess3; mkdir -p "$SE3/.config/claude-loadout"; echo "file://$T/remote.git" > "$SE3/.config/claude-loadout/remote"
HOME=$SE3 XDG_STATE_HOME= XDG_CONFIG_HOME= CLAUDE_LOADOUT_IN_SESSION=1 CLAUDE_STATE_WORKBENCH=$W3 sh "$SRC/claude-state" session-activate
check "repo session imported transcript" grep -q "\"cwd\":\"$W3\"" "$SE3/.claude/projects/-workbench/$U5.jsonl"
check "repo session memory link" [ "$(readlink "$SE3/.claude/projects/-workbench/memory")" = "$SE3/.claude-state/repos/github.com/x/y/memory" ]

echo "== sync after a rebase killed behind its autostash"
SM=$H/state/local/$S/memory
echo "pending edit" >> "$SM/foo.md"
st=$(git -C "$H/state" stash create)
git -C "$H/state" reset -q --hard
mkdir "$H/state/.git/rebase-merge" && echo "$st" > "$H/state/.git/rebase-merge/autostash"
(cd "$P" && host sh "$SRC/claude-mem" sync) && ok "sync completes" || bad "sync completes"
check "rebase marker gone" [ ! -e "$H/state/.git/rebase-merge" ]
check "pending edit restored" grep -q "pending edit" "$SM/foo.md"
git -C "$H/state" checkout -q -- "local/$S/memory/foo.md"

echo "== sync with a pending edit and nothing to take does not rebase"
echo "pending edit" >> "$SM/foo.md"
realgit=$(command -v git)
cat > "$T/bin/git" <<EOF
#!/bin/sh
for a; do [ "\$a" != rebase ] || { echo rebase >> "$T/rebased"; break; }; done
exec "$realgit" "\$@"
EOF
chmod +x "$T/bin/git"
(cd "$P" && host sh "$SRC/claude-mem" sync) && ok "sync completes" || bad "sync completes"
rm -f "$T/bin/git"
check "no rebase ran" [ ! -e "$T/rebased" ]
check "pending edit kept" grep -q "pending edit" "$SM/foo.md"
git -C "$H/state" checkout -q -- "local/$S/memory/foo.md"

echo "== hook pull while another run holds the lock"
mkdir -p "$H/.local/state/claude-loadout/lock"
t0=$(date +%s)
host sh "$SRC/claude-state" pull --hook < /dev/null
t1=$(date +%s)
rmdir "$H/.local/state/claude-loadout/lock"
check "returns at once" [ $((t1 - t0)) -le 2 ]
check "logged as skipped" grep -q 'holds .*lock; skipped' "$H/.local/state/claude-loadout/pull.log"

[ "$fail" = 0 ] && echo "ALL OK" || { echo "FAILURES"; exit 1; }
