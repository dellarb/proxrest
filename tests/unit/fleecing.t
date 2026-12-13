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
    mkdir "$dir/PVE/Storage" or die $!;
    mkdir "$dir/PVE/VZDump" or die $!;
    # The real 'backup-fleecing' format is registered by PVE::VZDump::Common, not by
    # PVE::Storage; the helper must load that module or parsing every fleecing value fails.
    write_file("$dir/PVE/VZDump/Common.pm", <<'PM');
package PVE::VZDump::Common;
use strict;
use warnings;
use PVE::JSONSchema;
PVE::JSONSchema::register_format('backup-fleecing', {
    enabled => { type => 'boolean', default => 0, optional => 1 },
    storage => { type => 'string', optional => 1 },
});
1;
PM
    # PVE keeps the storage registry on PVE::Storage::Plugin: a plugin class is registered there
    # when Proxmox loads it, and a plugin Proxmox refused to load is absent from it.
    write_file("$dir/PVE/Storage/Plugin.pm", <<'PM');
package PVE::Storage::Plugin;
use strict;
use warnings;
our %TYPES = (restic => 1);
sub private { return { plugins => { %TYPES } } }
1;
PM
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
    my $avail = $ENV{FAKE_NO_ELIGIBLE} ? 0 : 1;
    my %info = (
        'local-lvm' => { enabled => 1, active => 1, shared => 0, avail => ($avail ? 20 : 0) * 1024**3, type => 'lvmthin' },
        'tank'      => { enabled => 1, active => 1, shared => 0, avail => ($avail ? 5 : 0) * 1024**3,  type => 'zfspool' },
        'thick'     => { enabled => 1, active => 1, shared => 0, avail => ($avail ? 9 : 0) * 1024**3,  type => 'dir' },
    );
    delete $info{tank} if $ENV{FAKE_SINGLE_STORAGE};
    return \%info;
}
1;
PM
    write_file("$dir/PVE/JSONSchema.pm", <<'PM');
package PVE::JSONSchema;
use strict;
use warnings;

# Only formats registered by a module that was actually loaded can be parsed, exactly
# like the real module ('backup-fleecing' comes from PVE::VZDump::Common).
our %FORMATS;
sub register_format {
    my ($name, $schema) = @_;
    $FORMATS{$name} = $schema;
    return $schema;
}
sub parse_property_string {
    my ($format, $value) = @_;
    die "unknown format '$format'\n" if !$FORMATS{$format};
    my %settings;
    for my $token (split(/,/, $value // '', -1)) {
        next if $token eq '';
        # No trimming: the real parser takes a property string, so whitespace around a
        # key (as in the config line 'fleecing: enabled=1,...') makes it an unknown property.
        die "format error: property '$token' is not defined in schema\n"
            if $token !~ /^([A-Za-z0-9_-]+)=(.*)$/;
        $settings{$1} = $2;
    }
    if (defined(my $enabled = $settings{enabled})) {
        $settings{enabled} = $enabled =~ /^(?:1|true)$/i ? 1 : 0;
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
    return run_helper_stdin($dir, $conf_path, undef, @args);
}

# As run_helper, with the child's stdin fed $input (the setup picker's answer).
sub run_helper_input {
    my ($dir, $conf_path, $input, @args) = @_;
    return run_helper_stdin($dir, $conf_path, $input, @args);
}

sub run_helper_stdin {
    my ($dir, $conf_path, $input, @args) = @_;
    my $out = "$dir/out";
    open my $fh, '>', $out or die $!;
    close $fh;
    write_file("$dir/input", $input) if defined $input;
    my $pid = fork // die "fork: $!";
    if (!$pid) {
        open STDOUT, '>', $out or exit 127;
        open STDERR, '>&', \*STDOUT;
        open STDIN, '<', "$dir/input" or exit 127 if defined $input;
        $ENV{PROXREST_VZDUMP_CONF} = $conf_path;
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

# The installer's post-APT check asks PVE's own storage registry (read-only: no storage is
# defined or changed and no repository is contacted), where a plugin Proxmox refused to load
# is simply absent - as on beta11, where every restic section was skipped as an unsupported
# type. A node with no restic repository configured at all still registers the type.
case 'storage-types-reports-the-pve-registry' => sub {
    my ($dir, $conf) = fixture(undef);
    my ($rc, $out) = run_helper($dir, $conf, 'storage-types');
    is($rc, 0, 'storage-types succeeds on a fresh node with no restic repository configured');
    like($out, qr/^restic$/m, 'the registry lists the storage type Proxmox registered');

    # Proxmox refuses the plugin: the type is not in the registry the installer reads.
    my $stub = slurp("$dir/PVE/Storage/Plugin.pm");
    $stub =~ s/^our %TYPES = \(restic => 1\);$/our %TYPES = ();/m or die 'fixture registry line not found';
    write_file("$dir/PVE/Storage/Plugin.pm", $stub);
    ($rc, $out) = run_helper($dir, $conf, 'storage-types');
    is($rc, 0, 'an unregistered plugin is reported as a missing type, not as an error');
    unlike($out, qr/^restic$/m, 'a plugin Proxmox did not register is absent from the registry');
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

# `setup` is the interactive picker shared by the installer (after APT) and
# `proxrest fleecing setup`: it reads one answer from stdin, prompts on
# stderr, and writes through the same configure path.
case 'setup-lists-eligible-storages-with-free-space-and-writes-the-pick' => sub {
    my ($dir, $conf) = fixture("bwlimit: 10240\n");
    my ($rc, $out) = run_helper_input($dir, $conf, "2\n", 'setup');
    is($rc, 0, 'setup succeeds') or note_t($out);
    like($out, qr/temporary local storage Proxmox requires for VM backups/, 'setup explains what fleecing is');
    like($out, qr/also applies to other VM backup destinations unless a job overrides it/,
        'setup explains that a node-wide default affects other destinations unless overridden');
    like($out, qr{^   \(1\)  local-lvm \(20\.0 GiB free\)$}m, "setup lists local-lvm as option 1 with its free space");
    like($out, qr{^   \(2\)  tank \(5\.0 GiB free\)$}m, "setup lists tank as option 2 with its free space");
    like($out, qr{^   \(0\)  skip for now$}m, 'setup offers 0 to skip');
    unlike($out, qr/thick/, 'setup does not offer the ineligible storage');
    like($out, qr/now configured node-wide: fleecing: enabled=1,storage=tank/, 'setup reports the chosen storage');
    is(slurp($conf), "bwlimit: 10240\nfleecing: enabled=1,storage=tank\n", 'the pick is written as the node-wide default');
};

case 'setup-skipping-leaves-the-config-and-names-the-interactive-command' => sub {
    my $before = "bwlimit: 10240\n";
    my ($dir, $conf) = fixture($before);
    my ($rc, $out) = run_helper_input($dir, $conf, "-\n", 'setup');
    is($rc, 0, 'skipping with - succeeds');
    is(slurp($conf), $before, 'the config is untouched when skipped');
    like($out, qr/manual VM backups will fail without a node-wide fleecing default/,
        'skipping warns that manual VM backups will fail without a node-wide default');
    like($out, qr/Run in a terminal to choose interactively: proxrest fleecing setup/,
        'skipping names the command that brings the picker back in a terminal');

    ($rc, $out) = run_helper_input($dir, $conf, "\n", 'setup');
    is($rc, 0, 'skipping with an empty answer succeeds when several storages are eligible');
    is(slurp($conf), $before, 'the config is still untouched');
};

case 'setup-preserves-an-effective-setting-without-prompting' => sub {
    my $before = "fleecing: enabled=1,storage=local-lvm\n";
    my ($dir, $conf) = fixture($before);
    my ($rc, $out) = run_helper_input($dir, $conf, "tank\n", 'setup');
    is($rc, 0, 'setup succeeds on an already configured node');
    like($out, qr/already configured node-wide: fleecing: enabled=1,storage=local-lvm/,
        'the existing effective setting is reported');
    unlike($out, qr/Choose the storage|Storage id/, 'no prompt is shown');
    is(slurp($conf), $before, 'the existing setting is preserved, never silently modified');
};

case 'setup-replaces-an-ineffective-setting-only-after-a-pick' => sub {
    my $before = "fleecing: enabled=0,storage=local-lvm\n";
    my ($dir, $conf) = fixture($before);
    my ($rc, $out) = run_helper_input($dir, $conf, "-\n", 'setup');
    is($rc, 0, 'skipping succeeds');
    like($out, qr/existing fleecing setting does not enable a storage/, 'the ineffective setting is named');
    is(slurp($conf), $before, 'skipping leaves the ineffective setting untouched');

    ($dir, $conf) = fixture($before);
    ($rc, $out) = run_helper_input($dir, $conf, "tank\n", 'setup');
    is($rc, 0, 'picking a storage succeeds') or note_t($out);
    is(slurp($conf), "fleecing: enabled=1,storage=tank\n",
        'answering the prompt replaces the ineffective line (the pick is the confirmation)');
};

case 'setup-single-eligible-storage-is-the-recommended-default-needing-confirmation' => sub {
    local $ENV{FAKE_SINGLE_STORAGE} = 1;
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper_input($dir, $conf, "\n", 'setup');
    is($rc, 0, 'confirming the single storage succeeds') or note_t($out);
    like($out, qr/Only one local storage is eligible for fleecing: local-lvm \(20\.0 GiB free\)/,
        'the single eligible storage is named with its free space');
    like($out, qr/recommended default/, 'it is offered as the recommended default');
    like($out, qr/Use local-lvm as the node-wide fleecing default\? \[Y\/n\]/,
        'using it takes an explicit confirmation');
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n", 'confirming writes it as the default');

    ($dir, $conf) = fixture('');
    ($rc, $out) = run_helper_input($dir, $conf, "n\n", 'setup');
    is($rc, 0, 'declining succeeds');
    is(slurp($conf), '', 'declining leaves the config untouched');
    like($out, qr/proxrest fleecing setup/, 'declining names the command that brings the picker back');

    ($dir, $conf) = fixture('');
    ($rc, $out) = run_helper_input($dir, $conf, "y\n", 'setup');
    is($rc, 0, 'answering y confirms too') or note_t($out);
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n", 'y writes the single storage as the default');
};

case 'setup-with-no-eligible-storage-says-so' => sub {
    local $ENV{FAKE_NO_ELIGIBLE} = 1;
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper_input($dir, $conf, "\n", 'setup');
    isnt($rc, 0, 'setup fails when nothing is eligible');
    like($out, qr/No local storage is eligible for fleecing/, 'the reason is stated');
    like($out, qr/proxrest fleecing setup/, 'the interactive command is named for when one exists');
    is(slurp($conf), '', 'the config is untouched');
};
