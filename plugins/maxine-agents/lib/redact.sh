# shellcheck shell=bash
# lib/redact.sh -- the ONE redaction deny-list and scanner: nothing about a private repository may reach a public
# one. Shared by hooks/guard-redact.sh (PreToolUse Bash: gh writes, git commit, git push), hooks/sync-shared-memory.sh,
# scripts/redact.sh (--check/--apply), scripts/devloop-doctor.sh and the repo-level release tool, so cleanup and
# enforcement cannot disagree. Contract and decisions: docs/redaction.md. SOURCED, not executed: no `set -e`/`set -u`.
# bash-3.2 safe, no process substitution. The matcher is a perl program; with no perl a scan cannot run and callers fail closed.
# Deny-list (devloop_redact_entries, TAB-separated): slug <owner> <name> <ci>; word <token>; prefix <P> (a card id: P + digits);
# path <abs> (a private checkout). Sources, all over REST: the private repos `gh api user/repos?visibility=private` lists (or
# orgs/<o>/repos per redact.owners), cached per machine; redact.terms / redact.cardPrefixes of the session and of every registered
# (repos.list) private repo; the per-machine extras file (redact-extras.txt); registered private checkouts.
# A repository name is DISTINCTIVE (matched bare, any case) when it holds `-`, `_`, `.` or a digit and has 4+ characters; any other
# name matches only as `owner/name` or in a URL. State: ${MAXINE_AGENTS_REDACT_HOME:-$HOME/.claude/maxine-agents}; seams MAXINE_AGENTS_REDACT_GH.

if [ -n "${__MAXINE_AGENTS_REDACT_SH_SOURCED:-}" ]; then return 0 2>/dev/null || true; fi
__MAXINE_AGENTS_REDACT_SH_SOURCED=1

_redact_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# shellcheck source=/dev/null
command -v devloop_config >/dev/null 2>&1 || . "$_redact_lib_dir/config.sh"
# shellcheck source=/dev/null
. "$_redact_lib_dir/bounded.sh"
# shellcheck source=/dev/null
. "$_redact_lib_dir/origin-slug.sh"
# shellcheck source=/dev/null
. "$_redact_lib_dir/home-dir.sh"

# resolved once at source time: callers run these inside $( ), where a per-call lookup would repeat its note
_redact_home_dir=${MAXINE_AGENTS_REDACT_HOME:-}
[ -n "$_redact_home_dir" ] || devloop_home_dir_into _redact_home_dir
_redact_home() { printf '%s' "$_redact_home_dir"; }
_redact_state() { printf '%s/redact' "$(_redact_home)"; }
_redact_gh() { printf '%s' "${MAXINE_AGENTS_REDACT_GH:-gh}"; }
_redact_now() { date +%s; }
_redact_lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

# _redact_json_strings -- the string items of a JSON array on stdin, one per line (spaces and
# commas inside an item kept)
_redact_json_strings() {
    if command -v perl >/dev/null 2>&1; then
        perl -ne 'while (/"((?:[^"\\]|\\.)*)"/g) { my $v = $1; $v =~ s/\\(.)/$1/g; print "$v\n" if length $v }'
    else
        tr -d '[]"' | tr ',' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' || true
    fi
}

# _redact_list <dotted.key> -- a config array as one item per line
# devloop-config-key: redact.owners redact.terms redact.cardPrefixes
_redact_list() {
    devloop_config "$1" '[]' 2>/dev/null | _redact_json_strings
}

# _redact_num_file <file> -- the epoch stored in <file>, 0 when absent or not a number
_redact_num_file() {
    local v
    v=$(head -1 "$1" 2>/dev/null | tr -d ' \r\n')
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    printf '%s' "$v"
}

# _redact_put <file> <content> -- write atomically beside <file> (mktemp + mv)
_redact_put() {
    local t
    t=$(mktemp "$1.XXXXXX" 2>/dev/null) || return 1
    printf '%s' "$2" > "$t" 2>/dev/null && mv -f "$t" "$1" 2>/dev/null && return 0
    rm -f "$t"
    return 1
}

_redact_valid_slugs() { grep -E '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' 2>/dev/null || true; }

# _redact_pages <endpoint> [-f k=v...] -- every page of a REST repo list, `full_name` per line.
# Explicit pages (never --paginate: its Link URLs are numeric-ID paths a cloud proxy refuses).
# rc 0 only when every page answered.
_redact_pages() {
    local ep="$1" gh p=1 out n
    shift
    gh=$(_redact_gh)
    while [ "$p" -le 50 ]; do
        out=$(devloop_bounded 20 "$gh" api -X GET "$ep" "$@" -f per_page=100 -f page="$p" --jq '.[].full_name' </dev/null 2>/dev/null) || return 1
        [ -n "$out" ] && printf '%s\n' "$out"
        n=$(printf '%s' "$out" | grep -c . 2>/dev/null)
        [ "${n:-0}" -lt 100 ] && return 0
        p=$((p + 1))
    done
    return 0
}

# devloop_redact_known -- rc 0 when the list is known: one full fetch ever succeeded, or the extras file exists.
devloop_redact_known() {
    [ "$(_redact_num_file "$(_redact_state)/private-repos.at")" -gt 0 ] && return 0
    [ -f "$(_redact_home)/redact-extras.txt" ]
}

# devloop_redact_refresh [--force] -- refresh the private list when due (bounded); rc 0.
devloop_redact_refresh() {
    local force="${1:-}" st now at tried gh owners o out new old ok=1 lo
    st=$(_redact_state)
    mkdir -p "$st" 2>/dev/null || return 0
    now=$(_redact_now)
    at=$(_redact_num_file "$st/private-repos.at")
    tried=$(_redact_num_file "$st/private-repos.tried")
    if [ "$force" != "--force" ]; then
        [ $((now - at)) -lt 86400 ] && return 0
        [ $((now - tried)) -lt 3600 ] && return 0
    fi
    _redact_put "$st/private-repos.tried" "$now
" || true
    gh=$(_redact_gh)
    command -v "$gh" >/dev/null 2>&1 || return 0
    owners=$(_redact_list redact.owners)
    new=""
    if [ -z "$owners" ]; then
        out=$(_redact_pages user/repos -f visibility=private) || ok=0
        new=$(printf '%s\n' "$out" | _redact_valid_slugs)
    else
        while IFS= read -r o; do
            [ -n "$o" ] || continue
            if ! out=$(_redact_pages "orgs/$o/repos" -f type=private); then
                # a user, not an organisation: the signed-in account's private repos it owns
                lo=$(_redact_lower "$o")
                out=$(_redact_pages user/repos -f visibility=private) || ok=0
                out=$(printf '%s\n' "$out" | awk -F/ -v o="$lo" 'tolower($1) == o')
            fi
            out=$(printf '%s\n' "$out" | _redact_valid_slugs)
            [ -n "$out" ] && new="${new}${out}
"
        done <<EOF
$owners
EOF
    fi
    old=$(cat "$st/private-repos.txt" 2>/dev/null)
    if [ "$ok" -eq 1 ]; then
        # from the first write on, a refresh that is cut leaves half a new list: with no record of a try and the stamp
        # written last, the next command does it again
        rm -f "$st/private-repos.tried"
        if [ -n "$new" ] || [ -z "$old" ]; then
            _redact_put "$st/private-repos.txt" "$(printf '%s\n' "$new" | grep -v '^$' | sort -u)
" || return 0
        fi
        _redact_paths "$st"
        # an empty answer never empties a list we had; the fetch itself still answered
        _redact_put "$st/private-repos.at" "$now
" || true
    elif [ -n "$new" ]; then
        # a partial failure only ever ADDS: the union keeps every name the last list had
        _redact_put "$st/private-repos.txt" "$(printf '%s\n%s\n' "$old" "$new" | grep -v '^$' | sort -u)
" || true
    fi
    return 0
}

# _redact_paths <state-dir> -- the checkouts, worktrees and committed redact extras of the
# registered repos whose origin is private
_redact_paths() {
    local st="$1" list p url slug paths="" wt extras="" cfg k v
    list="${MAXINE_AGENTS_REPOS_LIST:-$(_redact_home)/repos.list}"
    if [ -f "$list" ]; then
        while IFS= read -r p; do
            case "$p" in /*) ;; *) continue ;; esac
            [ -d "$p" ] || continue
            url=$(git -C "$p" config --get remote.origin.url 2>/dev/null) || continue
            slug=$(devloop_origin_slug_parse "$url" 2>/dev/null) || continue
            _redact_listed_private "$slug" || continue
            paths="${paths}${p}
"
            wt=$(git -C "$p" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
            [ -n "$wt" ] && paths="${paths}${wt}
"
            # the repo's committed config: its own card prefixes and redact extras (a public
            # consumer must not commit them, so they come from here)
            cfg=$(git -C "$p" show HEAD:.claude/maxine-agents.json 2>/dev/null) || cfg=$(git -C "$p" show HEAD:.claude/dev-loop.json 2>/dev/null) || cfg=""
            [ -n "$cfg" ] || continue
            for k in cardPrefixes redact.cardPrefixes redact.terms; do
                while IFS= read -r v; do
                    [ -n "$v" ] || continue
                    case "$k" in redact.terms) extras="${extras}term	${v}
" ;; *) extras="${extras}prefix	${v}
" ;; esac
                done <<EOF
$(_devloop_getpath "$cfg" "$k" 2>/dev/null | _redact_json_strings)
EOF
            done
        done < "$list"
    fi
    _redact_put "$st/private-paths.txt" "$(printf '%s' "$paths" | grep -v '^$' | sort -u)
" || true
    _redact_put "$st/private-extras.txt" "$(printf '%s' "$extras" | grep -v '^$' | sort -u)
" || true
}

# _redact_extras -- the per-machine extras file, as `<kind>\t<value>` lines
_redact_extras() {
    local f line k v
    f="$(_redact_home)/redact-extras.txt"
    [ -f "$f" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(printf '%s' "$line" | sed -e 's/[[:space:]]*#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        [ -n "$line" ] || continue
        case "$line" in
            term:*|prefix:*|path:*|repo:*|allow:*) k="${line%%:*}"; v="${line#*:}" ;;
            *) k=term; v="$line" ;;
        esac
        [ -n "$v" ] && printf '%s\t%s\n' "$k" "$v"
    done < "$f"
}

# _redact_listed_private <slug> -- rc 0 when the cached list (or a repo: extra) names <slug>.
# Only a github.com host is dropped: `other.host/o/r` is never the listed `o/r`.
_redact_listed_private() {
    local s st list nl='
'
    s=$(_redact_lower "$1")
    s="${s#github.com/}"
    st=$(_redact_state)
    case "$s" in */*/*) ;; *)
        # matched in the shell, never `tr | grep -q`: grep leaves at the match, and under a caller's pipefail a list
        # longer than a pipe holds then reads as "not listed"
        if [ -f "$st/private-repos.txt" ]; then
            list=$(tr 'A-Z' 'a-z' < "$st/private-repos.txt")
            case "$nl$list$nl" in *"$nl$s$nl"*) return 0 ;; esac
        fi
        ;;
    esac
    _redact_extras | awk -F '\t' '$1 == "repo" { s = tolower($2); sub(/^github\.com\//, "", s); print s }' | grep -qxF -- "$s"
}

_redact_distinctive() {
    case "$1" in *[-_.0-9]*) [ "${#1}" -ge 4 ] ;; *) return 1 ;; esac
}

# devloop_redact_entries -- print the compiled deny-list (refreshing first).
devloop_redact_entries() {
    local st slugs extras allow s o n ci t
    devloop_redact_refresh
    st=$(_redact_state)
    extras=$(_redact_extras; cat "$st/private-extras.txt" 2>/dev/null)
    allow=$(printf '%s\n' "$extras" | awk -F '\t' '$1 == "allow" { print tolower($2) }')
    _redact_allowed() { [ -n "$allow" ] && printf '%s\n' "$allow" | grep -qxF -- "$(_redact_lower "$1")"; }
    slugs=$(
        cat "$st/private-repos.txt" 2>/dev/null
        printf '%s\n' "$extras" | awk -F '\t' '$1 == "repo" { print $2 }'
    )
    while IFS= read -r s; do
        case "$s" in */*/*) s="${s#*/}" ;; esac
        case "$s" in */*) ;; *) continue ;; esac
        o="${s%%/*}"; n="${s#*/}"
        [ -n "$o" ] && [ -n "$n" ] || continue
        _redact_allowed "$n" && continue
        _redact_allowed "$s" && continue
        ci=0
        if _redact_distinctive "$n"; then
            ci=1
            printf 'word\t%s\n' "$n"
        fi
        printf 'slug\t%s\t%s\t%s\n' "$o" "$n" "$ci"
    done <<EOF
$slugs
EOF
    {
        _redact_list redact.terms
        printf '%s\n' "$extras" | awk -F '\t' '$1 == "term" { print $2 }'
    } | sort -u | while IFS= read -r t; do
        [ -n "$t" ] || continue
        _redact_allowed "$t" && continue
        printf 'word\t%s\n' "$t"
    done
    {
        _redact_list redact.cardPrefixes
        printf '%s\n' "$extras" | awk -F '\t' '$1 == "prefix" { print $2 }'
    } | sort -u | while IFS= read -r t; do
        case "$t" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
        _redact_allowed "$t" && continue
        printf 'prefix\t%s\n' "$t"
    done
    {
        cat "$st/private-paths.txt" 2>/dev/null
        printf '%s\n' "$extras" | awk -F '\t' '$1 == "path" { print $2 }'
    } | sort -u | while IFS= read -r t; do
        case "$t" in /?*) ;; *) continue ;; esac
        printf 'path\t%s\n' "$t"
    done
    return 0
}

# The matcher. argv: <entries> <mode text|msg|diff|apply> <label> <file>. One combined regex;
# prints `<location>\t<token>` per hit (exit 1), nothing (exit 0); 3 on unreadable input.
# (read, not $(cat <<...): bash 3.2 scans a heredoc body inside $( ) for quotes and parentheses)
IFS= read -r -d '' _DL_REDACT_PERL <<'PERL' || :
use strict; use warnings;
my ($entries, $mode, $label, $file) = @ARGV;
open(my $e, '<', $entries) or exit 3;
my @re;
while (my $l = <$e>) {
    chomp $l;
    my @f = split /\t/, $l, -1;
    next unless @f >= 2 && length $f[1];
    if ($f[0] eq 'slug' && @f >= 4 && length $f[2]) {
        my $n = $f[3] ? "(?i:\Q$f[2]\E)" : "\Q$f[2]\E";
        push @re, "(?<![A-Za-z0-9_.-])(?i:\Q$f[1]\E)/$n(?![A-Za-z0-9_-])";
    } elsif ($f[0] eq 'word') {
        push @re, "(?<![A-Za-z0-9_-])(?i:\Q$f[1]\E)(?![A-Za-z0-9_-])";
    } elsif ($f[0] eq 'prefix') {
        push @re, "(?<![A-Za-z0-9_])\Q$f[1]\E[0-9]+(?![A-Za-z0-9_])";
    } elsif ($f[0] eq 'path') {
        my $p = $f[1]; $p =~ s{/+$}{};
        push @re, "\Q$p\E(?![A-Za-z0-9_.-])" if length $p;
    }
}
close $e;
exit 0 unless @re;
my $all = join('|', @re);
my $rx = qr/$all/;
my $in;
if ($file eq '-') { $in = \*STDIN } else { open($in, '<', $file) or exit 3 }
binmode $in;
my $hits = 0;
sub scan { my ($where, $t) = @_; while ($t =~ /$rx/g) { print "$where\t$&\n"; $hits++; } }
if ($mode eq 'apply') {
    local $/; my $t = <$in>; close $in; $t = '' unless defined $t;
    my $n = ($t =~ s/$rx/[redacted]/g);
    if ($n) { open(my $o, '>', $file) or exit 3; binmode $o; print $o $t; close $o or exit 3; }
    print "$label\t$n\n";
    exit 0;
}
if ($mode eq 'msg') {
    local $/ = "\0";
    while (my $r = <$in>) {
        chomp $r;
        next unless length $r;
        my ($sha, $body) = split /\n/, $r, 2;
        $sha = substr($sha // '', 0, 7);
        my $ln = 0;
        for my $line (split /\n/, $body // '') { $ln++; scan("commit $sha message:$ln", $line); }
    }
    exit($hits ? 1 : 0);
}
if ($mode eq 'diff') {
    my ($commit, $path, $ln, $old, $new) = ('', '', 0, 0, 0);
    while (my $line = <$in>) {
        chomp $line;
        my $pre = $commit ne '' ? "commit $commit " : '';
        if ($old > 0 || $new > 0) {
            my $c = substr($line, 0, 1);
            if ($c eq '+') { scan("$pre$path:$ln", substr($line, 1)); $ln++; $new--; next; }
            if ($c eq '-') { $old--; next; }
            if ($c eq ' ') { $ln++; $old--; $new--; next; }
            if ($c eq '\\') { next; }
            ($old, $new) = (0, 0);
        }
        if ($line =~ /^\0([0-9a-f]{7,40})$/) { $commit = substr($1, 0, 7); next; }
        if ($line =~ /^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/) {
            ($old, $ln, $new) = (defined $1 ? $1 : 1, $2, defined $3 ? $3 : 1); next;
        }
        if ($line =~ m{^diff --git (?:"?a/)?(.*?)"? (?:"?b/)(.*?)"?$}) {
            # an empty new file has no +++ line: its path is only here
            $path = $2; scan("${pre}path $2", $2) if $2 ne $1; scan("${pre}path $1", $1); next;
        }
        if ($line =~ /^(?:\+\+\+ |rename to |copy to )(.*)$/) {
            my $p = $1; $p =~ s/^"(.*)"$/$1/; $p =~ s{^b/}{};
            next if $p eq '/dev/null';
            $path = $p; next;
        }
    }
    exit($hits ? 1 : 0);
}
while (my $line = <$in>) { chomp $line; scan("$label:$.", $line); }
exit($hits ? 1 : 0);
PERL

# devloop_redact_scan <entries> <mode> <label> <file> -- mode text | msg (`git log --format='%x00%H%n%B'`) | diff (`git diff` / `git log -p --format='%x00%H'`, which labels the commits:
# added lines and every new path). Prints `<location>\t<token>` per hit; rc 0 none, 1 hits, 3 cannot scan (no perl, bad input).
devloop_redact_scan() {
    command -v perl >/dev/null 2>&1 || return 3
    [ -n "${_DL_REDACT_PERL:-}" ] || return 3
    perl -e "$_DL_REDACT_PERL" "$1" "$2" "$3" "$4"
}

# devloop_redact_apply <entries> <file> -- rewrite every hit to [redacted], print `<file>\t<count>`.
devloop_redact_apply() {
    command -v perl >/dev/null 2>&1 || return 3
    [ -n "${_DL_REDACT_PERL:-}" ] || return 3
    perl -e "$_DL_REDACT_PERL" "$1" apply "$2" "$2"
}

# devloop_redact_visibility <slug> -- print public|private|unknown (`gh api repos/<slug>`; 24 h for an answer, 10 min for unknown; when gh
# cannot answer a stale `public` stands and a stale `private` becomes unknown). INTERNAL and `local:<path>` count as private.
devloop_redact_visibility() {
    local slug key st now line v="" ts=0 out gh host path
    slug="$1"
    case "$slug" in local:*) printf 'private'; return 0 ;; esac
    key=$(_redact_lower "$slug")
    key="${key#github.com/}"
    case "$key" in ''|\?*) printf 'unknown'; return 0 ;; esac
    case "$key" in */*/*/*|*[!a-z0-9_./-]*) printf 'unknown'; return 0 ;; */*) ;; *) printf 'unknown'; return 0 ;; esac
    if _redact_listed_private "$key"; then printf 'private'; return 0; fi
    st=$(_redact_state)
    now=$(_redact_now)
    if [ -f "$st/visibility.tsv" ]; then
        line=$(awk -F '\t' -v k="$key" '$1 == k { l = $0 } END { if (l != "") print l }' "$st/visibility.tsv" 2>/dev/null)
        if [ -n "$line" ]; then
            v=$(printf '%s' "$line" | cut -f2); ts=$(printf '%s' "$line" | cut -f3)
            case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
            # fresh-only (the marketplace leg of the pin verdict): a cached
            # `public` is never trusted -- gh is asked every time; a cached `private` or
            # `unknown` still answers, since both refuse the pin and spare a 10 s wait
            case "$v" in
                public) [ -z "${_REDACT_FRESH_ONLY:-}" ] && [ $((now - ts)) -lt 86400 ] && { printf 'public'; return 0; } ;;
                private) [ $((now - ts)) -lt 86400 ] && { printf 'private'; return 0; } ;;
                unknown) [ $((now - ts)) -lt 600 ] && { printf 'unknown'; return 0; } ;;
            esac
        fi
    fi
    gh=$(_redact_gh)
    out=""
    if command -v "$gh" >/dev/null 2>&1; then
        case "$key" in
            */*/*) host="${key%%/*}"; path="${key#*/}"
                out=$(devloop_bounded 10 "$gh" api --hostname "$host" "repos/$path" --jq .visibility </dev/null 2>/dev/null) || out="" ;;
            *) out=$(devloop_bounded 10 "$gh" api "repos/$key" --jq .visibility </dev/null 2>/dev/null) || out="" ;;
        esac
    fi
    case "$(printf '%s' "$out" | tr -d ' \r\n' | tr 'A-Z' 'a-z')" in
        public) v=public ;;
        private|internal) v=private ;;
        *)
            # no answer: a stale `public` still stands; a stale `private` is no longer proof.
            # Fresh-only: a stale `public` is no proof either -- it becomes `unknown`, cached
            # for the usual 600 s (so the row is replaced, never re-stamped as current)
            if [ -n "${_REDACT_FRESH_ONLY:-}" ]; then v=unknown; fi
            case "$v" in public) ;; *) v=unknown ;; esac
            ;;
    esac
    if mkdir -p "$st" 2>/dev/null; then
        _redact_put "$st/visibility.tsv" "$( { awk -F '\t' -v k="$key" '$1 != k' "$st/visibility.tsv" 2>/dev/null; printf '%s\t%s\t%s\n' "$key" "$v" "$now"; } )
" || true
    fi
    printf '%s' "$v"
}

# devloop_redact_all_private <slug>... -- rc 0 iff at least one slug and every one is private.
devloop_redact_all_private() {
    local s n=0
    for s in "$@"; do
        [ -n "$s" ] || continue
        n=$((n + 1))
        [ "$(devloop_redact_visibility "$s")" = "private" ] || return 1
    done
    [ "$n" -gt 0 ]
}

# _redact_url_target <url> -- a slug, `local:<url>`, or `?<url>`
_redact_url_target() {
    local slug
    case "$1" in
        /*|./*|../*|~*|file://*) printf 'local:%s\n' "$1"; return 0 ;;
    esac
    if slug=$(devloop_origin_slug_parse "$1" 2>/dev/null) && [ -n "$slug" ]; then
        printf '%s\n' "$slug"
    elif [ -d "$1" ]; then
        printf 'local:%s\n' "$1"
    else
        printf '?%s\n' "$1"
    fi
}

# devloop_redact_remote_slugs <dir> [remote] -- one line per remote (or the named one) and push URL: its slug, `local:<url>` for a path or
# file:// URL, `?<remote>` when it names no GitHub repository. Nothing without remotes.
devloop_redact_remote_slugs() {
    local dir="$1" want="${2:-}" r urls u remotes
    if [ -n "$want" ]; then
        remotes="$want"
    else
        remotes=$(git -C "$dir" remote 2>/dev/null) || return 0
    fi
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        urls=$(git -C "$dir" config --get-all "remote.$r.pushurl" 2>/dev/null) \
            || urls=$(git -C "$dir" config --get-all "remote.$r.url" 2>/dev/null) \
            || urls=""
        if [ -z "$urls" ]; then printf '?%s\n' "$r"; continue; fi
        while IFS= read -r u; do
            [ -n "$u" ] && _redact_url_target "$u"
        done <<EOF
$urls
EOF
    done <<EOF
$remotes
EOF
}

# --- the plugin pin: a public repository never names a private marketplace --------
# _redact_mp_from_json <name> <file> -- `github <slug>` or `directory <path>` for one marketplace
# entry of a settings-shaped JSON file (extraKnownMarketplaces or known_marketplaces.json)
_redact_mp_from_json() {
    [ -f "$2" ] || return 1
    local re
    re=$(printf '%s' "$1" | sed 's/[.]/\\./g')
    tr -d '\n\t ' < "$2" 2>/dev/null | grep -oE "\"$re\":\{\"source\":\{[^}]*\}" | head -1 | awk '
        {
            kind = ""; val = ""
            if (match($0, /"source":"(github|directory|git)"/)) { kind = substr($0, RSTART + 10, RLENGTH - 11) }
            if (kind == "github" && match($0, /"repo":"[^"]*"/)) { val = substr($0, RSTART + 8, RLENGTH - 9) }
            if (kind == "git" && match($0, /"url":"[^"]*"/)) { val = substr($0, RSTART + 7, RLENGTH - 8) }
            if (kind == "directory" && match($0, /"path":"[^"]*"/)) { val = substr($0, RSTART + 8, RLENGTH - 9) }
            if (val != "") print kind " " val
        }'
}

# devloop_redact_marketplace_repo <name> [settings.json...] -- the GitHub slug a plugin marketplace is fetched from: a `github` source's repo,
# or the origin of a `directory` source, read from the settings files' extraKnownMarketplaces, then known_marketplaces.json
# (MAXINE_AGENTS_KNOWN_MARKETPLACES_FILE overrides its path). Prints nothing, rc 1, when no source names one.
devloop_redact_marketplace_repo() {
    local name="$1" f ent kind val slug
    shift
    case "$name" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    for f in "$@" "${MAXINE_AGENTS_KNOWN_MARKETPLACES_FILE:-$HOME/.claude/plugins/known_marketplaces.json}"; do
        ent=$(_redact_mp_from_json "$name" "$f") || continue
        [ -n "$ent" ] || continue
        kind="${ent%% *}"; val="${ent#* }"
        case "$kind" in
            github) slug="$val" ;;
            git) slug=$(devloop_origin_slug_parse "$val" 2>/dev/null) || slug="" ;;
            directory) slug=$(devloop_redact_remote_slugs "$val" origin 2>/dev/null | head -1)
                case "$slug" in \?*|local:*) slug="" ;; esac ;;
        esac
        [ -n "$slug" ] && { printf '%s\n' "$slug"; return 0; }
    done
    return 1
}

# _redact_all_remote_targets <dir> -- every fetch AND push URL of every remote, as targets
# (slug, `local:<url>`, `?<url>`): the pin verdict judges where the repo is fetched from too.
# `git remote get-url` applies url.<base>.insteadOf / pushInsteadOf, so these are the URLs git
# really uses, not the raw config values.
_redact_all_remote_targets() {
    local r u
    git -C "$1" remote 2>/dev/null | while IFS= read -r r; do
        [ -n "$r" ] || continue
        # a remote git lists no URL for (a name such as `-x`, a broken entry) is unknown,
        # never skipped: skipping it could leave only private remotes to judge
        u=$( { git -C "$1" remote get-url --all "$r" 2>/dev/null; git -C "$1" remote get-url --push --all "$r" 2>/dev/null; } )
        if [ -z "$u" ]; then printf '?%s\n' "$r"; continue; fi
        printf '%s\n' "$u" | while IFS= read -r u; do [ -n "$u" ] && _redact_url_target "$u"; done
    done
}

# devloop_redact_pin_verdict <consumer-dir> <marketplace-slug> -- may a plugin pin naming that marketplace be written into the consumer?
# `allow` when the marketplace is public or every remote of the consumer is private; otherwise `waive:<reason>` (rc 1). Unknown counts as
# public for the consumer and not-public for the marketplace, so an answer gh cannot give never writes the pin; the marketplace leg never
# trusts a cached `public`, and no answer is cached as `unknown` for 600 s. Every fetch and push URL is judged as `git remote get-url`
# rewrites it; a local-path remote is unknown. A waive can outlast a failed lookup by up to 10 minutes, even once gh is back.
devloop_redact_pin_verdict() {
    local dir="$1" mp="$2" v slugs s n=0 allpriv=1
    case "$mp" in */*) ;; *) mp="" ;; esac
    case "$mp" in *..*|*[!A-Za-z0-9_./-]*) mp="" ;; esac
    if [ -n "$mp" ]; then
        # fresh answers only: a cached `public` gh can no longer confirm writes no pin
        # set inside the substitution's own subshell, so it can never outlive this call
        v=$(_REDACT_FRESH_ONLY=1; devloop_redact_visibility "$mp")
        [ "$v" = "public" ] && { printf 'allow'; return 0; }
    else
        v=unknown
    fi
    slugs=$(_redact_all_remote_targets "$dir")
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        n=$((n + 1))
        # a local path or a URL naming no GitHub repo is unknown here, never private: the
        # pin would leave with whatever that mirror pushes on to
        case "$s" in local:*|\?*) allpriv=0; break ;; esac
        [ "$(devloop_redact_visibility "$s")" = "private" ] || { allpriv=0; break; }
    done <<EOS
$slugs
EOS
    if [ "$n" -gt 0 ] && [ "$allpriv" -eq 1 ]; then printf 'allow'; return 0; fi
    case "$v" in
        private) printf 'waive:private marketplace' ;;
        *) printf 'waive:private marketplace (its visibility is unknown, so it counts as private)' ;;
    esac
    return 1
}
