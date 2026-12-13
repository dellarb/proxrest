#!/usr/bin/perl
# Unit tests for the storage plugin's own property declarations:
#   tests/run.sh schema
#
# PVE's storage SectionConfig merges a plugin's properties() into the schema PVE already
# built from PVE::Storage::Plugin. A plugin that repeats a property the base class defines
# makes PVE refuse to load that plugin -
#   Error loading storage plugin "...": duplicate property 'shared' - already defined in '<base>'
# - and every storage of that type is then skipped from /etc/pve/storage.cfg. So PVE's base
# properties are off limits here; what its own "Shared" label means for a restic repository
# is documented in docs/recovery.md instead.
use strict;
use warnings;
use FindBin;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../support";
use ProxTest;

# PVE::Storage::Plugin's base property list (private()->{propertyList}) on the target PVE
# release. Kept here because the offline suite has no PVE sources; a name belongs here only
# if the base class really defines it.
my @BASE_PROPERTIES = qw(
    type storage nodes content disable shared subdir preallocation content-dirs
    max-protected-backups options port snapshot-as-volume-chain
);

# Loading the plugin class also loads its backup provider, whose PVE::BackupProvider base
# exists only on a PVE host and is irrelevant to the storage schema. Stand in for that one
# module so the real ResticPlugin (properties/options) compiles offline.
my $stand_in = tempdir(CLEANUP => 1);
make_path("$stand_in/PVE/Storage/Custom/ResticPlugin");
open my $provider, '>', "$stand_in/PVE/Storage/Custom/ResticPlugin/Provider.pm" or die $!;
print {$provider} "package PVE::Storage::Custom::ResticPlugin::Provider;\n1;\n";
close $provider or die $!;
unshift @INC, $stand_in;

require PVE::Storage::Custom::ResticPlugin;
my $PLUGIN = 'PVE::Storage::Custom::ResticPlugin';

case 'plugin-properties-do-not-shadow-pve-base-properties' => sub {
    my $own = $PLUGIN->properties();
    my @collisions = grep { my $name = $_; grep { $_ eq $name } @BASE_PROPERTIES } sort keys %$own;
    is(scalar(@collisions), 0,
        'a plugin property may not repeat a base PVE property'
            . (@collisions ? ' (' . join(', ', @collisions) . ')' : ''));
    ok($own->{'restic-repo'}, 'the plugin still declares its own repository property');
};

case 'shared-stays-a-pve-owned-property' => sub {
    my $own = $PLUGIN->properties();
    ok(!exists $own->{shared}, "'shared' is PVE's own property and is not redeclared");
    ok($PLUGIN->options()->{shared}, "the plugin still accepts the 'shared' option");
};
