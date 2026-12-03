package PVE::Storage::Common;
use strict;
use warnings;

sub deallocate { die "PVE::Storage::Common::deallocate unavailable in the offline unit shim\n" }

1;
