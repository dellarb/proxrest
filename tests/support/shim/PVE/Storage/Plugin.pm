package PVE::Storage::Plugin;   # test-only stand-in: the offline suite never runs host-side code
use strict;
use warnings;

sub new { my ($class, @a) = @_; return bless { @a }, $class }

# PVE's storage-type registry: SectionConfig registers a plugin class here when it loads, so a
# plugin Proxmox refused to load is simply absent - which is exactly what the installer verifies
# after APT. Test files set this; nothing here contacts a storage or a repository.
our %TYPES;
sub types { return { %TYPES } }

sub prune_mark_backup_group {
    die "PVE::Storage::Plugin::prune_mark_backup_group is not available in the offline unit shim\n";
}

# PVE's option handling, reduced to what the plugin's hooks rely on:
#   api < 13: on_update_hook($storeid, $opts, %sensitive) with the CHANGED options only
#   api >= 13: on_update_hook_full($storeid, $scfg, $opts, $delete, $sensitive); the plugin then gets
#              the effective merged configuration ($scfg) and the changed options ($opts)
sub on_update_hook_full {
    my ($class, $storeid, $scfg, $update, $delete, $sensitive) = @_;
    return $class->on_update_hook($storeid, $scfg, $sensitive->%*);
}

# Storage create: check_config(create => 1) plus the add hook (PVE merge order: options into scfg).
sub create_storage {
    my ($class, $storeid, $param, %sensitive) = @_;
    my $opts = $class->check_config($storeid, $param, 1, 1);
    $class->on_add_hook($storeid, $opts, %sensitive);
    return $opts;
}

# Storage update as PVE::API2::Storage::Config performs it.
sub update_storage {
    my ($class, $storeid, $stored, $param, %sensitive) = @_;
    my $scfg = { %$stored };
    my $opts = $class->check_config($storeid, $param, 0, 1);
    $class->on_update_hook_full($storeid, $scfg, $opts, undef, { %sensitive });
    my $effective = { %$scfg, %$opts };
    return $effective;
}

# Every Restic storage option is a string here; the real check is PVE::JSONSchema's.
sub check_config {
    my ($class, $storeid, $param, $create, $skip) = @_;
    return { %$param };
}

# PVE 9.3.1's storage_config() returns a section-local copy; the hooks must not rely on it being
# the full stored configuration.
sub section_local_config { }

1;
