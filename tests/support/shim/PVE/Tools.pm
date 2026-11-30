package PVE::Tools;   # test-only stand-in: unit tests exercise pure functions; host-touching calls must not run off-host
use strict; use warnings;
use Exporter 'import';
our @EXPORT_OK = qw(run_command file_read_firstline file_set_contents);
sub run_command { die "PVE::Tools::run_command unavailable in the offline unit shim\n" }
sub file_read_firstline { die "PVE::Tools::file_read_firstline unavailable in the offline unit shim\n" }
sub file_set_contents { die "PVE::Tools::file_set_contents unavailable in the offline unit shim\n" }
1;
