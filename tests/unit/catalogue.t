#!/usr/bin/perl
# Unit tests for recovery-point grouping/validation. Run on a PVE host:
#   prove -I src tests/unit/
use strict;
use warnings;
use Test::More;

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

my $U1 = '11111111-1111-4111-8111-111111111111';
my $U2 = '22222222-2222-4222-8222-222222222222';
my $n = 0;
sub snap {
    my ($uuid, $component, %over) = @_;
    my %t = (ns => 'h1', type => 'qemu', vmid => 100, guest => 'g1', %over);
    my @tags = ('pve-restic', 'schema:' . ($over{schema} // 1), map { "$_:$t{$_}" } grep { $_ ne 'schema' && $_ ne 'extra' } sort keys %t);
    push @tags, "backup:$uuid", "component:$component";
    push @tags, @{ $over{extra} } if $over{extra};
    @tags = grep { !/^(time|parts):/ || $component eq 'commit' } @tags;
    return { id => sprintf('%064x', ++$n), time => "2026-01-01T00:00:0${n}Z", hostname => 'n1',
        tags => \@tags, summary => { total_bytes_processed => 10 } };
}
sub commit { my ($uuid, $parts, %o) = @_; snap($uuid, 'commit', %o, extra => ["time:1700000000", "parts:$parts", @{ $o{extra} // [] }]) }

# complete point
my ($p, $rej, $inc) = $R->can('group_points')->([snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config')]);
is(scalar(@$p), 1, 'complete point listed');
is($p->[0]{volname}, "backup/qemu/100/2023-11-14T22:13:20Z/$U1", 'volname reconstructed from repository alone');
is($p->[0]{size}, 20, 'size = sum of components');

# no commit -> incomplete, not listed
($p, $rej, $inc) = $R->can('group_points')->([snap($U1, 'disk-a'), snap($U1, 'config')]);
is(scalar(@$p), 0, 'uncommitted not listed');
is(scalar(@$inc), 1, 'uncommitted reported as incomplete');

# missing component
($p, $rej) = $R->can('group_points')->([snap($U1, 'disk-a'), commit($U1, 'disk-a+config')]);
is(scalar(@$p), 0, 'missing component rejected');
like($rej->[0]{reason}, qr/missing component 'config'/, 'reason');

# duplicate component (ambiguous)
($p, $rej) = $R->can('group_points')->([snap($U1, 'disk-a'), snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config')]);
like($rej->[0]{reason}, qr/ambiguous/, 'duplicate component rejected');

# duplicate commit
($p, $rej) = $R->can('group_points')->([snap($U1, 'config'), commit($U1, 'config'), commit($U1, 'config')]);
like($rej->[0]{reason}, qr/duplicate commit/, 'duplicate commit rejected');

# foreign component (other guest lineage with same backup uuid)
($p, $rej) = $R->can('group_points')->([snap($U1, 'config', guest => 'g2'), commit($U1, 'config')]);
like($rej->[0]{reason}, qr/foreign 'guest'/, 'foreign component rejected');

# unknown schema
($p, $rej) = $R->can('group_points')->([snap($U1, 'config'), commit($U1, 'config', schema => 2)]);
like($rej->[0]{reason}, qr/unsupported schema/, 'unknown schema rejected');

# malformed parts / path-ish component names
($p, $rej) = $R->can('group_points')->([snap($U1, 'config'), commit($U1, '../etc')]);
like($rej->[0]{reason}, qr/malformed part/, 'malformed part rejected');

# malformed vmid / type
($p, $rej) = $R->can('group_points')->([snap($U1, 'config', vmid => '1;rm'), commit($U1, 'config', vmid => '1;rm')]);
is(scalar(@$p), 0, 'malformed vmid rejected');

# unrelated snapshots ignored entirely
($p, $rej, $inc) = $R->can('group_points')->([{ id => 'f' x 64, tags => ['other-app'], time => 'x' }]);
is(scalar(@$p) + scalar(@$rej) + scalar(@$inc), 0, 'unrelated snapshots ignored');

# two points, colliding VMID + timestamp but different uuid -> distinct volnames
($p) = $R->can('group_points')->([snap($U1, 'config'), commit($U1, 'config'), snap($U2, 'config', ns => 'h2'), commit($U2, 'config', ns => 'h2')]);
is(scalar(@$p), 2, 'same vmid/time from two namespaces both listed');
isnt($p->[0]{volname}, $p->[1]{volname}, 'volnames unique despite vmid/time collision');

# archive name parsing
my $a = $R->can('parse_archive_name')->("backup/lxc/101/2026-01-01T00:00:00Z/$U2");
is_deeply([$a->{type}, $a->{vmid}, $a->{uuid}], ['lxc', 101, $U2], 'parse archive name');
for my $bad ("qemu/100/x/$U1", "qemu/12/2026-01-01T00:00:00Z/$U1", "qemu/100/2026-01-01T00:00:00Z/../../x",
             "vm/100/2026-01-01T00:00:00Z/$U1") {
    ok(!eval { $R->can('parse_archive_name')->($bad); 1 }, "reject archive name '$bad'");
}

# tag value validation (no separators / injection)
ok($R->can('safe_value')->('pve-dev'), 'plain namespace ok');
ok(!$R->can('safe_value')->($_), "reject tag value '$_'") for ('a,b', 'a b', '', 'x:y', "a\nb", '-lead');

# repository location: no embedded credentials, local must be absolute
ok(!eval { $R->can('repo_location')->({ 'restic-repo' => 'rest:http://u:p@h:8000/r' }); 1 }, 'reject credentials in URL');
ok(!eval { $R->can('repo_location')->({ 'restic-repo' => 'relative/path' }); 1 }, 'reject relative path');
ok(eval { $R->can('repo_location')->({ 'restic-repo' => 'rest:https://h:8000/r' }); 1 }, 'accept https REST');

# redaction
unlike($R->can('redact')->('rest:http://user:secret@host/repo'), qr/secret/, 'redact URL credentials');

done_testing();
