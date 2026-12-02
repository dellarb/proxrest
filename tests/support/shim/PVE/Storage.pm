package PVE::Storage;   # test-only stand-in: the hook tests supply the stored configuration directly
use strict;
use warnings;

our $CONFIG = {};   # { ids => { storeid => scfg } }

sub config { return $CONFIG }

sub storage_config {
    my ($cfg, $storeid, $noerr) = @_;
    my $scfg = $cfg->{ids}->{$storeid};
    die "storage '$storeid' does not exist\n" if !$scfg && !$noerr;
    return $scfg;
}

1;
