#!/bin/bash
# Exercise actual filesystem objects under a private restore mount path.
. "$(dirname "$0")/lib.sh"
NAME=hostile-restore-paths
if perl - > "$RESULTS/$NAME.log" 2>&1 <<'PERL'
use strict;
use warnings;
use File::Path qw(make_path remove_tree);
use POSIX qw(mkfifo);
use PVE::Storage::Custom::ResticPlugin::Provider;
my $dir = '/run/pve-restic/mnt-' . $$ . '-abcdef01/m';
my $base = "$dir/ids/aaaaaaaa";
make_path($base);
END { remove_tree($dir =~ s!/m$!!r) if defined $dir; }
open(my $f, '>', "$base/regular") or die $!;
print $f 'x';
close $f;
symlink('regular', "$base/link") or die $!;
mkdir "$base/directory" or die $!;
mkfifo("$base/fifo", 0600) or die $!;
my $p = bless { mount => { dir => $dir } }, 'PVE::Storage::Custom::ResticPlugin::Provider';
for my $name (qw(link directory fifo)) {
    my $ok = eval { $p->component_path({ name => $name, file => "/$name", snapshot_id => 'a' x 64, size => 1 }); 1 };
    die "wrong result for $name: $@" if $ok || $@ !~ /component file '\/$name' not found in mounted snapshot/;
    print "PASS $name rejected as missing or non-regular component\n";
}
$p->component_path({ name => 'regular', file => '/regular', snapshot_id => 'a' x 64, size => 1 });
print "PASS regular file accepted\n";
PERL
then
  record "$NAME" PASS "symlink, directory and FIFO rejected with expected reason; regular file accepted"
else
  record "$NAME" FAIL "see $RESULTS/$NAME.log"
  exit 1
fi
