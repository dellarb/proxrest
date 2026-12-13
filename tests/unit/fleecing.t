#!/usr/bin/perl
# The fleecing helper (packaging/fleecing): status reports the existing setting
# distinctly, list always shows the choices, and configure sets or - only with
# an explicit --yes - replaces the node-wide default in /etc/vzdump.conf.
# Runs off-host against stub PVE modules and a fixture config file.
use strict;
use warnings;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;

my $ROOT = "$FindBin::Bin/../..";
my $HELPER = "$ROOT/packaging/fleecing";

sub write_file {
    my ($path, $content) = @_;
    open my $file, '>', $path or die "$path: $!";
    print {$file} $content;
    close $file or die "$path: $!";
}

sub slurp {
    my ($path) = @_;
    open my $file, '<', $path or return '';
    local $/;
    return <$file> // '';
}

# The helper judges effectiveness with PVE's own backup-fleecing parser
# (PVE::JSONSchema::parse_property_string, including its verification that an
# enabled fleecing names a storage), so the fixture stands that in for the
# values under test. The helper itself holds no second parser.
#
# A minimal PVE::Storage/PVE::Tools stand-in: two eligible storages
# (local-lvm, and a sparse zpool) and one ineligible (a thick dir).
sub fixture {
    my ($conf) = @_;
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/PVE" or die $!;
    write_file("$dir/PVE/Storage.pm", <<'PM');
package PVE::Storage;
use strict;
use warnings;
sub config {
    return { ids => {
        'local-lvm' => { type => 'lvmthin' },
        'tank'      => { type => 'zfspool', sparse => 1 },
        'thick'     => { type => 'dir', preallocation => 'full' },
    } };
}
sub storage_info {
    my ($cfg, $content) = @_;
    return {
        'local-lvm' => { enabled => 1, active => 1, shared => 0, avail => 20 * 1024**3, type => 'lvmthin' },
        'tank'      => { enabled => 1, active => 1, shared => 0, avail => 5 * 1024**3,  type => 'zfspool' },
        'thick'     => { enabled => 1, active => 1, shared => 0, avail => 9 * 1024**3,  type => 'dir' },
    };
}
1;
PM
    write_file("$dir/PVE/JSONSchema.pm", <<'PM');
package PVE::JSONSchema;
use strict;
use warnings;
sub parse_property_string {
    my ($format, $value) = @_;
    die "unknown format '$format'\n" if $format ne 'backup-fleecing';
    my %settings;
    for my $token (split(/,/, $value // '')) {
        $token =~ s/^\s+//;
        $token =~ s/\s+$//;
        next if $token eq '';
        if ($token =~ /^([A-Za-z0-9_-]+)\s*=\s*(.*)$/) {
            $settings{$1} = $2;
        } else {
            $settings{enabled} = $token;
        }
    }
    if (defined $settings{enabled}) {
        $settings{enabled} = lc($settings{enabled}) eq 'true' ? 1
            : lc($settings{enabled}) eq 'false' ? 0
            : $settings{enabled} ? 1 : 0;
    }
    die "'storage' parameter is required when 'enabled' is set\n"
        if $settings{enabled} && !length($settings{storage} // '');
    return \%settings;
}
1;
PM
    write_file("$dir/PVE/Tools.pm", <<'PM');
package PVE::Tools;
use strict;
use warnings;
sub import { return }
sub file_get_contents {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot read '$path': $!";
    local $/;
    my $content = <$fh>;
    close $fh;
    return defined $content ? $content : '';
}
sub file_set_contents {
    my ($path, $data, $perm) = @_;
    my $tmp = "$path.tmp-$$";
    open my $fh, '>', $tmp or die "cannot write '$tmp': $!";
    print {$fh} $data or die "cannot write '$tmp': $!";
    close $fh or die "cannot write '$tmp': $!";
    chmod($perm, $tmp) if defined $perm;
    rename($tmp, $path) or die "cannot rename '$tmp' to '$path': $!";
    return;
}
1;
PM
    my $conf_path = "$dir/vzdump.conf";
    write_file($conf_path, $conf) if defined $conf;
    return ($dir, $conf_path);
}

sub run_helper {
    my ($dir, $conf_path, @args) = @_;
    my $out = "$dir/out";
    open my $fh, '>', $out or die $!;
    close $fh;
    my $pid = fork // die "fork: $!";
    if (!$pid) {
        open STDOUT, '>', $out or exit 127;
        open STDERR, '>&', \*STDOUT;
        $ENV{PVE_RESTIC_VZDUMP_CONF} = $conf_path;
        $ENV{PERL5LIB} = $dir;
        exec('perl', "-I$dir", $HELPER, @args);
        exit 127;
    }
    waitpid $pid, 0;
    return ($? >> 8, slurp($out));
}

case 'status-distinguishes-absent-ineffective-and-effective' => sub {
    my ($dir, $conf) = fixture("bwlimit: 10240\n");
    my ($rc, $out) = run_helper($dir, $conf, 'status');
    is($rc, 2, 'no fleecing line: status exits 2');
    is($out, '', 'no fleecing line: status prints nothing');

    ($dir, $conf) = fixture("fleecing: enabled=0,storage=local-lvm\n");
    ($rc, $out) = run_helper($dir, $conf, 'status');
    is($rc, 1, 'a disabled fleecing line: status exits 1');
    like($out, qr/^fleecing: enabled=0,storage=local-lvm$/, 'a disabled fleecing line: status prints it');

    ($dir, $conf) = fixture("fleecing: enabled=1,storage=local-lvm\n");
    ($rc, $out) = run_helper($dir, $conf, 'status');
    is($rc, 0, 'an effective fleecing line: status exits 0');
    like($out, qr/^fleecing: enabled=1,storage=local-lvm$/, 'an effective fleecing line: status prints it');

    ($dir, $conf) = fixture(undef);
    ($rc, $out) = run_helper($dir, $conf, 'status');
    is($rc, 2, 'no config file at all: status exits 2');
};

case 'list-shows-choices-whether-configured-or-not' => sub {
    my ($dir, $conf) = fixture("fleecing: enabled=1,storage=local-lvm\n");
    my ($rc, $out) = run_helper($dir, $conf, 'list');
    is($rc, 0, 'list succeeds on a configured node');
    like($out, qr/^local-lvm /m, 'list still offers the eligible storages');
    like($out, qr/^tank /m, 'list offers the sparse pool too');
    unlike($out, qr/^thick /m, 'list omits the ineligible storage');
};

case 'configure-sets-the-default' => sub {
    my ($dir, $conf) = fixture("bwlimit: 10240\n");
    my ($rc, $out) = run_helper($dir, $conf, 'configure', 'local-lvm');
    is($rc, 0, 'configure succeeds') or note_t($out);
    is(slurp($conf), "bwlimit: 10240\nfleecing: enabled=1,storage=local-lvm\n",
        'the default is appended after the existing keys');

    ($dir, $conf) = fixture(undef);
    ($rc, $out) = run_helper($dir, $conf, 'configure', 'tank');
    is($rc, 0, 'configure creates a missing config file');
    is(slurp($conf), "fleecing: enabled=1,storage=tank\n", 'the new file holds just the fleecing line');
};

case 'configure-refuses-to-replace-without-yes' => sub {
    my $before = "bwlimit: 10240\nfleecing: enabled=1,storage=local-lvm\n";
    my ($dir, $conf) = fixture($before);
    my ($rc, $out) = run_helper($dir, $conf, 'configure', 'tank');
    isnt($rc, 0, 'reconfiguring without --yes fails');
    like($out, qr/already exists/, 'the refusal names the existing setting');
    like($out, qr/configure tank --yes/, 'the refusal shows the confirming command');
    is(slurp($conf), $before, 'the file is untouched');
};

case 'configure-with-yes-replaces-the-existing-line' => sub {
    my ($dir, $conf) = fixture("bwlimit: 10240\nfleecing: enabled=0,storage=local-lvm\nscript: /bin/true\n");
    my ($rc, $out) = run_helper($dir, $conf, 'configure', 'tank', '--yes');
    is($rc, 0, 'reconfiguring with --yes succeeds') or note_t($out);
    is(slurp($conf), "bwlimit: 10240\nfleecing: enabled=1,storage=tank\nscript: /bin/true\n",
        'the line is replaced in place, other keys preserved');

    ($dir, $conf) = fixture("fleecing: enabled=1,storage=local-lvm\nfleecing: enabled=0,storage=tank\n");
    ($rc, $out) = run_helper($dir, $conf, 'configure', 'local-lvm', '--yes');
    is($rc, 0, 'replacing duplicate lines succeeds');
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n",
        'duplicate fleecing lines collapse to one');
};

case 'configure-rejects-ineligible-storage' => sub {
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper($dir, $conf, 'configure', 'thick');
    isnt($rc, 0, 'an ineligible storage is refused');
    like($out, qr/no longer eligible/, 'the refusal says why');
    is(slurp($conf), '', 'the file is untouched');

    ($rc, $out) = run_helper($dir, $conf, 'configure', 'nosuch');
    isnt($rc, 0, 'an unknown storage is refused');
};
