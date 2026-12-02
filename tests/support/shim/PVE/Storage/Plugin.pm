package PVE::Storage::Plugin;   # test-only stand-in: the offline suite exercises pure functions only
use strict; use warnings;
sub new { my ($class, @a) = @_; return bless { @a }, $class }
sub prune_mark_backup_group { die "PVE::Storage::Plugin::prune_mark_backup_group is not available in the offline unit shim\n" }
1;
