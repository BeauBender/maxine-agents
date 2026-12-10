#!/bin/bash
# tests/check-report-status.sh -- LOOP194: no assertion reads a `$?` that a command substitution in its
# own arguments has already replaced.
#
# `report "... $(cmd)" $?` expands `$(cmd)` before it reads `$?`, so `$?` is cmd's status (nearly always
# 0) and the case passes whatever the test before it did. The fix is `r=$?; report "... $(cmd)" $r`.
# A perl scanner (quote-, `$(...)`-, `$((...))`- and comment-aware) reads every tracked *.sh and fails
# on any simple command that reads `$?` (or `${?...}`, in arithmetic too) after a `$(...)` or backtick
# -- later in the same word or anywhere after it in the same command (assignment prefixes included,
# which errs loud), in a subshell or substitution too. Heredoc bodies
# are skipped (a here-string is none), and `$((`/`((` is arithmetic only when `))` closes it. A file
# that ends with a quote, substitution or heredoc still open, or with a heredoc whose terminator never
# came, fails the scan as UNPARSED; and a known-bad line appended to every tracked file must be
# reported in each, so a lost state cannot hide the end of a file. Fixtures pin each shape.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-report-status.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

scan="$tmp/scan.pl"
cat > "$scan" <<'PERL'
use strict; use warnings;
# scan.pl <file>... -- print file:line of every simple command in which a `$?` (or `${?...}`) is read
# after a command substitution ($(...) or `...`) earlier in the same command: bash expands words left
# to right, so that `$?` is the substitution's status, not the previous command's (an assignment
# prefix such as `x=$(a) cmd $?` is flagged too, though bash reads that `$?` first: the loud side). Commands are
# split inside subshells and substitutions too, heredoc bodies are skipped, `$((` is arithmetic only
# when `))` closes it. A file that ends with a quote, substitution or heredoc still open was not
# understood: it is printed as UNPARSED and fails the scan -- a state lost up to the end of a file is
# never silent (one lost and regained mid-file can be). With SCAN_PROBE=1 it appends a known-bad line
# to each file instead and fails every file whose probe it does NOT report: a backstop for the same
# end-of-file guarantee.
my $bad = 0; my $probe = $ENV{SCAN_PROBE} ? "\n[ 1 = 2 ]; report \"probe \$(echo y)\" \$?\n" : "";
for my $f (@ARGV) {
    open my $fh, '<', $f or next; local $/; my $s = <$fh>; close $fh;
    $s .= $probe; my $hits = 0;
    my $n = length $s; my $line = 1;
    my @st;                                   # quoting/nesting contexts: ' " $' a ( p `
    my @fr = ({ buf => "", sub => 0, hit => 0, start => 1 });   # one command state per frame
    my @hd;                                   # pending heredocs: [word, strip-tabs]
    my @asub;                                 # per open arithmetic: 1 for $((...)) (a word), 0 for a ((...)) command
    my $subclose = -2;                        # index of the last `)` that closed a $(...) or $((...)): a `#` right after it is in the word
    my $cur = sub { $fr[$#fr] };
    my $end = sub {
        my $F = $cur->();
        if ($F->{hit}) { $hits++; my $t = $F->{buf}; $t =~ s/^\s+//; $t =~ s/\s+$//; $t =~ s/\n/\\n/g; print "$f:$F->{start}: " . substr($t, 0, 160) . "\n" unless $probe; $bad++ unless $probe }
        $F->{buf} = ""; $F->{sub} = 0; $F->{hit} = 0;
    };
    my $add = sub { my $F = $cur->(); $F->{start} = $line if $F->{buf} !~ /\S/ && $_[0] =~ /\S/; $F->{buf} .= $_[0] };
    # a new frame's first command reads the $? its parent left: after `"$(a)"`, `"$( echo $? )"` sees a's status
    my $tailrun = sub {   # the trailing run of `\` and `$` in the buffer: all that decides whether a `'` opens `$'`
        my $b = $cur->()->{buf}; my $k = length $b;
        $k-- while $k > 0 && substr($b, $k - 1, 1) =~ /[\\\$]/;
        return substr($b, $k);
    };
    my $open_frame = sub { push @fr, { buf => "", sub => ($_[0] || 0), hit => 0, start => $line } };
    my $close_frame = sub { $end->(); pop @fr if @fr > 1 };
    my $unparsed = 0;
    my $arith = sub {   # arith(<index>, <length of the opener>): `$((`/`((` closed by `))`
        my ($i, $o) = @_; my $d = 2;
        for (my $k = $i + $o; $k < $n; $k++) {
            my $ch = substr($s, $k, 1);
            if ($ch eq "(") { $d++ } elsif ($ch eq ")") { $d--; return substr($s, $k + 1, 1) eq ")" if $d == 1; return 0 if $d < 1 }
            elsif ($ch eq "\n" && $d <= 2) { return 0 }
        }
        return 0;
    };
    for (my $i = 0; $i < $n; $i++) {
        my $c = substr($s, $i, 1); my $c2 = substr($s, $i, 2); my $c3 = substr($s, $i, 3);
        my $top = @st ? $st[$#st] : "";
        my $quoted = ($top eq "'" || $top eq '"' || $top eq "\$'");
        if ($c eq "\n" && @hd && !$quoted) {      # skip the pending heredoc bodies
            $line++; my $p = $i + 1;
            while (@hd) {
                my ($w, $tabs) = @{ shift @hd }; my $found = 0;
                while ($p < $n) {
                    my $e = index($s, "\n", $p); $e = $n if $e < 0;
                    my $l = substr($s, $p, $e - $p); $p = $e + 1; $line++;
                    $l =~ s/^\t+// if $tabs;
                    if ($l eq $w) { $found = 1; last }
                }
                $unparsed = "a heredoc whose terminator '$w' never appears" unless $found;
            }
            $i = $p - 1;
            $end->() if $top ne "a";
            next;
        }
        if ($top eq "'") { $add->($c); pop @st if $c eq "'"; $line++ if $c eq "\n"; next }
        if ($top eq "\$'") { $add->($c); if ($c eq "\\") { $add->(substr($s, $i + 1, 1)); $i++ } elsif ($c eq "'") { pop @st } $line++ if $c eq "\n"; next }
        if ($c eq "\\") { $add->($c2); $line++ if substr($s, $i + 1, 1) eq "\n"; $i++; next }
        if ($c2 eq '$?' || substr($s, $i, 3) eq '${?') {   # in arithmetic too: `$(( $? ))` expands after
            my $F = $cur->(); $F->{hit} = 1 if $F->{sub};
            my $len = $c2 eq '$?' ? 2 : 3; $add->(substr($s, $i, $len)); $i += $len - 1; next }
        if ($top ne '"' && $top ne "a" && $c eq "#" && $subclose != $i - 1 && ($cur->()->{buf} eq "" || $cur->()->{buf} =~ /[\s;&|()]$/)) {
            my $j = index($s, "\n", $i); $j = $n if $j < 0; $i = $j - 1; next }
        if ($c3 eq "<<<") { $add->($c3); $i += 2; next }   # a here-string is no heredoc
        if ($top ne '"' && $top ne "a" && do { pos($s) = $i; 1 }
            && $s =~ /\G<<(-?)[ \t]*(?:(['"])([^'"\n]+)\2|\\?([A-Za-z0-9_.\-]+))/gc) {
            push @hd, [defined $3 ? $3 : $4, $1 eq "-"]; $add->($&); $i += length($&) - 1; next }
        if ($c3 eq '$((' && $arith->($i, 3)) { push @st, "a"; push @asub, 1; $add->($c3); $i += 2; next }
        if ($c2 eq '((' && $top ne "a" && $arith->($i, 2)) { push @st, "a"; push @asub, 0; $add->($c2); $i += 1; next }
        $line++ if $c eq "\n" && ($top eq "a" || $top eq "ap");
        if ($top eq "a") { $add->($c); if ($c2 eq "))") { pop @st; $add->(")"); $i++; $subclose = $i if pop @asub } elsif ($c eq "(") { push @st, "ap" } next }
        if ($top eq "ap") { $add->($c); if ($c eq ")") { pop @st } elsif ($c eq "(") { push @st, "ap" } next }
        if ($c2 eq '$(') { $add->($c2); my $p = $cur->()->{sub}; $cur->()->{sub} = 1; push @st, "("; $open_frame->($p); $i++; next }
        if ($c eq '`') {
            if ($top eq '`') { $close_frame->(); pop @st; $add->($c) }
            else { $add->($c); my $p = $cur->()->{sub}; $cur->()->{sub} = 1; push @st, '`'; $open_frame->($p) }
            next }
        if ($top eq '"') { $add->($c); pop @st if $c eq '"'; $line++ if $c eq "\n"; next }
        if ($c eq '"') { push @st, '"'; $add->($c); next }
        if ($c eq "'" && $tailrun->() =~ /^(?:\\.|\$\$|\$(?!\$))*?\$\z/s) { push @st, "\$'"; $add->($c); next }   # `$'` by bash's own reading of the run: `\X` and `$$` are units
        if ($c eq "'") { push @st, "'"; $add->($c); next }
        if ($c eq "(") { $add->($c); push @st, "p"; $open_frame->(); next }
        if ($c eq ")" && ($top eq "(" || $top eq "p")) { $subclose = $i if $top eq "("; $close_frame->(); pop @st; $add->($c); next }
        if ($c eq ";" || $c eq "\n" || $c eq "&" || $c eq "|") { $end->(); $line++ if $c eq "\n"; next }
        $add->($c);
    }
    $end->();
    if (@st || @hd || $unparsed) { print "$f: UNPARSED (ends inside " . ($unparsed || (@hd ? "a heredoc" : "'" . join(" ", @st) . "'")) . ")\n"; $bad++ }
    elsif ($probe && !$hits) { print "$f: MISSED the appended probe (a state lost before the end of the file)\n"; $bad++ }
}
exit($bad ? 1 : 0);
PERL

# --- fixtures: each bad shape trips the scanner, each good one does not ------------------------------
bad() { # bad <label> <text> -- reported as a hit (file:line:), not merely UNPARSED
    printf '%s\n' "$2" > "$tmp/fx.sh"
    out=$(perl "$scan" "$tmp/fx.sh"); r=$?
    { [ "$r" -eq 1 ] && printf '%s\n' "$out" | grep -q '^[^ ]*fx\.sh:[0-9][0-9]*: ' && ! has_unparsed "$out"; }; r=$?
    report "scan: trips on $1 (${out:0:80})" $r
}
unparsed() { # unparsed <label> <text> -- reported as UNPARSED: never a silent blind spot
    printf '%s\n' "$2" > "$tmp/fx.sh"
    out=$(perl "$scan" "$tmp/fx.sh"); r=$?
    { [ "$r" -eq 1 ] && has_unparsed "$out"; }; r=$?
    report "scan: fails loud on $1 (${out:0:80})" $r
}
has_unparsed() { case "$1" in *": UNPARSED "*) return 0 ;; *) return 1 ;; esac; }
good() { # good <label> <text>
    printf '%s\n' "$2" > "$tmp/fx.sh"
    out=$(perl "$scan" "$tmp/fx.sh"); r=$?
    [ "$r" -eq 0 ]; r=$?; report "scan: passes $1 ($out)" $r
}
nl='
'
B='[ 1 = 2 ]; report "x $(echo y)" $?'
bad "a \$(...) in the message" "true; report \"x \$(echo y)\" \$?"
bad "a \$(...) in a message that spans lines" "true${nl}report \"x${nl}\$(echo y) z\" \$?"
bad "a backtick in the message" "report \"x \`echo y\`\" \$?"
bad "a quoted \"\$?\"" "check \"x \$(echo y)\" 0 \"\$?\""
bad "\${?}" "report \"x \$(y)\" \${?}"
bad "a \$? that is not the last word" "expect \"x \$(y)\" 2 \"\$?\" pat"
bad "a redirect after the \$?" "report \"x \$(y)\" \$? >&2"
bad "\$? inside arithmetic after the substitution" "report \"x \$(echo y)\" \$(( \$? + 0 ))"
bad "\${?:-...}" "report \"x \$(y)\" \${?:-9}"
bad "after an escaped \\\$' (no ANSI-C quote) and a later apostrophe" "echo \\\$'a\\'${nl}$B${nl}: # it's"
bad "a # glued to a substitution's ) is part of the word, not a comment" "report \"x \$(echo y)\" \$(true)# \$?"
bad "a # glued to an arithmetic )) is part of the word, not a comment" "report \$((1))#b \"\$(c)\" \$?"
bad "after \$\$' (the pid, then a plain quote, not ANSI-C)" "echo \$\$'a\\'${nl}$B${nl}: # it's"
bad "after a ((...)) command glued to a comment that holds an apostrophe" "(( n++ ))# it's${nl}$B${nl}: # it's"
bad "after \$\$\$' (the pid, then an ANSI-C quote)" "echo \$\$\$'a\\'b'${nl}$B${nl}: # it's"
bad "after \$\\\\\$' (a lone \$, an escaped backslash, then an ANSI-C quote)" "echo \$\\\\\$'a\\'b'${nl}$B${nl}: # it's"
bad "after \\\$\$' (an escaped \$, then an ANSI-C quote)" "echo \\\$\$'a\\'b'${nl}$B${nl}: # it's"
good "a ((...)) command's )) then a comment" "((x))#c it's${nl}true"
good "a subshell's ) then a comment" "( true )# it's${nl}true"
bad "after a comment glued to a case pattern's )" "case x in a)# it's${nl}$B${nl}esac # don't"
bad "after a ; on the same line" "$B"
bad "inside a subshell" "( true; report \"x \$(echo y)\" \$? )"
bad "inside a multi-line subshell" "(${nl}$B${nl}) >/dev/null"
bad "a \$? read first inside a later substitution" "report \"\$(a)\" \"\$( echo \$? )\""
bad "inside a command substitution" "x=\$( false; report \"x \$(echo y)\" \$? )"
bad "after a heredoc whose body holds an apostrophe" "cat <<EOF${nl}don't${nl}EOF${nl}$B"
bad "after a quoted heredoc" "cat <<'EOF'${nl}it's${nl}EOF${nl}$B"
bad "after a heredoc inside a substitution" "x=\$(cat <<'E'${nl}it's${nl}E${nl})${nl}$B"
bad "after a here-string" "read x <<< \"\$c\"${nl}$B"
bad "after a shift in (( ))" "(( x = 1 << 2 ))${nl}$B"
bad "after a subshell written \$((" "out=\$((cd /x && y) 2>&1)${nl}$B"
bad "after an ANSI-C quote" "echo \$'it\\'s'${nl}$B"
unparsed "a file it cannot parse (an unterminated quote)" "echo \"unterminated"
unparsed "a heredoc whose terminator never comes" "cat <<EOF${nl}body${nl}$B"
good "the fixed form" "[ 1 = 1 ]; r=\$?; report \"x \$(echo y)\" \$r"
good "a \$? read before the substitution" "report \$? \"\$(y)\""
good "\$? read inside the substitution" "report \"x\" \"\$(printf %s \$?)\""
good "\$((...)) arithmetic in the message" "true; report \"took \$((t1 - t0)) ms\" \$?"
good "\$((1<<3)) is arithmetic, not a heredoc" "echo \$((1<<3))${nl}true; report \"x\" \$?"
good "a \$(...) in the test, not the report" "[ \"\$(echo y)\" = y ]; report \"x\" \$?"
good "a \$(...) only in a comment" "true; report \"x\" \$?   # see \$(echo y)"
good "a <<- heredoc body is not code" "cat <<-EOF${nl}	body \$(x) \$?${nl}	EOF${nl}true"

# --- the repository -----------------------------------------------------------------------------------
files=$(cd "$repo_root" && git ls-files '*.sh')
n=$(printf '%s\n' "$files" | grep -c .)
out=$(cd "$repo_root" && printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 perl "$scan"); r=$?
[ "$r" -eq 0 ] && [ "$n" -gt 50 ]; r=$?
report "repo: no simple command reads a \$? replaced by a command substitution in its own arguments ($n files${out:+; $out})" $r
# every file is read to its end: a known-bad line appended to each one is reported in all of them
out=$(cd "$repo_root" && printf '%s\n' "$files" | tr '\n' '\0' | SCAN_PROBE=1 xargs -0 perl "$scan"); r=$?
[ "$r" -eq 0 ]; r=$?
report "repo: a bad line appended to each of the $n files is caught in every one (no state is lost before the end)${out:+ ($out)}" $r

if [ "$fail" -gt 0 ]; then
    echo "check-report-status: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-report-status: ok"
