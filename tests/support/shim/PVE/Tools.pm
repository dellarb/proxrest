package PVE::Tools;   # test-only stand-in: unit tests exercise pure functions; host-touching calls must not run off-host
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(run_command file_read_firstline file_set_contents file_get_contents);

# Host-touching: tests override this (no TLS handshake, no lock handling off-host).
sub run_command { die "PVE::Tools::run_command unavailable in the offline unit shim\n" }

sub file_get_contents {
    my ($path, $limit) = @_;
    open(my $fh, '<', $path) or die "cannot read '$path': $!\n";
    local $/;
    my $content = <$fh>;
    close($fh);
    $content = '' if !defined($content);
    $content = substr($content, 0, $limit) if defined($limit) && length($content) > $limit;
    return $content;
}

sub file_read_firstline {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "cannot open '$path': $!\n";
    my $line = <$fh>;
    close($fh);
    return undef if !defined($line);
    chomp $line;
    return $line;
}

# Mirrors the real helper: write a temporary file first and rename it into place.
sub file_set_contents {
    my ($path, $data, $perm) = @_;
    my $tmp = "$path.tmp-$$";
    open(my $fh, '>', $tmp) or die "cannot write '$tmp': $!\n";
    print $fh $data or do { my $e = $!; close($fh); unlink($tmp); die "cannot write '$tmp': $e\n" };
    close($fh) or die "cannot write '$tmp': $!\n";
    chmod($perm, $tmp) if defined($perm);
    rename($tmp, $path) or do { my $e = $!; unlink($tmp); die "cannot rename '$tmp' to '$path': $e\n" };
    return;
}
1;
