#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use lib "$FindBin::Bin/../support";
use ProxTest;
use JSON;

# Same offline provider stand-in as schema.t.
my $stand_in = tempdir(CLEANUP => 1);
make_path("$stand_in/PVE/Storage/Custom/ResticPlugin");
open my $provider, '>', "$stand_in/PVE/Storage/Custom/ResticPlugin/Provider.pm" or die $!;
print {$provider} "package PVE::Storage::Custom::ResticPlugin::Provider;\n1;\n";
close $provider or die $!;
unshift @INC, $stand_in;
require PVE::Storage::Custom::ResticPlugin;
my $P = 'PVE::Storage::Custom::ResticPlugin';
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

sub listing {
    return {
        headers => { 'content-type' => 'application/vnd.x.restic.rest.v2' },
        content => encode_json($_[0]),
    };
}

case 'rest-v2-counts-stored-bytes' => sub {
    my $sum = $P->can('rest_listing_bytes');
    is($sum->(listing([{ name => 'a' x 64, size => 123 },
        { name => 'b' x 64, size => 456 }])), 579, 'sum all stored objects');
    is($sum->(listing([])), 0, 'empty type');
    ok(!eval { $sum->({ headers => {}, content => '[]' }); 1 }, 'no v2 response is unknown');
    ok(!eval { $sum->(listing(['a' x 64])); 1 }, 'v1 names are not sizes');
    ok(!eval { $sum->(listing([{ name => 'a' x 64, size => -1 }])); 1 }, 'negative size refused');
    ok(!eval { $sum->(listing([{ name => 'a' x 64, size => 1 },
        { name => 'a' x 64, size => 1 }])); 1 }, 'duplicate object refused');
};

case 'local-repository-bytes-not-logical-size' => sub {
    my $dir = tempdir(CLEANUP => 1);
    make_path("$dir/repo/data/ab");
    for my $file (["$dir/repo/config", 'config'], ["$dir/repo/data/ab/pack", 'x' x 123],
        ["$dir/unrelated", 'y' x 1000]) {
        open my $fh, '>', $file->[0] or die $!;
        print {$fh} $file->[1];
        close $fh or die $!;
    }
    symlink "$dir/unrelated", "$dir/repo/link" or die $!;
    my $scfg = { 'restic-repo' => "$dir/repo" };
    my $initial = $R->can('local_session')->($scfg, 'usage-test', setup => 1);
    $scfg->{is_mountpoint} = $initial->{mount};
    my $session = $R->can('check_mount_guard')->($scfg, 'usage-test');
    is($P->can('local_usage')->($session), 129, 'counts repository files, not symlink targets or siblings');
};

case 'status-and-cache' => sub {
    no warnings 'redefine';
    my $dir = tempdir(CLEANUP => 1);
    local *PVE::Storage::Custom::ResticPlugin::Restic::usage_cache_file = sub { "$dir/usage.json" };
    my $calls = 0;
    local *PVE::Storage::Custom::ResticPlugin::rest_usage = sub { ++$calls; return 123456 };
    local *PVE::Storage::Custom::ResticPlugin::check_connection = sub { 1 };
    my $scfg = { 'restic-repo' => 'rest:https://example.test/repo/' };
    is_deeply([$P->status('usage-test', $scfg, {})], [0, 0, 123456, 1], 'remote used is independent of capacity');
    is_deeply([$P->status('usage-test', $scfg, {})], [0, 0, 123456, 1], 'cached usage');
    is($calls, 1, 'does not query again on next poll');
    $scfg->{'restic-repo'} .= 'changed/';
    $P->status('usage-test', $scfg, {});
    is($calls, 2, 'configuration change invalidates usage cache');
    local *PVE::Storage::Custom::ResticPlugin::rest_usage = sub { die "unavailable\n" };
    $scfg->{'restic-repo'} .= 'failed/';
    is_deeply([$P->status('usage-test', $scfg, {})], [0, 0, 0, 1], 'usage failure leaves reachable storage active');
    local *PVE::Storage::Custom::ResticPlugin::check_connection = sub { 0 };
    is_deeply([$P->status('usage-test', $scfg, {})], [0, 0, 0, 0], 'unreachable storage stays inactive');
};

case 'usage-cache-outside-the-catalogue-directory' => sub {
    my $root = tempdir(CLEANUP => 1);
    local $PVE::Storage::Custom::ResticPlugin::Restic::CACHE_ROOT = $root;
    my $file = $R->can('usage_cache_file')->('usage-store');
    is($file, "$root/usage-store/usage.json", 'the usage cache lives beside the catalogue directory');
    my $dir = $R->can('cache_dir')->('usage-store', 1);
    is($dir, "$root/usage-store/catalogue", 'catalogue directory unchanged');
    my @entries = glob("$dir/*.json");
    ok(@entries == 0, 'the usage cache is not a catalogue entry');
    is($R->can('usage_cache_file')->('bad/id'), undef, 'unusable store id has no usage cache');
};
