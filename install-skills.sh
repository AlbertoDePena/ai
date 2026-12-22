#!/usr/bin/env bash
#
# install-skills.sh — install/update agent skills on a new or existing machine.
#
# Three kinds of entry:
#   SKILLS    a skill folder in a git repo, copied wholesale into the store
#   VENDORED  upstream reference files merged into a locally-authored SKILL.md
#   PLUGINS   a Claude Code plugin, installed through the `claude` CLI
#
# Every run fetches the latest upstream and replaces local copies that have
# fallen behind. Layout matches what the `skills` CLI produces:
#
#   ~/.agents/skills/<name>/SKILL.md      <- real files
#   ~/.claude/skills/<name> -> ../../.agents/skills/<name>

set -euo pipefail

SKILLS_STORE="${SKILLS_STORE:-$HOME/.agents/skills}"
CLAUDE_SKILLS="${CLAUDE_SKILLS:-$HOME/.claude/skills}"
SKILL_BACKUPS="${SKILL_BACKUPS:-$HOME/.claude/skill-backups}"
META_DIR="${SKILL_META_DIR:-$HOME/.agents/.install-meta}"

# name|git url|path to the skill folder inside the repo|ref (HEAD = default branch)
SKILLS=(
  "frontend-design|https://github.com/anthropics/skills.git|skills/frontend-design|HEAD"
  "web-design-guidelines|https://github.com/vercel-labs/agent-skills.git|skills/web-design-guidelines|HEAD"
  "dbos-python|https://github.com/dbos-inc/agent-skills.git|skills/dbos-python|HEAD"
  "htmx-fastapi|https://github.com/AlbertoDePena/ai.git|skills/htmx-fastapi|main"
  "fastapi-dbos-service|https://github.com/AlbertoDePena/ai.git|skills/fastapi-dbos-service|main"
  "local-dev-stack|https://github.com/AlbertoDePena/ai.git|skills/local-dev-stack|main"
  "pg-role-provisioning|https://github.com/AlbertoDePena/ai.git|skills/pg-role-provisioning|main"
  "find-skills|https://github.com/vercel-labs/skills.git|skills/find-skills|HEAD"
  "fastapi|https://github.com/fastapi/fastapi.git|fastapi/.agents/skills/fastapi|HEAD"
)

# Upstream projects that publish reference docs but no SKILL.md of their own.
# The reference files are vendored from upstream; the SKILL.md wrapper is ours
# and lives in this script (see wrapper_* below), so a new machine needs nothing
# but this file.
#
# name|git url|path to the files inside the repo|ref
#   ref may be "latest:<tag glob>" to track the highest matching release tag
#   (prerelease tags containing "-" are ignored).
VENDORED=(
  "htmx|https://github.com/bigskysoftware/htmx.git|dist/skills|latest:v4.*"
)

# Claude Code plugins, as: plugin name|marketplace name|marketplace source
# Plugins are installed through the `claude` CLI, not copied into the store —
# their skills stay namespaced as <plugin>:<skill>.
PLUGINS=(
  "mattpocock-skills|mattpocock|mattpocock/skills"
)

# SKILL.md for the vendored htmx reference files. Written when absent, or
# refreshed with --force; {{VERSION}} becomes the resolved upstream tag.
# Upstream ships dist/skills/*.md with no frontmatter, so this wrapper is what
# makes them loadable as a skill.
wrapper_htmx() {
  cat <<'WRAPPER_EOF'
---
name: htmx
description: Write, review, and debug htmx 4 markup and the HTML-fragment endpoints behind it. Use whenever the user is building or editing htmx-powered pages, asks about htmx attributes/events/swaps/patterns or best practices, is migrating from htmx 2 to htmx 4, or is troubleshooting htmx behavior — requests that aren't firing, swaps that aren't happening, events that aren't triggering, inheritance that stopped working, or any unexpected htmx behavior. Trigger on mentions of htmx, `hx-get`/`hx-post`/`hx-trigger`/`hx-target`/`hx-swap`/`hx-status`/`hx-partial`/`hx-swap-oob`, "hypermedia" UIs that return HTML instead of JSON, or files containing `hx-*` attributes.
---

# htmx 4

htmx lets any HTML element issue an HTTP request and swap the response into the
DOM. The server returns **HTML fragments, not JSON** — that is the whole model,
and nearly every htmx mistake is a departure from it.

This skill targets **htmx 4** (bundled reference version `{{VERSION}}`). htmx 4 uses
`fetch()` rather than `XMLHttpRequest`, and its API differs from htmx 2 in ways
that break code silently — most notably **attribute inheritance now requires the
`:inherited` modifier** on the parent attribute. If the user's version is
unstated and the answer depends on it, ask before answering.

## Which reference to read

Read the relevant file **before** writing or diagnosing htmx code; don't answer
htmx-4 specifics from memory, since much of what's widely known describes htmx 2.

| Situation | Read |
|-----------|------|
| Writing or reviewing htmx markup; designing the endpoints behind it; questions about attributes, triggers, targets, swaps, events, headers, config, extensions, or UI patterns | `htmx-guidance.md` |
| Something isn't working: no request, no swap, no event, inheritance broken, wrong response handling, extension not registering | `htmx-debugging.md` |
| Migrating an htmx 2 codebase to htmx 4 | `htmx-upgrade-from-htmx2.md` |
| Writing an htmx extension | `htmx-extension-authoring.md` |

Both guidance and debugging files end with an "Instructions for Claude" section —
follow it; those are the operative rules for generating and debugging code, not
background notes.

## Non-negotiables

These come up in nearly every task, so they're repeated here — details and
caveats live in the reference files:

- Endpoints return **HTML fragments**, never JSON.
- Any attribute on a parent meant for its children needs the **`:inherited`**
  modifier.
- htmx 4 **swaps every response** except `204` and `304` by default; use
  `hx-status` (e.g. `hx-status:422` for validation errors) to vary that.
- Pair HTML with a description of **what the server should return** — markup
  alone is half an answer.
- Use **morph** swaps when form/input state must survive the swap;
  `innerHTML`/`outerHTML` for clean replacement.
- Prefer **`<hx-partial>`** over `hx-swap-oob` for multi-region updates.
- GET and DELETE send no form data — add `hx-include="closest form"` when needed.
WRAPPER_EOF
}

usage() {
  cat <<'USAGE'
install-skills.sh — keep agent skills up to date from their source repos.

Usage:
  ./install-skills.sh              update everything to the latest upstream
  ./install-skills.sh --force      re-download and replace even if current
  ./install-skills.sh --list       show installed commit/version per skill
  ./install-skills.sh --help       this message

Notes:
  Each run clones the upstream repo (shallow, sparse) to learn the latest
  commit, then replaces the local copy only when that commit differs — or
  always, with --force. Replacement is wholesale, so upstream deletions
  propagate.

  A pre-existing real directory in ~/.claude/skills (rather than a symlink) is
  moved to ~/.claude/skill-backups before being adopted into the store. Backups
  are deliberately kept OUT of ~/.claude/skills, where they would be loaded as
  a second, stale copy of the skill.

Vendored skills:
  For upstream projects that publish reference docs but no SKILL.md (htmx), the
  reference files come from upstream and the SKILL.md wrapper is embedded in
  this script. --force rewrites the wrapper; a normal run leaves local edits to
  it alone.

Plugins:
  Entries in PLUGINS are installed with the `claude` CLI from their own
  marketplace, keeping the <plugin>:<skill> namespace. If a plugin is already
  installed from a DIFFERENT marketplace, the script says so and stops rather
  than creating two copies of every skill.

Env overrides:
  SKILLS_STORE    (default ~/.agents/skills)
  CLAUDE_SKILLS   (default ~/.claude/skills)
  SKILL_BACKUPS   (default ~/.claude/skill-backups)
  SKILL_META_DIR  (default ~/.agents/.install-meta)
USAGE
}

FORCE=0
LIST_ONLY=0
for arg in "$@"; do
  case "$arg" in
    -f|--force) FORCE=1 ;;
    -l|--list)  LIST_ONLY=1 ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "unknown option: $arg (try --help)" >&2; exit 2 ;;
  esac
done

command -v git >/dev/null || { echo "git is required" >&2; exit 1; }

info() { printf '  %s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }

recorded_commit() {
  local f="$META_DIR/$1.commit"
  [[ -f "$f" ]] && cat "$f" || true
}

# version: "x.y.z" from the SKILL.md frontmatter, if the skill declares one.
skill_version() {
  local f="$1/SKILL.md"
  [[ -f "$f" ]] || return 0
  sed -n 's/^[[:space:]]*version:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "$f" | head -1
}

# "latest:<glob>" -> highest matching release tag; anything else passes through.
resolve_ref() {
  local repo="$1" spec="$2"
  case "$spec" in
    latest:*)
      git ls-remote --tags --refs "$repo" "${spec#latest:}" 2>/dev/null \
        | awk -F/ '{print $NF}' | grep -v -- '-' | sort -V | tail -1
      ;;
    *) printf '%s\n' "$spec" ;;
  esac
}

# Point ~/.claude/skills/<name> at the store copy, preserving anything that is
# already a real directory there.
link_skill() {
  local name="$1" dest="$2"
  local link="$CLAUDE_SKILLS/$name"
  mkdir -p "$CLAUDE_SKILLS"
  if [[ -e "$link" && ! -L "$link" ]]; then
    # Keep backups out of $CLAUDE_SKILLS — anything left there loads as a
    # second, stale copy of the skill.
    local backup="$SKILL_BACKUPS/$name.bak-$(date +%Y%m%d%H%M%S)"
    mkdir -p "$SKILL_BACKUPS"
    mv "$link" "$backup"
    info "backed up pre-existing directory to $backup"
  fi
  ln -sfn "$dest" "$link"
}

updated=0
unchanged=0
failed=0

install_skill() {
  local name="$1" repo="$2" subpath="$3" ref="$4"
  local dest="$SKILLS_STORE/$name"

  printf '→ %s\n' "$name"

  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/skill-$name.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  local -a clone_args=(--quiet --depth 1 --filter=blob:none --sparse)
  [[ -n "$ref" && "$ref" != "HEAD" ]] && clone_args+=(--branch "$ref")
  if ! git clone "${clone_args[@]}" "$repo" "$tmp/repo" 2>"$tmp/err"; then
    echo "  ✗ clone failed: $(tr -d '\n' <"$tmp/err")" >&2
    failed=$((failed + 1))
    return 0
  fi
  git -C "$tmp/repo" sparse-checkout set --no-cone "$subpath" >/dev/null

  if [[ ! -f "$tmp/repo/$subpath/SKILL.md" ]]; then
    echo "  ✗ $subpath/SKILL.md not found in $repo" >&2
    failed=$((failed + 1))
    return 0
  fi

  local new_commit old_commit
  new_commit="$(git -C "$tmp/repo" rev-parse --short HEAD)"
  old_commit="$(recorded_commit "$name")"

  if [[ -d "$dest" && "$new_commit" == "$old_commit" && $FORCE -eq 0 ]]; then
    ok "up to date at $new_commit$(v=$(skill_version "$dest"); [[ -n $v ]] && echo " (v$v)")"
    unchanged=$((unchanged + 1))
  else
    local old_version new_version
    old_version="$(skill_version "$dest")"
    new_version="$(skill_version "$tmp/repo/$subpath")"

    mkdir -p "$SKILLS_STORE" "$META_DIR"
    rm -rf "$dest"                       # wholesale replace: upstream deletions propagate
    cp -R "$tmp/repo/$subpath" "$dest"
    rm -rf "$dest/.git"
    printf '%s\n' "$new_commit" >"$META_DIR/$name.commit"

    local what="$new_commit"
    [[ -n "$old_commit" && "$old_commit" != "$new_commit" ]] && what="$old_commit → $new_commit"
    [[ -n "$new_version" ]] && {
      if [[ -n "$old_version" && "$old_version" != "$new_version" ]]; then
        what="$what (v$old_version → v$new_version)"
      else
        what="$what (v$new_version)"
      fi
    }
    ok "installed $what"
    updated=$((updated + 1))
  fi

  link_skill "$name" "$dest"
}

install_vendored() {
  local name="$1" repo="$2" subpath="$3" refspec="$4"
  local dest="$SKILLS_STORE/$name"

  printf '→ %s (vendored)\n' "$name"

  local ref
  ref="$(resolve_ref "$repo" "$refspec")"
  if [[ -z "$ref" ]]; then
    echo "  ✗ no tag matching '${refspec#latest:}' in $repo" >&2
    failed=$((failed + 1))
    return 0
  fi

  local old_ref
  old_ref="$(recorded_commit "$name")"
  if [[ -d "$dest" && "$ref" == "$old_ref" && $FORCE -eq 0 ]]; then
    ok "up to date at $ref"
    unchanged=$((unchanged + 1))
    link_skill "$name" "$dest"
    return 0
  fi

  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/skill-$name.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  if ! git clone --quiet --depth 1 --branch "$ref" --filter=blob:none --sparse \
        "$repo" "$tmp/repo" 2>"$tmp/err"; then
    echo "  ✗ clone failed: $(tr -d '\n' <"$tmp/err")" >&2
    failed=$((failed + 1))
    return 0
  fi
  git -C "$tmp/repo" sparse-checkout set --no-cone "$subpath" >/dev/null

  if [[ ! -d "$tmp/repo/$subpath" ]]; then
    echo "  ✗ $subpath not found in $repo at $ref" >&2
    failed=$((failed + 1))
    return 0
  fi

  mkdir -p "$dest" "$META_DIR"
  # Drop previously vendored files so upstream deletions propagate, but keep
  # our SKILL.md wrapper.
  find "$dest" -type f ! -name SKILL.md -delete 2>/dev/null || true
  cp -R "$tmp/repo/$subpath/." "$dest/"
  rm -rf "$dest/.git"
  printf '%s\n' "$ref" >"$dest/.version"

  if [[ ! -f "$dest/SKILL.md" || $FORCE -eq 1 ]]; then
    if declare -f "wrapper_$name" >/dev/null; then
      "wrapper_$name" | sed "s/{{VERSION}}/$ref/g" >"$dest/SKILL.md"
      info "wrote SKILL.md wrapper ($ref)"
    else
      echo "  ! no wrapper_$name function — skill has no SKILL.md" >&2
    fi
  fi

  printf '%s\n' "$ref" >"$META_DIR/$name.commit"
  local what="$ref"
  [[ -n "$old_ref" && "$old_ref" != "$ref" ]] && what="$old_ref → $ref"
  ok "vendored $(find "$dest" -type f ! -name SKILL.md ! -name .version | wc -l | tr -d ' ') file(s) @ $what"
  updated=$((updated + 1))

  link_skill "$name" "$dest"
}

# Marketplaces and plugins are managed by the `claude` CLI. Skipped (with a
# warning, not an error) when the CLI is not on PATH — e.g. a bare new machine
# where the skills store is being seeded before Claude Code is installed.
install_plugins() {
  [[ ${#PLUGINS[@]} -gt 0 ]] || return 0

  if ! command -v claude >/dev/null; then
    printf '\n! claude CLI not found — skipping %d plugin(s). Re-run after installing Claude Code.\n' \
      "${#PLUGINS[@]}" >&2
    return 0
  fi

  local installed marketplaces
  marketplaces="$(claude plugin marketplace list 2>/dev/null || true)"
  installed="$(claude plugin list 2>/dev/null || true)"

  local entry plugin market source
  for entry in ${PLUGINS[@]+"${PLUGINS[@]}"}; do
    IFS='|' read -r plugin market source <<<"$entry"
    printf '→ %s@%s (plugin)\n' "$plugin" "$market"

    if ! grep -q "^[[:space:]]*❯[[:space:]]*$market$" <<<"$marketplaces"; then
      if claude plugin marketplace add "$source" >/dev/null 2>&1; then
        ok "added marketplace $market ($source)"
      else
        echo "  ✗ could not add marketplace $source" >&2
        failed=$((failed + 1))
        continue
      fi
    else
      claude plugin marketplace update "$market" >/dev/null 2>&1 || true
      info "marketplace $market refreshed"
    fi

    if grep -q "$plugin@$market" <<<"$installed"; then
      claude plugin update "$plugin" 2>&1 | sed 's/^/    /' | tail -1
      unchanged=$((unchanged + 1))
    elif grep -q "$plugin@" <<<"$installed"; then
      echo "  ! $plugin is installed from a different marketplace." >&2
      echo "    Run: claude plugin uninstall $plugin@<that marketplace>" >&2
      echo "    then re-run this script to install it from $market." >&2
      failed=$((failed + 1))
    else
      if claude plugin install "$plugin@$market" >/dev/null 2>&1; then
        ok "installed $plugin@$market"
        updated=$((updated + 1))
      else
        echo "  ✗ could not install $plugin@$market" >&2
        failed=$((failed + 1))
      fi
    fi
  done
}

if [[ $LIST_ONLY -eq 1 ]]; then
  printf '%-24s %-10s %-10s %s\n' SKILL COMMIT VERSION SOURCE
  for entry in ${SKILLS[@]+"${SKILLS[@]}"}; do
    IFS='|' read -r name repo _ _ <<<"$entry"
    c="$(recorded_commit "$name")"; [[ -n "$c" ]] || c="-"
    v="$(skill_version "$SKILLS_STORE/$name")"; [[ -n "$v" ]] || v="-"
    [[ -e "$SKILLS_STORE/$name" ]] || { c="not installed"; v="-"; }
    printf '%-24s %-10s %-10s %s\n' "$name" "$c" "$v" "${repo#https://github.com/}"
  done
  for entry in ${VENDORED[@]+"${VENDORED[@]}"}; do
    IFS='|' read -r name repo _ _ <<<"$entry"
    c="$(recorded_commit "$name")"; [[ -n "$c" ]] || c="-"
    printf '%-24s %-10s %-10s %s\n' "$name" "vendored" "$c" "${repo#https://github.com/}"
  done
  for entry in ${PLUGINS[@]+"${PLUGINS[@]}"}; do
    IFS='|' read -r plugin market source <<<"$entry"
    v="$(claude plugin list 2>/dev/null | grep -A2 "$plugin@$market" | sed -n 's/.*Version:[[:space:]]*//p' | head -1)"
    [[ -n "$v" ]] || v="-"
    printf '%-24s %-10s %-10s %s\n' "$plugin" "plugin" "$v" "$source (marketplace)"
  done
  exit 0
fi

for entry in ${SKILLS[@]+"${SKILLS[@]}"}; do
  IFS='|' read -r name repo subpath ref <<<"$entry"
  install_skill "$name" "$repo" "$subpath" "$ref"
done

for entry in ${VENDORED[@]+"${VENDORED[@]}"}; do
  IFS='|' read -r name repo subpath ref <<<"$entry"
  install_vendored "$name" "$repo" "$subpath" "$ref"
done

install_plugins

printf '\n%d updated, %d already current, %d failed.\n' "$updated" "$unchanged" "$failed"
[[ $updated -gt 0 ]] && printf 'Restart Claude Code to pick up changed skills.\n'
exit $(( failed > 0 ? 1 : 0 ))
