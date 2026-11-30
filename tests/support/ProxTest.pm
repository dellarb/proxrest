package ProxTest;
# Test support: emits the runner protocol (one reporting path; tests/run.sh only formats these records).
#   @@PT BEGIN <id> <file>        @@PT TEST PASS|FAIL <id> <ms>      @@PT ASSERT <file>:<line>: <msg>
#   @@PT NOTE <id> <text>         @@PT SUMMARY <file> cases=N pass=N fail=N asserts=N
#   @@PT CRASH <file> <why>       (whole-file failure before/outside any case)
# Wraps Test::More assertions (unchanged semantics) so each failure is attributed to file:line.
use strict;
use warnings;
use Exporter 'import';
use Test::More ();
use Time::HiRes qw(time);
use File::Basename qw(basename);

our @EXPORT = qw(case ok is isnt like unlike is_deeply cmp_ok note_t pass fail);
my ($cur, $curfail, $asserts, $cases, $npass, $nfail, $summarised) = (undef, 0, 0, 0, 0, 0, 0);
my $file = $0;
my $suite = basename($file, '.t');
my %only = map { $_ => 1 } grep { length } split /\n/, ($ENV{PROXTEST_IDS} // '');
my $filtered = exists $ENV{PROXTEST_IDS};
$| = 1;

sub rec { my $l = join(' ', @_); $l =~ s/\n/\\n/g; print STDOUT "\@\@PT $l\n" }

# Test::More must not count/plan: it only prints its TAP to raw.log (diagnostic, never parsed).
Test::More->builder->no_plan;

sub case {
    my ($name, $code) = @_;
    my $id = "$suite/$name";
    return if $filtered && !$only{$id};
    $cases++;
    ($cur, $curfail) = ($id, 0);
    rec('BEGIN', $id, $file);
    my $t0 = time;
    my $ok = eval { $code->(); 1 };
    unless ($ok) {
        my $e = $@; chomp $e;
        my ($f, $l) = $e =~ /at (\S+) line (\d+)/;
        rec('ASSERT', ($f // $file) . ':' . ($l // 0) . ": died: $e");
        $curfail++;
    }
    my $ms = int((time - $t0) * 1000);
    rec('TEST', $curfail ? 'FAIL' : 'PASS', $id, $ms);
    $curfail ? $nfail++ : $npass++;
    $cur = undef;
}

sub _check {
    my ($res, $wrap_depth, $msg, @extra) = @_;
    $asserts++;
    return $res if $res;
    my (undef, $f, $l) = caller($wrap_depth);
    $curfail++;
    rec('ASSERT', "$f:$l: " . ($msg // '(no name)') . (@extra ? " | @extra" : ''));
    return $res;
}
sub _s { my $v = shift; defined $v ? "'$v'" : 'undef' }
sub ok($;$)        { my ($g, $m) = @_; _check(Test::More::ok($g, $m), 1, $m) }
sub pass(;$)       { $asserts++; Test::More::pass(@_) }
sub fail(;$)       { my $m = shift; Test::More::fail($m); _check(0, 1, $m) }
sub is($$;$)       { my ($g, $e, $m) = @_; _check(Test::More::is($g, $e, $m), 1, $m, 'expected', _s($e), 'got', _s($g)) }
sub isnt($$;$)     { my ($g, $e, $m) = @_; _check(Test::More::isnt($g, $e, $m), 1, $m, 'unexpected', _s($e)) }
sub like($$;$)     { my ($g, $re, $m) = @_; _check(Test::More::like($g, $re, $m), 1, $m, 'expected match', "$re", 'got', _s($g)) }
sub unlike($$;$)   { my ($g, $re, $m) = @_; _check(Test::More::unlike($g, $re, $m), 1, $m, 'expected no match', "$re", 'got', _s($g)) }
sub is_deeply      { my ($g, $e, $m) = @_; _check(Test::More::is_deeply($g, $e, $m), 1, $m, 'expected', _dump($e), 'got', _dump($g)) }
sub cmp_ok($$$;$)  { my ($g, $op, $e, $m) = @_; _check(Test::More::cmp_ok($g, $op, $e, $m), 1, $m, "expected $op", _s($e), 'got', _s($g)) }
sub _dump { require Data::Dumper; local $Data::Dumper::Indent = 0; local $Data::Dumper::Terse = 1; local $Data::Dumper::Sortkeys = 1; Data::Dumper::Dumper($_[0]) }
# diagnostics attached to the running test (lands in detail/<suite>/<test>.log)
sub note_t { rec('NOTE', $cur // $suite, @_) }

END {
    my $rc = $?;
    if (!$summarised) {
        $summarised = 1;
        if ($cases == 0 && !$filtered) { rec('CRASH', $file, "no test cases ran (load failure?) exit=$rc") }
        elsif ($cur)                   { }   # killed mid-case via exit(): no TEST record -> shell reports ERROR
        rec('SUMMARY', $file, "cases=$cases", "pass=$npass", "fail=$nfail", "asserts=$asserts");
    }
    $? = $rc;
}
1;
