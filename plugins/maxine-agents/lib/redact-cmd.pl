# lib/redact-cmd.pl -- the command reader of the redaction guard. Run by hooks/guard-redact.sh, never by a shell:
# perl -- redact-cmd.pl <outdir> <start-dir> <skip-lead> <home>, the Bash command on stdin. It never runs the
# command: it lexes it as bash would (quotes, $'...', escapes, comments, heredocs, here-strings, redirections,
# $(...), backquotes, and `sh -c` / `bash -c` / `eval` strings, read as the code they run) and prints one
# operation per line, fields separated by \x1e, multi-values joined by \x1f:
#   UNSAFE  <reason>                          the guard cannot tell what is sent or where
#   GH      <targets> <default> <dirs> <texts> <unreadable>
#   COMMIT  <dirs> <all> <texts> <unreadable>
#   PUSH    <dirs> <remote> <srcs> <mode>     mode: refs | all (every branch and tag)
# <dirs> is every directory the command may run in (`?` when one cannot be resolved). <texts> are files to scan:
# the text the command sends, written to <outdir>, and the user files it names. <unreadable> is non-empty when
# part of the text cannot be read here ($(...), $VAR, a pipe or `-` on stdin, a missing file).
use strict;
use warnings;

my ($OUT, $START, $SKIPLEAD, $HOME) = @ARGV;
my $SRC = do { local $/; <STDIN> };
$SRC = '' unless defined $SRC;
my $NF = 0;
my $HEREDOCS = '';
my %CREATED;
my @GH_ENV;
my $GIT_ENV = 0;
my %CAND = ($START => 1);
my %VARS;   # literal NAME=value assignments made earlier in the command that surely ran
my %POISON; # names this guard never tracks (readonly, attributes, ${NAME:=...}, read targets...)
my $VARS_OFF = 0;   # a function, trap, nameref, arithmetic, source or dynamic eval: track nothing
my $CDP = 0;        # CDPATH may be set: a relative cd is unresolvable
my $ADEPTH = 0;     # git alias expansion depth
my $HOMEDIRTY = 0;  # HOME is assigned somewhere: a bare cd or ~ is unresolvable
my %INREPO;
my $RAN = 0;        # a command this guard cannot vouch for has run: it may have made any directory
my %VOUCHED = map { $_ => 1 } qw(cd pushd true false : echo printf test [ [[ exit);
my $DEPTH = 0;
my $LEXLVL = 0;
my $US = "\x1f";

sub wfile {
    my ($t) = @_;
    $NF++;
    my $p = "$OUT/t$NF.txt";
    open(my $f, '>', $p) or die "redact-cmd: cannot write $p\n";
    print $f $t;
    close $f;
    return $p;
}
# unsafe(<reason>, <soft>): a hard one blocks whatever the target (it redirects where git or gh
# writes); a soft one (an opaque runner such as xargs) passes when every directory the command
# may run in has only private remotes and the command names no other target.
sub unsafe { my ($r, $soft, $dirs) = @_; emit('UNSAFE', $r, join("\x1f", $dirs ? @$dirs : sort keys %CAND), $soft ? 1 : 0); }
sub emit { print join("\x1e", map { my $v = defined $_ ? $_ : ''; $v =~ s/[\x1e\n]/ /g; $v } @_), "\n"; }

# ---- the lexer ----------------------------------------------------------------------------------
# A command: { w => [ [text, dyn] ...], r => [ [op, text, dyn] ...], sep, pipein, top }.
# brace_body($s, $i) after the `{` of `${`: (operand text, index after the matching `}`). Nested
# `${`/`{`, quotes and `$(...)` are skipped over, so `${x:-${y}}` and `${x:-$(cmd)}` end where bash ends.
sub brace_body {
    my ($s, $i) = @_;
    my $d = 1; my $st = $i; my $n = length $s;
    while ($i < $n) {
        my $c = substr($s, $i, 1);
        if ($c eq '\\') { $i += 2; next; }
        if ($c eq "'") { my $j = index($s, "'", $i + 1); $i = $j < 0 ? $n : $j + 1; next; }
        if ($c eq '"') { $i++; while ($i < $n && substr($s, $i, 1) ne '"') { $i += substr($s, $i, 1) eq '\\' ? 2 : 1; } $i++; next; }
        if ($c eq '$' && substr($s, $i + 1, 1) eq '(') { my (undef, $k) = extract_balanced($s, $i + 2); $i = $k; next; }
        if ($c eq '`') { my $j = index($s, '`', $i + 1); $i = $j < 0 ? $n : $j + 1; next; }
        if ($c eq '{') { $d++; $i++; next; }
        if ($c eq '}') { $d--; return (substr($s, $st, $i - $st), $i + 1) if $d == 0; $i++; next; }
        $i++;
    }
    return (substr($s, $st), $n);
}
# scan_code(<text>) -- the commands bash runs while it expands <text>, where the text is not itself
# a command line: an arithmetic body, a ${...} operand, an unquoted heredoc body. Every $(...),
# backquote and <(...)/>(...) in it is lexed; $((...)) and ${...} are scanned again inside.
sub scan_code {
    my ($t) = @_;
    my @out; my $n = length $t; my $i = 0;
    while ($i < $n) {
        my $c = substr($t, $i, 1);
        if ($c eq '\\') { $i += 2; next; }
        if ($c eq '`') {
            my $k = index($t, '`', $i + 1); $k = $n if $k < 0;
            push @out, lex(substr($t, $i + 1, $k - $i - 1)); $i = $k + 1; next;
        }
        if ($c eq '$' && substr($t, $i + 1, 1) eq '(') {
            my ($in, $k) = extract_balanced($t, $i + 2);
            push @out, (substr($t, $i + 2, 1) eq '(') ? scan_code($in) : lex($in);
            $i = $k; next;
        }
        if ($c eq '$' && substr($t, $i + 1, 1) eq '{') {
            my ($in, $k) = brace_body($t, $i + 2);
            push @out, scan_code($in); $i = $k; next;
        }
        if (($c eq '<' || $c eq '>') && substr($t, $i + 1, 1) eq '(') {
            my ($in, $k) = extract_balanced($t, $i + 2);
            push @out, lex($in); $i = $k; next;
        }
        $i++;
    }
    return @out;
}

sub extract_balanced {   # ($s, $i) after the opening `(`; returns (content, index after `)`)
    my ($s, $i) = @_;
    my $d = 1; my $st = $i; my $n = length $s;
    while ($i < $n) {
        my $c = substr($s, $i, 1);
        if ($c eq '\\') { $i += 2; next; }
        if ($c eq "'") { my $j = index($s, "'", $i + 1); $i = $j < 0 ? $n : $j + 1; next; }
        if ($c eq '"') {
            $i++;
            while ($i < $n) {
                my $e = substr($s, $i, 1);
                if ($e eq '\\') { $i += 2; next; }
                last if $e eq '"';
                $i++;
            }
            $i++; next;
        }
        if ($c eq '(') { $d++; }
        elsif ($c eq ')') { $d--; return (substr($s, $st, $i - $st), $i + 1) if $d == 0; }
        $i++;
    }
    return (substr($s, $st), $n);
}

sub ansi_c {
    my ($t) = @_;
    my %m = (n => "\n", t => "\t", r => "\r", a => "\a", b => "\b", e => "\e", E => "\e", f => "\f", v => "\x0b");
    $t =~ s{\\(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}|.)}{
        my $x = $1;
        $x =~ /^x(.+)/ ? chr(hex $1) : $x =~ /^[uU](.+)/ ? chr(hex $1) : $x =~ /^[0-7]+$/ ? chr(oct $x)
            : exists $m{$x} ? $m{$x} : $x
    }gse;
    return $t;
}

sub lex {
    my ($s) = @_;
    my @cmds; my @subs;
    $LEXLVL++;
    my $new = sub { return { w => [], r => [], sep => '', pipein => $_[0] || 0, lvl => $LEXLVL } };
    my ($pd, $lastsep) = (0, '');
    my $cur = $new->(0);
    my ($w, $wd, $inw) = ('', 0, 0);
    my $predir;
    my @hd;
    my $endword = sub {
        return unless $inw;
        if (defined $predir) {
            my $op = $predir; undef $predir;
            if ($op eq '<<' || $op eq '<<-') {
                push @hd, [$cur, $w, $op eq '<<-', 0];
            } elsif ($op eq '<<<') {
                push @{$cur->{r}}, ['<<<', $w, $wd]; $HEREDOCS .= "$w\n";
            } elsif ($op =~ /^</) {
                push @{$cur->{r}}, ['<', $w, $wd];
            } else {
                $CREATED{$w} = 1;
                (my $b = $w) =~ s{.*/}{}; $CREATED{$b} = 1;
            }
        } else {
            push @{$cur->{w}}, [$w, $wd];
        }
        ($w, $wd, $inw) = ('', 0, 0);
    };
    my $endcmd = sub {
        my ($sep) = @_;
        $endword->();
        if (@{$cur->{w}} || @{$cur->{r}}) {
            $cur->{sep} = $sep; $cur->{par} = $pd; $cur->{prev} = $lastsep; $lastsep = $sep;
            push @cmds, @subs, $cur; @subs = ();
        }
        $pd++ if $sep eq '(';
        $pd-- if $sep eq ')' && $pd > 0;
        $cur = $new->($sep eq '|' || $sep eq '|&');
    };
    my $n = length $s; my $i = 0;
    while ($i < $n) {
        my $c = substr($s, $i, 1);
        if ($c eq ' ' || $c eq "\t") { $endword->(); $i++; next; }
        if ($c eq "\n") {
            $endcmd->("\n");
            $i++;
            while (my $h = shift @hd) {
                my ($cmd, $delim, $strip, $q) = @$h;
                my $body = '';
                while ($i < $n) {
                    my $e = index($s, "\n", $i);
                    my $line = $e < 0 ? substr($s, $i) : substr($s, $i, $e - $i);
                    $i = $e < 0 ? $n : $e + 1;
                    my $cmp = $line; $cmp =~ s/^\t+// if $strip;
                    last if $cmp eq $delim;
                    $body .= "$line\n";
                }
                push @{$cmd->{r}}, ['<<', $body, ($q ? 0 : ($body =~ /[\$`]/ ? 1 : 0))];
                $HEREDOCS .= $body;
                push @cmds, scan_code($body) unless $q;   # an unquoted body is expanded: its $(...) runs
            }
            next;
        }
        if ($c eq '#' && !$inw) { my $e = index($s, "\n", $i); $i = $e < 0 ? $n : $e; next; }
        if ($c eq "'") {
            my $j = index($s, "'", $i + 1); $j = $n if $j < 0;
            $w .= substr($s, $i + 1, $j - $i - 1); $inw = 1;
            $i = $j + 1; next;
        }
        if ($c eq '$' && substr($s, $i + 1, 1) eq "'") {
            my $j = $i + 2;
            while ($j < $n && substr($s, $j, 1) ne "'") { $j += substr($s, $j, 1) eq '\\' ? 2 : 1; }
            $w .= ansi_c(substr($s, $i + 2, $j - $i - 2)); $inw = 1; $i = $j + 1; next;
        }
        if ($c eq '"') {
            my $j = $i + 1;
            while ($j < $n) {
                my $e = substr($s, $j, 1);
                if ($e eq '\\') {
                    my $f = substr($s, $j + 1, 1);
                    if ($f eq "\n") { $j += 2; next; }
                    $w .= ($f =~ /[\$`"\\]/) ? $f : "\\$f"; $j += 2; next;
                }
                last if $e eq '"';
                if ($e eq '$' && substr($s, $j + 1, 1) eq '(') {
                    my ($in, $k) = extract_balanced($s, $j + 2);
                    push @subs, (substr($s, $j + 2, 1) eq '(') ? scan_code($in) : lex($in);
                    $w .= substr($s, $j, $k - $j); $wd = 1; $j = $k; next;
                }
                if ($e eq '`') {
                    my $k = index($s, '`', $j + 1); $k = $n if $k < 0;
                    push @subs, lex(substr($s, $j + 1, $k - $j - 1));
                    $w .= substr($s, $j, $k - $j + 1); $wd = 1; $j = $k + 1; next;
                }
                if ($e eq '$' && substr($s, $j + 1, 1) eq '{') {
                    my ($in, $k) = brace_body($s, $j + 2);
                    push @subs, scan_code($in);
                    $w .= substr($s, $j, $k - $j); $wd = 1; $j = $k; next;
                }
                $wd = 1 if $e eq '$' && substr($s, $j + 1, 1) =~ /[A-Za-z0-9_{@*#?\$!-]/;
                $w .= $e; $j++;
            }
            $inw = 1; $i = $j + 1; next;
        }
        if ($c eq '\\') {
            if (substr($s, $i + 1, 1) eq "\n") { $i += 2; next; }
            $w .= substr($s, $i + 1, 1); $inw = 1; $i += 2; next;
        }
        if ($c eq '`') {
            my $k = index($s, '`', $i + 1); $k = $n if $k < 0;
            push @subs, lex(substr($s, $i + 1, $k - $i - 1));
            $w .= substr($s, $i, $k - $i + 1); $wd = 1; $inw = 1; $i = $k + 1; next;
        }
        if ($c eq '$' && substr($s, $i + 1, 1) eq '(') {
            my ($in, $k) = extract_balanced($s, $i + 2);
            push @subs, (substr($s, $i + 2, 1) eq '(') ? scan_code($in) : lex($in);
            $w .= substr($s, $i, $k - $i); $wd = 1; $inw = 1; $i = $k; next;
        }
        if ($c eq '$' && substr($s, $i + 1, 1) eq '{') {
            my ($in, $k) = brace_body($s, $i + 2);
            push @subs, scan_code($in);
            $w .= substr($s, $i, $k - $i); $wd = 1; $inw = 1; $i = $k; next;
        }
        if ($c eq '$' && substr($s, $i + 1, 1) =~ /[A-Za-z0-9_@*#?\$!-]/) {
            $w .= '$'; $wd = 1; $inw = 1; $i++; next;
        }
        # anchored at $i with \G (never a copy of the rest: a 1 MB command stays linear)
        my ($fd, $op);
        if ($c =~ /[0-9<>&]/) {
            pos($s) = $i;
            if ($inw ? $s =~ /\G()(<<<|<<-|<<|<>|<&|>&|>>|>\||&>>|&>|<\(|>\(|<|>)/ : $s =~ /\G(\d*)(<<<|<<-|<<|<>|<&|>&|>>|>\||&>>|&>|<\(|>\(|<|>)/) { ($fd, $op) = ($1, $2); }
        }
        if (defined $op) {
            if ($inw && $w =~ /^\d+$/ && !$wd) { ($w, $wd, $inw) = ('', 0, 0); }
            else { $endword->(); }
            $i += length($fd) + length($op);
            if ($op eq '<(' || $op eq '>(') {
                my ($in, $k) = extract_balanced($s, $i);
                push @subs, lex($in); $i = $k; next;
            }
            if ($op eq '<&' || $op eq '>&') {
                pos($s) = $i;
                if ($s =~ /\G(\d+-?|-)/) { $i += length $1; next; }
                $op = '>' if $op eq '>&';
            }
            $i++ while $i < $n && substr($s, $i, 1) =~ /[ \t]/;
            $predir = $op;
            if ($op eq '<<' || $op eq '<<-') {
                # the delimiter word: quoted anywhere means a literal body
                pos($s) = $i;
                if ($s =~ /\G((?:'[^']*'|"[^"]*"|\\.|[^\s;&|()<>])+)/) {
                    my $raw = $1; (my $d = $raw) =~ s/['"\\]//g;
                    push @hd, [$cur, $d, $op eq '<<-', ($raw ne $d) ? 1 : 0];
                    undef $predir; $i += length $raw;
                }
            }
            next;
        }
        if ($c eq '&' || $c eq '|' || $c eq ';' || $c eq '(' || $c eq ')') {
            my $two = substr($s, $i, 2);
            my $op = ($two eq '&&' || $two eq '||' || $two eq ';;' || $two eq '|&') ? $two : $c;
            $endcmd->($op);
            $i += length $op; next;
        }
        $w .= $c; $inw = 1; $i++;
    }
    $endcmd->('');
    for my $h (@hd) { push @{$h->[0]{r}}, ['<<', '', 0]; }   # an unterminated heredoc
    $LEXLVL--;
    return @cmds;
}

# ---- paths ----------------------------------------------------------------------------------------
sub norm {
    my ($p) = @_;
    my @o;
    for my $s (split m{/}, $p) {
        next if $s eq '' || $s eq '.';
        if ($s eq '..') { pop @o; next; }
        push @o, $s;
    }
    return '/' . join('/', @o);
}
sub resolve {   # resolve(<word>, <dir>) -> absolute, or '?'
    my ($x, $d) = @_;
    return norm($x) if $x =~ m{^/};
    return '?' if $HOMEDIRTY && $x =~ /^~/;
    return norm($HOME . substr($x, 1)) if $x eq '~' || $x =~ m{^~/};
    return '?' if $x =~ /^~/;
    return '?' if $d eq '?';
    return norm("$d/$x");
}
sub cands { return sort keys %CAND; }
# chk(<dir>, <kind>) -- what a cd/pushd/-C/env -C to <dir> reaches, given what exists now.
# Before any command this guard cannot vouch for has run (only cd, assignments, true, :, echo,
# printf, test), the disk is as the hook sees it: an existing directory is itself (a git op outside
# a repo has nothing to send), and a missing cd target is undef (the cd fails, the shell stays).
# After one, anything may have been created: a missing or non-repo directory is '?'. A missing
# -C / env -C target is always '?'.
sub chk {
    my ($d, $kind) = @_;
    return '?' if !defined $d || $d eq '?';
    if (!-d $d || !-x $d) { return (!$RAN && ($kind // '') eq 'cd') ? undef : '?'; }
    return $d unless $RAN;
    return $INREPO{$d} if exists $INREPO{$d};
    my ($p, $in) = ($d, 0);
    while (1) {
        if (-e "$p/.git") { $in = 1; last; }
        last if $p eq '/' || $p eq '';
        $p =~ s{/[^/]*$}{}; $p = '/' if $p eq '';
    }
    return $INREPO{$d} = $in ? $d : '?';
}
# subst(<word>) -- a word with $NAME / ${NAME} replaced by a literal value assigned earlier in the
# command; unchanged (still dynamic) when any part is unknown or is a substitution
sub subst {
    my ($x) = @_;
    return $x unless $x && $x->[1];
    my $t = $x->[0];
    return $x if $t =~ /\$\(|`/;
    my $ok = 1;
    $t =~ s/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/my $n = defined $1 ? $1 : $2; exists $VARS{$n} ? $VARS{$n} : do { $ok = 0; '' }/ge;
    return ($ok && $t !~ /\$/) ? [$t, 0] : $x;
}

# ---- the classifier ----------------------------------------------------------------------------------
my %GH_READ = (
    issue => { map { $_ => 1 } qw(list view status) },
    pr => { map { $_ => 1 } qw(list view status checks diff checkout) },
    release => { map { $_ => 1 } qw(list view download verify verify-asset) },
    repo => { map { $_ => 1 } qw(view list clone set-default) },
    run => { map { $_ => 1 } qw(list view watch download) },
    workflow => { map { $_ => 1 } qw(list view) },
    label => { list => 1 }, cache => { list => 1 }, search => { '*' => 1 }, status => { '*' => 1 },
    auth => { map { $_ => 1 } qw(status token) }, browse => { '*' => 1 }, version => { '*' => 1 },
    help => { '*' => 1 }, completion => { '*' => 1 }, config => { map { $_ => 1 } qw(get list) },
    extension => { list => 1 }, ruleset => { map { $_ => 1 } qw(list view check) },
    secret => { list => 1 }, variable => { map { $_ => 1 } qw(list get) }, attestation => { '*' => 1 },
    'gpg-key' => { list => 1 }, 'ssh-key' => { list => 1 }, org => { list => 1 },
    project => { map { $_ => 1 } qw(list view field-list item-list) }, codespace => { list => 1 },
);
my %SHELLS = map { $_ => 1 } qw(sh bash zsh dash ksh);
my %GIT_KNOWN = map { $_ => 1 } qw(add am annotate apply archive bisect blame branch bundle cat-file check-attr
    check-ignore check-ref-format checkout cherry cherry-pick citool clean clone commit-tree config count-objects
    credential describe diff diff-files diff-index diff-tree difftool fetch for-each-ref format-patch fsck gc grep
    gui hash-object help index-pack init lfs log ls-files ls-remote ls-tree maintenance merge merge-base merge-file
    mergetool mktag mktree mv name-rev notes pack-objects prune pull range-diff read-tree rebase reflog remote
    repack replace request-pull reset restore rev-list rev-parse revert rm send-email shortlog show show-branch
    show-ref sparse-checkout stash status submodule switch symbolic-ref tag unpack-objects update-index
    update-ref var verify-commit verify-tag version whatchanged worktree write-tree);

sub has_gitgh { my ($t) = @_; return $t =~ /(^|[^A-Za-z0-9_.-])(gh|git)([^A-Za-z0-9_.-]|$)/; }

sub stdin_source {   # how this command's stdin is fed: ('', texts) readable, or (reason)
    my ($c, $dirs) = @_;
    my @t;
    for my $r (@{$c->{r}}) {
        my ($op, $x, $dyn) = @$r;
        if ($op eq '<<' || $op eq '<<<') { return ("a heredoc or here-string that expands") if $dyn; push @t, wfile($x); }
        elsif ($op eq '<') {
            return ("a redirect from an expansion") if $dyn;
            my @f = grep { $_ ne '?' && -f $_ } map { resolve($x, $_) } @$dirs;
            return ("a redirect from $x, which cannot be read") unless @f;
            push @t, @f;
        }
    }
    return ('', @t) if @t;
    return ("a pipe into stdin") if $c->{pipein};
    return ('', ());
}

sub file_arg {   # file_arg(<word>, <dirs>, \@texts, \$unread)
    my ($wd, $dirs, $tx, $ur, $json) = @_;
    my ($x, $dyn) = @$wd;
    if ($dyn) { $$ur ||= "a file named by an expansion ($x)"; return; }
    return if $x eq '-';
    $x =~ s/#.*$// if $json && $json eq 'asset';
    my @f = grep { $_ ne '?' && -f $_ } map { resolve($x, $_) } @$dirs;
    if (!@f) {
        (my $b = $x) =~ s{.*/}{};
        $$ur ||= "the file $x, which does not exist yet and is not written by this command" unless $CREATED{$x} || $CREATED{$b};
        return;
    }
    for my $f (@f) {
        if ($json && $json eq 'asset' && -B $f) { $$ur ||= "the binary file $x, whose content cannot be scanned"; next; }
        push @$tx, $f;
        if ($json && $json eq 'json') {
            my $t = eval { require JSON::PP; open(my $h, '<', $f) or die; local $/; my $j = JSON::PP->new->allow_nonref->decode(<$h>); flat($j) };
            if (defined $t) { push @$tx, wfile($t); } else { $$ur ||= "the JSON in $x, which cannot be decoded"; }
        }
    }
}
sub flat {
    my ($j) = @_;
    return '' unless defined $j;
    if (ref $j eq 'HASH') { return join("\n", map { "$_\n" . flat($j->{$_}) . (($_ eq 'content') ? "\n" . b64(flat($j->{$_})) : '') } sort keys %$j); }
    if (ref $j eq 'ARRAY') { return join("\n", map { flat($_) } @$j); }
    return "$j";
}
sub b64 {
    my ($v) = @_;
    return '' unless $v =~ /^[A-Za-z0-9+\/=\s]+$/ && length($v) >= 4;
    my $d = eval { require MIME::Base64; MIME::Base64::decode_base64($v) };
    return defined $d ? $d : '';
}

sub analyze {
    my ($s, $skip) = @_;
    if (++$DEPTH > 4) { unsafe('commands nested more than four levels deep'); $DEPTH--; return; }
    my @cmds = lex($s);
    my $lead = $skip;
    my $kd = 0;
    for my $c (@cmds) {
        # a cd that surely runs (top level, not in a subshell, a pipeline, a compound command or
        # behind && / ||) moves the shell; any other only adds the directory it may reach
        my $w0 = @{$c->{w}} ? $c->{w}[0][0] : '';
        # the depth rises before `sure` is computed: the first command of a { } group, a function
        # body or an if/while/until/for/case/select is already inside it
        $kd++ if $w0 =~ /^(if|while|until|for|case|select|function|coproc)$/ || $w0 eq '{';
        $c->{sure} = ($DEPTH == 1 && $c->{lvl} == 1 && !$c->{par} && $kd == 0 && !$c->{pipein}
            && ($c->{prev} // '') !~ /^(&&|\|\||\||\|&)$/ && $c->{sep} !~ /^(\||\|&|&|\()$/) ? 1 : 0;
        $kd-- if $kd > 0 && $w0 =~ /^(fi|done|esac|\})$/;
        $kd-- if $kd > 0 && $w0 eq 'coproc';
        if ($lead) {
            my @w = @{$c->{w}};
            if (@w == 2 && $w[0][0] eq 'cd' && !$w[0][1] && !$w[1][1] && $c->{sep} eq '&&') { next; }
            $lead = 0;
        }
        command($c);
        # once a command this guard cannot vouch for has run, any directory may exist
        my @cw = grep { $_->[0] !~ /^[A-Za-z_][A-Za-z0-9_]*(\[.*\])?\+?=/s } @{$c->{w}};
        $RAN = 1 if (@cw && ($cw[0][1] || !$VOUCHED{$cw[0][0]})) || $DEPTH > 1;
    }
    $DEPTH--;
}

sub command {
    my ($c) = @_;
    my @w = @{$c->{w}};
    my (%as, @dirs);
    @dirs = cands();
    my $envdirs;
    # assignments, then wrappers and keywords
    while (@w) {
        my ($t, $d) = @{$w[0]};
        if ($t =~ /^([A-Za-z_][A-Za-z0-9_]*)(\+?)=(.*)$/s) { $as{$1} = [$3, $d, $2 eq '+']; shift @w; next; }
        if ($t =~ /^([A-Za-z_][A-Za-z0-9_]*)\[.*\]\+?=/s) { delete $VARS{$1}; $POISON{$1} = 1; shift @w; next; }
        last;
    }
    my $wrapped = 0;   # a wrapper runs the rest in another process: a cd there moves nothing
    if (!@w) { persist(\%as, $c->{sure}); return; }
    while (@w) {
        my ($t, $d) = @{$w[0]};
        if ($d) {
            unsafe("a command word that is an expansion ($t) runs git or gh")
                if grep { $_->[0] =~ /^(commit|push|issue|pr|api|release|gist|repo|label)$/ } @w[1 .. $#w];
            return;
        }
        (my $b = $t) =~ s{.*/}{};
        $wrapped = 1 if $b eq 'coproc';
        if ($b =~ /^(if|then|elif|else|while|until|do|!|\{|coproc|time)$/) {
            shift @w; shift @w while @w && $w[0][0] eq '-p'; next;
        }
        $wrapped = 1 if $b =~ /^(env|exec|nohup|sudo|doas|nice|stdbuf|timeout)$/;
        if ($b eq 'env') {
            shift @w;
            while (@w) {
                my $x = $w[0][0];
                if ($x =~ /^-(u|-unset)$/) { shift @w; shift @w; next; }
                if ($x =~ /^-(C|-chdir)$/) { shift @w; my $y = subst(shift @w); $envdirs = [map { $y->[1] ? '?' : chk(resolve($y->[0], $_)) } @dirs]; next; }
                if ($x =~ /^--chdir=(.*)$/) { my $y = $1; shift @w; $envdirs = [map { chk(resolve($y, $_)) } @dirs]; next; }
                if ($x =~ /^-(S|-split-string)/) { unsafe('env -S splits a string into a command'); return; }
                if ($x =~ /^-/) { shift @w; next; }
                if ($x =~ /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/s) { $as{$1} = [$2, $w[0][1]]; shift @w; next; }
                last;
            }
            next;
        }
        if ($b eq 'command') { shift @w; return if @w && $w[0][0] =~ /^-[vV]/; shift @w while @w && $w[0][0] =~ /^-/; next; }
        if ($b eq 'exec') { shift @w; while (@w && $w[0][0] =~ /^-/) { my $x = shift @w; shift @w if $x->[0] eq '-a'; } next; }
        if ($b eq 'nohup' || $b eq 'builtin') { shift @w; next; }
        if ($b eq 'sudo' || $b eq 'doas') {
            shift @w;
            while (@w && $w[0][0] =~ /^-/) { my $x = shift @w; last if $x->[0] eq '--'; shift @w if $x->[0] =~ /^-[ughpCDrtUT]$/; }
            next;
        }
        if ($b eq 'nice') { shift @w; while (@w && $w[0][0] =~ /^-/) { my $x = shift @w; shift @w if $x->[0] eq '-n'; } next; }
        if ($b eq 'stdbuf') { shift @w; while (@w && $w[0][0] =~ /^-/) { my $x = shift @w; shift @w if $x->[0] =~ /^-[ioe]$/; } next; }
        if ($b eq 'timeout') {
            shift @w;
            while (@w && $w[0][0] =~ /^-/) { my $x = shift @w; shift @w if $x->[0] =~ /^-[sk]$/; }
            shift @w; next;
        }
        last;
    }
    return unless @w;
    my $cw = $w[0][0]; (my $b = $cw) =~ s{.*/}{};
    my $here = $envdirs || \@dirs;
    if ($b =~ /^(xargs|parallel|watch|find)$/) {
        my @r = @w[1 .. $#w];
        for (my $i = 0; $i < @r; $i++) {
            (my $y = $r[$i][0]) =~ s{.*/}{};
            if ($y eq 'git' || $y eq 'gh') {
                my $why = inner_risky($y, @r[$i + 1 .. $#r]);
                return unless $why;
                # soft (judged on the directories' remotes) only for a plain `git commit` run where
                # the shell is and with no input: find -exec or watch, never xargs/parallel, never
                # -execdir, never with a pipe or a redirect into it. A push or a gh write never.
                my $soft = ($why eq 'git commit' && !$r[$i + 1][1] && $r[$i + 1][0] eq 'commit'
                    && ($b eq 'watch' || ($b eq 'find' && $i > 0 && $r[$i - 1][0] eq '-exec'))
                    && !$c->{pipein} && !@{$c->{r}}) ? 1 : 0;
                unsafe("$b runs $why, which this guard cannot read", $soft);
                return;
            }
            if ($SHELLS{$y} || $y eq 'eval') {
                unsafe("$b runs a shell string that names git or gh") if grep { has_gitgh($_->[0]) } @r[$i + 1 .. $#r];
                return;
            }
        }
        return;
    }
    if ($SHELLS{$b}) {
        my $i = 1;
        while ($i < @w && $w[$i][0] =~ /^[-+]/) {
            if ($w[$i][0] =~ /^-[A-Za-z]*c[A-Za-z]*$/) {
                my $code = $w[$i + 1];
                return unless $code;
                if ($code->[1]) { unsafe("$b -c runs a string built from expansions") if has_gitgh($code->[0]); return; }
                analyze($code->[0], 0); return;
            }
            $i++;
        }
        if ($i >= @w || $w[$i][0] eq '-s') {   # commands from stdin
            for my $r (@{$c->{r}}) { if ($r->[0] eq '<<' || $r->[0] eq '<<<') { analyze($r->[1], 0); return; } }
            unsafe("$b reads commands from a pipe or redirect") if $c->{pipein} || grep { $_->[0] eq '<' } @{$c->{r}};
        }
        return;
    }
    if ($b eq 'eval') {
        my @a = @w[1 .. $#w];
        my $code = join(' ', map { $_->[0] } @a);
        if (grep { $_->[1] } @a) { unsafe('eval of a string built from expansions') if has_gitgh($code); return; }
        analyze($code, 0); return;
    }
    if ($b eq 'trap') {
        # a trap body runs later (DEBUG before every command, RETURN, ERR, a signal, EXIT) in a
        # directory this guard cannot place: one that may change directory or run git/gh makes
        # the set unresolvable, and its git/gh is judged there
        my @t = @w[1 .. $#w];
        shift @t while @t && $t[0][0] =~ /^-[lp]*$/ && $t[0][0] ne '-' && !$t[0][1] && $t[0][0] ne '';
        shift @t if @t && $t[0][0] eq '--' && !$t[0][1];
        return if @t < 2;                                     # trap SIG: resets
        my $body = $t[0];
        return if !$body->[1] && ($body->[0] eq '' || $body->[0] eq '-');
        if (trap_risky($body->[0], $body->[1])) { $CAND{'?'} = 1; $VARS_OFF = 1; %VARS = (); }
        analyze($body->[0], 0) unless $body->[1];
        return;
    }
    if ($b eq '.' || $b eq 'source') { $CAND{'?'} = 1; $VARS_OFF = 1; %VARS = (); return; }
    if ($b eq 'popd') { $CAND{'?'} = 1; return; }
    if ($b eq 'cd' || $b eq 'pushd') {
        my @a = grep { $_->[0] !~ /^-[LPe@]+$/ } @w[1 .. $#w];
        if (!@a) {   # a bare cd goes to $HOME; a bare pushd swaps
            my $h = ($b eq 'cd' && !$HOMEDIRTY) ? chk(norm($HOME), 'cd') : '?';
            $CAND{$h} = 1 if defined $h;
            return;
        }
        shift @a if $a[0][0] eq '--' && !$a[0][1] && @a > 1;
        if (@a > 1) { $CAND{'?'} = 1; return; }   # too many arguments: may not move
        # cd -, cd -N, pushd +N: this guard keeps no directory stack
        if (!$a[0][1] && ($a[0][0] eq '-' || $a[0][0] =~ /^[+-]\d+$/)) { $CAND{'?'} = 1; return; }
        my $x = subst($a[0]);
        if ($x->[1]) { $CAND{'?'} = 1; return; }
        if (($CDP || exists $as{CDPATH}) && $x->[0] !~ m{^(/|~|\.\.?(/|$))}) { $CAND{'?'} = 1; return; }   # CDPATH may apply
        my @to = map { chk(resolve($x->[0], $_), 'cd') } @dirs;
        # a missing target: that cd fails and the shell stays where it was
        if (grep { !defined } @to) { $CAND{$_} = 1 for grep { defined } @to; return; }
        # only a literal target, inside a repo, that surely runs in this shell moves it, and only
        # while nothing (a function, trap or source) could cd again unseen; anything else adds
        if ($c->{sure} && !$wrapped && !$VARS_OFF && !$a[0][1] && !grep { $_ eq '?' } @to) { %CAND = map { $_ => 1 } @to; return; }
        $CAND{$_} = 1 for @to;
        return;
    }
    if ($b eq 'export' || $b eq 'declare' || $b eq 'typeset' || $b eq 'readonly' || $b eq 'local') {
        my %e; my $opt = ($b eq 'readonly') ? 1 : 0;
        for my $x (@w[1 .. $#w]) {
            if ($x->[0] =~ /^[-+]/) { $opt = 1 unless $x->[0] eq '--'; next; }
            if ($x->[0] =~ /^([A-Za-z_][A-Za-z0-9_]*)(\+?)=(.*)$/s) { $e{$1} = [$3, $x->[1], $2 eq '+']; next; }
            if ($x->[0] =~ /^([A-Za-z_][A-Za-z0-9_]*)\[/) { delete $VARS{$1}; $POISON{$1} = 1; next; }
            delete $VARS{$1} if $x->[0] =~ /^([A-Za-z_][A-Za-z0-9_]*)$/;   # declared without a value
        }
        # an attribute (readonly, integer, case, nameref...) changes later assignments: never track
        if ($opt) { for my $k (keys %e) { $POISON{$k} = 1; } }
        persist(\%e, $c->{sure}); return;
    }
    # builtins that assign the names they are given
    if ($b =~ /^(unset|read|getopts|mapfile|readarray|printf|wait|for|select|coproc)$/) {
        for my $x (@w[1 .. $#w]) { delete $VARS{$1} if $x->[0] =~ /^([A-Za-z_][A-Za-z0-9_]*)$/; }
        return;
    }
    if ($b eq 'git') { git_cmd($c, [@w[1 .. $#w]], \%as, $here); return; }
    if ($b eq 'gh') { gh_cmd($c, [@w[1 .. $#w]], \%as, $here); return; }
}

my $GIT_REDIRECT = qr/^GIT_(DIR|WORK_TREE|INDEX_FILE|OBJECT_DIRECTORY|NAMESPACE|COMMON_DIR|CONFIG.*)$/;
# inner_risky(git|gh, words...) -- what a runner such as xargs would run: '' for a local git
# subcommand or a gh read, else a description
sub inner_risky {
    my ($tool, @a) = @_;
    if ($tool eq 'git') {
        while (@a && $a[0][0] =~ /^-/) { my $x = shift @a; shift @a if $x->[0] =~ /^(-C|-c|--git-dir|--work-tree|--namespace)$/; }
        return 'git' unless @a;
        my ($sub, $dyn) = @{$a[0]};
        return "git $sub" if $dyn || $sub eq 'commit' || $sub eq 'push' || !$GIT_KNOWN{$sub};
        return '';
    }
    my ($g, $v);
    while (@a) {
        my $x = shift @a;
        if ($x->[0] eq '-R' || $x->[0] eq '--repo') { shift @a; next; }
        next if $x->[0] =~ /^-/;
        if (!defined $g) { $g = $x->[0]; return 'gh' if $x->[1]; next; }
        $v = $x->[0]; last;
    }
    return 'gh' unless defined $g;
    return '' if $g eq 'api' && !grep { $_->[0] =~ /^(-X|--method|-f|-F|--field|--raw-field|--input)/ } @a;
    my $rd = $GH_READ{$g};
    return '' if $rd && ($rd->{'*'} || (defined $v && $rd->{$v}));
    return "gh $g" . (defined $v ? " $v" : '');
}

sub trap_risky {   # (text, dynamic) -- a trap body that may move the shell or reach git/gh
    my ($t, $dyn) = @_;
    return 1 if has_gitgh($t);
    return 1 if $t =~ /(^|[;&|(\s])(cd|pushd|popd|source|eval|exec|\.)(\s|;|$)/;
    return 1 if $t =~ /(^|[;&|(]\s*)[\$`]/ || $t =~ /^\s*[\$`]/;   # an expansion in command position
    return 1 if $t =~ /(^|[;&|(\s])[A-Za-z_][A-Za-z0-9_-]*\s*\(\s*\)/;
    return 0;
}

sub persist {
    my ($as, $sure) = @_;
    for my $k (keys %$as) {
        my ($val, $dyn, $plus) = @{$as->{$k}};
        my $v = subst([$val, $dyn]);
        # keep a value only when the assignment surely runs in this shell; anything else
        # (a subshell, a pipeline, behind && / ||, in a compound command) makes it unknown.
        # NAME+=v appends to a tracked literal; to anything else it is unknown.
        if ($v->[1] || !$sure || $VARS_OFF || $POISON{$k} || ($plus && !exists $VARS{$k})) { delete $VARS{$k}; $v = [$val, 1] if $plus; }
        else { $VARS{$k} = $plus ? $VARS{$k} . $v->[0] : $v->[0]; $v = [$VARS{$k}, 0]; }
        $HOMEDIRTY = 1 if $k eq 'HOME';
        $CDP = 1 if $k eq 'CDPATH';
        if ($k eq 'GH_REPO') { push @GH_ENV, $v->[1] ? '?' : $v->[0]; }
        $GIT_ENV = 1 if $k =~ $GIT_REDIRECT;
    }
}

sub git_cmd {
    my ($c, $a, $as, $dirs) = @_;
    my @a = @$a;
    my $unsafe = '';
    $unsafe = 'a GIT_DIR-like variable redirects git' if $GIT_ENV || grep { $_ =~ $GIT_REDIRECT } keys %$as;
    my @d = @$dirs;
    while (@a && $a[0][0] =~ /^-/) {
        my $x = shift @a; my $t = $x->[0];
        if ($t eq '-C') { my $y = subst(shift @a); @d = map { ($y && !$y->[1]) ? ($y->[0] eq '' ? $_ : chk(resolve($y->[0], $_))) : '?' } @d; next; }
        if ($t =~ /^-C(.+)$/) { my $y = $1; @d = map { $x->[1] ? '?' : chk(resolve($y, $_)) } @d; next; }
        if ($t eq '-c' || $t =~ /^-c(.+)$/) {
            my $kv = $t eq '-c' ? shift(@a) : [$1, $x->[1]];
            next unless $kv;
            $unsafe ||= "git -c $kv->[0]" if $kv->[1] || $kv->[0] =~ /^(alias|remote|url|branch|push|include|includeif)\.|^core\.(worktree|bare)/i;
            next;
        }
        if ($t =~ /^--(git-dir|work-tree|namespace|config-env)(=|$)/) { shift @a if $2 eq ''; $unsafe ||= "git $t"; next; }
        if ($t =~ /^--(exec-path|super-prefix)$/) { next; }
        if ($t eq '--list-cmds' || $t eq '--help' || $t eq '--version') { return; }
    }
    return unless @a && @d;   # git -C <missing> fails before it runs anything
    my ($sub, $sd) = @{shift @a};
    if ($sd) { unsafe('a git subcommand that is an expansion') if grep { $_->[0] =~ /^(commit|push)$/ } @a; return; }
    if ($sub eq 'commit') { return unsafe($unsafe) if $unsafe; commit_cmd($c, \@a, \@d); return; }
    if ($sub eq 'push') { return unsafe($unsafe) if $unsafe; push_cmd($c, \@a, \@d); return; }
    return if $GIT_KNOWN{$sub};
    # not a builtin: an alias, which may commit or push. Read its body in each directory and
    # judge `git <body> <args>` there; a shell alias (!) or one this guard cannot read fails closed.
    return unsafe("$unsafe, then the git alias '$sub'") if $unsafe;
    for my $d (@d) {
        if ($d eq '?') { unsafe("the git subcommand or alias '$sub' in a directory this guard cannot resolve"); next; }
        next unless -d $d;
        my $body = git_alias($d, $sub);
        # not an alias either: an external git-<sub>, which may push. Judged on the remotes.
        if (!defined $body) { unsafe("git $sub, an external command this guard cannot read", 1, [$d]); next; }
        if ($body =~ /^\s*!/) { unsafe("the git alias '$sub' runs a shell command"); next; }
        if ($ADEPTH >= 8) { unsafe("git aliases nested more than eight deep"); next; }
        my @cs = lex($body);
        if (@cs != 1 || @{$cs[0]{r}} || !@{$cs[0]{w}} || grep { $_->[1] } @{$cs[0]{w}}) {
            unsafe("the git alias '$sub' ($body)"); next;
        }
        $ADEPTH++; git_cmd($c, [@{$cs[0]{w}}, @a], $as, [$d]); $ADEPTH--;
    }
}
sub git_alias {   # the body of alias.<sub> as git sees it in <dir>, or undef
    my ($d, $sub) = @_;
    return undef unless $sub =~ /^[A-Za-z0-9][A-Za-z0-9_-]*$/;
    open(my $fh, '-|', 'git', '-C', $d, 'config', '--get', "alias.$sub") or return undef;
    my $v = do { local $/; <$fh> }; close $fh;
    return undef unless defined $v && length $v;
    $v =~ s/\n\z//;
    return $v;
}

sub commit_cmd {
    my ($c, $a, $d) = @_;
    my @a = @$a; my ($all, @tx, $ur) = (0);
    my $msg = '';
    while (@a) {
        my $x = shift @a; my ($t, $dyn) = @$x;
        if ($t eq '--') { $all = 1 if @a; last; }
        if ($t =~ /^--(message|trailer)(?:=(.*))?$/s) { my $v = defined $2 ? [$2, $dyn] : shift @a; next unless $v; $ur ||= 'a commit message built from an expansion' if $v->[1]; $msg .= "$v->[0]\n"; next; }
        if ($t =~ /^--(file|template)(?:=(.*))?$/s) { my $v = defined $2 ? [$2, $dyn] : shift @a; next unless $v; msg_file($c, $v, $d, \@tx, \$ur); next; }
        if ($t =~ /^--(all|include|only)$/) { $all = 1; next; }
        if ($t =~ /^--(author|date|cleanup|fixup|squash|reuse-message|reedit-message|pathspec-from-file|gpg-sign)$/) { shift @a; next; }
        if ($t =~ /^--/) { next; }
        if ($t =~ /^-([A-Za-z]+)(.*)$/s && $t ne '-') {
            my @f = split //, $1; my $rest = $2;
            for (my $k = 0; $k < @f; $k++) {
                my $f = $f[$k];
                my $glued = join('', @f[$k + 1 .. $#f]) . $rest;
                if ($f =~ /[mFtCc]/) {
                    my $v = $glued ne '' ? [$glued, $dyn] : shift @a;
                    last unless $v;
                    if ($f eq 'm') { $ur ||= 'a commit message built from an expansion' if $v->[1]; $msg .= "$v->[0]\n"; }
                    elsif ($f eq 'F' || $f eq 't') { msg_file($c, $v, $d, \@tx, \$ur); }
                    last;
                }
                $all = 1 if $f =~ /[aio]/;
            }
            next;
        }
        $all = 1;   # a pathspec
    }
    push @tx, wfile($msg) if $msg ne '';
    push @tx, wfile($HEREDOCS) if $HEREDOCS ne '';
    emit('COMMIT', join($US, @$d), $all, join($US, @tx), $ur);
}
sub msg_file {
    my ($c, $v, $d, $tx, $ur) = @_;
    if ($v->[0] eq '-' && !$v->[1]) {
        my ($why, @t) = stdin_source($c, $d);
        if ($why) { $$ur ||= "a commit message read from $why"; } else { push @$tx, @t; }
        return;
    }
    file_arg($v, $d, $tx, $ur);
}

sub push_cmd {
    my ($c, $a, $d) = @_;
    my @a = @$a; my @pos; my $repo; my $mode = 'refs'; my $del = 0;
    my $tags = 0;
    while (@a) {
        my $x = shift @a; my ($t, $dyn) = @$x;
        if ($t eq '--') { push @pos, @a; last; }
        if ($t =~ /^--repo(?:=(.*))?$/s) { my $v = defined $1 ? [$1, $dyn] : shift @a; $repo = $v if $v; next; }
        if ($t =~ /^--(push-option|receive-pack|exec)$/ || $t eq '-o') { shift @a; next; }
        if ($t =~ /^--(all|branches|mirror)$/) { $mode = 'all'; next; }
        if ($t eq '--tags') { $tags = 1; next; }
        if ($t eq '--delete') { $del = 1; next; }
        if ($t =~ /^--/) { next; }
        if ($t =~ /^-([A-Za-z0-9]+)$/) { $del = 1 if $1 =~ /d/; shift @a if $1 =~ /o$/; next; }
        push @pos, $x;
    }
    my $remote = subst(@pos ? shift @pos : $repo);
    my $r = !$remote ? '' : $remote->[1] ? '?' : $remote->[0];
    return if $del;
    my @src;
    for my $p (@pos) {
        my ($t, $dyn) = @$p;
        if ($dyn) { $mode = 'all'; next; }
        $t =~ s/^\+//;
        my $s = $t; $s =~ s/:.*$//s;
        next if $s eq '';
        if ($s =~ /^-/) { unsafe("a push refspec that reads as an option ($t)"); return; }
        push @src, $s;
    }
    push @src, '--tags' if $tags;
    emit('PUSH', join($US, @$d), $r, join($US, @src), $mode);
}

sub gh_cmd {
    my ($c, $a, $as, $d) = @_;
    my @a = @$a;
    my (@tg, @tx, $ur);
    my $explicit = 0;
    if (exists $as->{GH_REPO}) { my $v = subst($as->{GH_REPO}); push @tg, $v->[1] ? '?' : $v->[0]; $explicit = 1; }
    if (@GH_ENV) { push @tg, @GH_ENV; $explicit = 1; }
    return if grep { $_->[0] eq '--help' || $_->[0] eq '-h' } @a;
    my $grab_repo = sub {
        my ($i) = @_;
        my $t = $a[$i][0];
        if ($t eq '-R' || $t eq '--repo') { my $v = subst($a[$i + 1]); push @tg, (!$v || $v->[1]) ? '?' : $v->[0]; $explicit = 1; return 2; }
        if ($t =~ /^(?:-R|--repo=)(.+)$/) { push @tg, $a[$i][1] ? '?' : $1; $explicit = 1; return 1; }
        return 0;
    };
    # gh's own flags, then the group, then the group's flags, then the verb
    my @rest;
    my ($group, $verb);
    for (my $i = 0; $i < @a; ) {
        my $k = $grab_repo->($i);
        if ($k) { $i += $k; next; }
        my $x = $a[$i];
        if (!defined $group && $x->[0] !~ /^-/) {
            if ($x->[1]) { unsafe('a gh command group that is an expansion'); return; }
            $group = $x->[0]; $i++; next;
        }
        if (defined $group && !defined $verb && $group ne 'api' && $x->[0] !~ /^-/) {
            if ($x->[1]) { unsafe('a gh subcommand that is an expansion'); return; }
            $verb = $x->[0]; $i++; next;
        }
        push @rest, $x; $i++;
    }
    return unless defined $group;
    # gh honours GH_REPO from the environment over the remotes when nothing else names a repo
    if (!$explicit && defined $ENV{GH_REPO} && $ENV{GH_REPO} ne '') { push @tg, $ENV{GH_REPO}; $explicit = 1; }
    if ($group eq 'api') { return api_cmd($c, \@rest, \@tg, $explicit, $d, $as); }
    my $rd = $GH_READ{$group};
    return if $rd && ($rd->{'*'} || (defined $verb && $rd->{$verb}));
    my $vb = defined $verb ? $verb : '';
    my $fileflags = qr/^(--body-file|--notes-file|--template)$/;
    my $short_file = ($group eq 'issue' || $group eq 'pr' || $group eq 'release') ? 'F' : '';
    my $txt = "$group $vb\n";
    my @pos;
    while (@rest) {
        my $x = shift @rest; my ($t, $dyn) = @$x;
        if ($t =~ $fileflags || ($short_file && $t eq "-$short_file")) {
            my $v = shift @rest; next unless $v;
            if ($v->[0] eq '-' && !$v->[1]) { my ($why, @t) = stdin_source($c, $d); if ($why) { $ur ||= "a body read from $why"; } else { push @tx, @t; } next; }
            file_arg($v, $d, \@tx, \$ur); next;
        }
        if ($t =~ /^(?:--body-file|--notes-file|--template)=(.*)$/s) { file_arg([$1, $dyn], $d, \@tx, \$ur); next; }
        if ($short_file && $t =~ /^-F(.+)$/s) { file_arg([$1, $dyn], $d, \@tx, \$ur); next; }
        if ($t =~ /^--fill/ || ($group eq 'pr' && $vb =~ /^(create|new)$/ && $t eq '-f')) { $ur ||= 'a body filled from commit messages (--fill)'; next; }
        $ur ||= "an argument built from an expansion ($t)" if $dyn;
        push @pos, $x unless $t =~ /^-/;
        $txt .= "$t\n";
    }
    if (($group eq 'release' && $vb eq 'upload') || ($group eq 'gist' && $vb =~ /^(create|new|edit)$/)) {
        my @f = $group eq 'release' ? @pos[1 .. $#pos] : @pos;
        for my $p (@f) { next unless $p; file_arg($p, $d, \@tx, \$ur, 'asset'); }
    }
    my $default = $explicit ? 0 : 1;
    if ($group eq 'gist' || ($group eq 'repo' && $vb =~ /^(create|new|fork)$/)) { push @tg, '?'; $default = 0; }
    push @tx, wfile($txt);
    push @tx, wfile($HEREDOCS) if $HEREDOCS ne '';
    emit('GH', join($US, @tg), $default, join($US, @$d), join($US, @tx), $ur);
}

sub api_cmd {
    my ($c, $rest, $tg, $explicit, $d, $as) = @_;
    my @r = @$rest;
    my ($method, $write, $endpoint, $host, @tx, $ur) = ('', 0);
    my $txt = '';
    my $field = sub {   # ($kv, $typed, $dyn)
        my ($kv, $typed, $dyn) = @_;
        $write = 1;
        my ($k, $v) = $kv =~ /^([^=]*)=(.*)$/s ? ($1, $2) : ($kv, '');
        if ($typed && $v =~ /^@(.*)$/s) {
            my $f = $1;
            if ($f eq '-') { my ($why, @t) = stdin_source($c, $d); if ($why) { $ur ||= "a field read from $why"; } else { push @tx, @t; } return; }
            file_arg([$f, $dyn], $d, \@tx, \$ur);
            return;
        }
        $ur ||= "a field built from an expansion ($k)" if $dyn;
        $txt .= "$k\n$v\n";
        $txt .= b64($v) . "\n" if $k =~ /content$/i;
    };
    while (@r) {
        my $x = shift @r; my ($t, $dyn) = @$x;
        if ($t eq '-X' || $t eq '--method') { my $v = shift @r; $method = $v ? uc $v->[0] : '?'; $method = '?' if $v && $v->[1]; next; }
        if ($t =~ /^(?:-X|--method=)(.+)$/) { $method = $dyn ? '?' : uc $1; next; }
        if ($t eq '-f' || $t eq '--raw-field') { my $v = shift @r; $field->($v->[0], 0, $v->[1]) if $v; next; }
        if ($t eq '-F' || $t eq '--field') { my $v = shift @r; $field->($v->[0], 1, $v->[1]) if $v; next; }
        if ($t =~ /^(?:-f|--raw-field=)(.+)$/s) { $field->($1, 0, $dyn); next; }
        if ($t =~ /^(?:-F|--field=)(.+)$/s) { $field->($1, 1, $dyn); next; }
        if ($t eq '--input' || $t =~ /^--input=(.*)$/s) {
            my $v = $t eq '--input' ? shift(@r) : [$1, $dyn];
            $write = 1;
            next unless $v;
            if ($v->[0] eq '-' && !$v->[1]) { my ($why, @t) = stdin_source($c, $d); if ($why) { $ur ||= "an --input read from $why"; } else { push @tx, @t; } next; }
            file_arg($v, $d, \@tx, \$ur, 'json'); next;
        }
        if ($t eq '--hostname') { my $v = shift @r; $host = $v ? $v->[0] : '?'; next; }
        if ($t =~ /^--hostname=(.*)$/) { $host = $1; next; }
        if ($t =~ /^(-H|--header|-q|--jq|-t|--template|-p|--preview|--cache)$/) { shift @r; next; }
        if ($t =~ /^-/) { next; }
        if (!defined $endpoint) { $endpoint = subst($x); next; }
    }
    $method = 'POST' if $method eq '' && $write;
    $method = 'GET' if $method eq '';
    return if $method eq 'GET' || $method eq 'HEAD';
    my $default = 0;
    # a literal repos/<o>/<r> endpoint is the target whatever GH_REPO or -R say (they fill only
    # the {owner}/{repo} placeholders); anything else needs them, or the default remote
    if ($endpoint && !$endpoint->[1] && $endpoint->[0] =~ m{^/?repos/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(?:/|\?|$)}
        && $1 !~ /^(\{owner\}|:owner)$/) {
        @$tg = (((defined $host && $host ne 'github.com') ? "$host/" : '') . "$1/$2");
    } elsif (!$explicit) {
        if (!$endpoint || $endpoint->[1]) { push @$tg, '?'; }
        elsif ($endpoint->[0] =~ m{^/?repos/(\{owner\}|:owner)/}) { $default = 1; }
        else { push @$tg, '?'; }
    }
    push @tx, wfile("$txt\n" . ($endpoint ? $endpoint->[0] : ''));
    push @tx, wfile($HEREDOCS) if $HEREDOCS ne '';
    emit('GH', join($US, @$tg), $default, join($US, @$d), join($US, @tx), $ur);
}

# state a single pass cannot follow: give up on tracking variables rather than guess
# (the `name ()` alternative enters a word only at its start and gives none of it back: tried again from each letter,
# one very long word takes the square of its length, and a guard that runs out of time lets the command run)
$VARS_OFF = 1 if $SRC =~ /\(\(|\$\[|(^|[\s;&|(])(let|trap|function)\s|(?<![A-Za-z0-9_:.-])[0-9:.-]*[A-Za-z_][A-Za-z0-9_:.-]*+\s*\(\s*\)|(^|[\s;&|(])(declare|typeset|local)\s+-[A-Za-z]*n/;
$VARS_OFF = 1 if $SRC =~ /(^|[\s;&|(])eval\s+[^;&|]*\$/;
$POISON{$1} = 1 while $SRC =~ /\$\{([A-Za-z_][A-Za-z0-9_]*):?=/g;
$POISON{$1} = 1 while $SRC =~ /([A-Za-z_][A-Za-z0-9_]*)(\[[^\]]*\])?\+?=\(/g;   # array assignments
$POISON{$1} = 1 while $SRC =~ /([A-Za-z_][A-Za-z0-9_]*)\[[^\]]*\]\+?=/g;
$HOMEDIRTY = 1 if $SRC =~ /(^|[^A-Za-z0-9_])HOME\+?=/;
$CDP = 1 if (defined $ENV{CDPATH} && $ENV{CDPATH} ne '') || $SRC =~ /CDPATH/;
analyze($SRC, $SKIPLEAD);
