#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;

case 'assert-fail' => sub {
    note_t('probe note');
    is(1 + 1, 3, 'sum is three');
};
case 'abort' => sub {
    print STDERR "about to abort at tests/unit/zz-probe.t line 14.\n";
    POSIX::_exit(7);
};
case 'after' => sub { ok(1, 'never reached') };
