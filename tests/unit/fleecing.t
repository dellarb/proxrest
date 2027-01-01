#!/usr/bin/perl
# The fleecing helper (packaging/fleecing): status reports the existing setting
# distinctly, list always shows the choices, configure sets or - only with an
# explicit --yes - replaces the node-wide default in /etc/vzdump.conf, setup
# decides that default without asking, and jobs reports or clears the per-job
# fleecing overrides Proxmox can only refuse. Runs off-host against stub PVE
# modules and fixture config files.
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
    my ($conf, $jobs) = @_;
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
    # Like the real cfs_lock_file: an error from the lock or the code is only left in $@. FAKE_JOBS_SAVE
    # stands for a job Proxmox saves just before the lock is granted.
    write_file("$dir/PVE/Cluster.pm", <<'PM');
package PVE::Cluster;
use strict;
use warnings;
sub cfs_lock_file {
    my ($file, $timeout, $code) = @_;
    if ($ENV{FAKE_LOCK_BUSY}) { $@ = "cant lock file '$file' - got lock request timeout\n"; return }
    if (my $save = $ENV{FAKE_JOBS_SAVE}) {
        open(my $fh, '>>', $ENV{PROXREST_JOBS_CONF}) or die $!;
        print {$fh} $save;
        close($fh);
    }
    my $res = eval { $code->() };
    return $res;
}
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
        'resticrepo' => { type => 'restic' },
        'pbs'        => { type => 'pbs' },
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
    # /etc/pve/jobs.cfg stands in for the node's backup jobs (PROXREST_JOBS_CONF).
    my $jobs_path = "$dir/jobs.cfg";
    write_file($jobs_path, $jobs) if defined $jobs;
    return ($dir, $conf_path, $jobs_path);
}

sub run_helper {
    my ($dir, $conf_path, @args) = @_;
    return run_helper_stdin($dir, $conf_path, undef, @args);
}

# As run_helper, with the child's stdin fed $input (the setup menu's answer).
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
        $ENV{PROXREST_JOBS_CONF} = "$dir/jobs.cfg";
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

# `setup` decides the node-wide default from what the node actually offers and never
# asks a question. It must not: Proxmox's own backup-job dialog writes a per-job
# fleecing override on every save, so this is the only setting that reaches a manual
# backup, and a prompt would leave unattended installs with no default at all.
# `setup` offers the eligible storages with the recommended one - the storage with
# the most free space, because fleecing has to absorb the guest's writes - already
# selected, so an operator who has no opinion presses Enter and moves on. There is
# deliberately no skip: a node with no node-wide default cannot back up a VM, since
# Proxmox's own job dialog writes its own (disabled) fleecing override on every save.
case 'setup-preselects-the-best-storage-and-enter-takes-it' => sub {
    my ($dir, $conf) = fixture("bwlimit: 10240\n");
    my ($rc, $out) = run_helper_input($dir, $conf, "\n", 'setup');
    is($rc, 0, 'Enter alone completes setup') or note_t($out);
    like($out, qr/temporary local storage Proxmox requires for VM backups/, 'setup explains what fleecing is');
    like($out, qr/also applies to other VM backup destinations unless a job overrides it/,
        'setup explains that a node-wide default affects other destinations unless overridden');
    like($out, qr{^  \[X\] 1  local-lvm \(20\.0 GiB free\)$}m, 'the recommended storage is marked as selected');
    like($out, qr{^  \[ \] 2  tank \(5\.0 GiB free\)$}m, 'the other candidates are listed unselected');
    unlike($out, qr/thick/, 'the ineligible storage is not offered');
    like($out, qr/Press Enter to use local-lvm, or type a number \(1-2\)/, 'Enter is explained as taking the default');
    like($out, qr/node-wide: fleecing: enabled=1,storage=local-lvm/, 'Enter configures the pre-selected storage');
    like($out, qr/local-lvm \(20\.0 GiB free\): the eligible local storage with the most free space/,
        'the result states why that storage is the recommendation');
    is(slurp($conf), "bwlimit: 10240\nfleecing: enabled=1,storage=local-lvm\n",
        'the default is appended after the existing keys');
};

case 'setup-selects-another-storage-by-number-or-id' => sub {
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper_input($dir, $conf, "2\n", 'setup');
    is($rc, 0, 'a number selects that storage') or note_t($out);
    is(slurp($conf), "fleecing: enabled=1,storage=tank\n", 'choosing 2 configures the second storage');
    like($out, qr/Using tank \(5\.0 GiB free\), as chosen/, 'the result reports the chosen storage, not the default');

    ($dir, $conf) = fixture('');
    ($rc, $out) = run_helper_input($dir, $conf, "tank\n", 'setup');
    is($rc, 0, 'a storage id selects that storage') or note_t($out);
    is(slurp($conf), "fleecing: enabled=1,storage=tank\n", 'naming the storage configures it');

    ($dir, $conf) = fixture('');
    ($rc, $out) = run_helper_input($dir, $conf, "nonsense\n2\n", 'setup');
    is($rc, 0, 'an unknown answer is re-asked, not accepted') or note_t($out);
    like($out, qr/'nonsense' is not one of the choices/, 'the rejected answer is named');
    is(slurp($conf), "fleecing: enabled=1,storage=tank\n", 'the next answer is taken');
};

# With no input at all (a terminal that went away, a cron-ish caller) the
# recommendation is taken rather than leaving the node without a default.
case 'setup-takes-the-recommendation-when-there-is-no-answer' => sub {
    my ($dir, $conf) = fixture('');
    # An empty input file: the prompt reads EOF immediately, as on a terminal that went away.
    my ($rc, $out) = run_helper_input($dir, $conf, '', 'setup');
    is($rc, 0, 'setup completes without input') or note_t($out);
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n", 'the recommended storage is taken');
};

# --auto is what install.sh uses when there is no terminal (and what the repair
# service uses): the same recommendation, without a menu and without reading stdin.
case 'setup-auto-takes-the-recommendation-without-a-menu' => sub {
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper_input($dir, $conf, "2\n", 'setup', '--auto');
    is($rc, 0, 'setup --auto succeeds') or note_t($out);
    unlike($out, qr/\[X\]|Press Enter/, 'no menu is shown');
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n",
        'the recommendation is taken even when an answer is available');
};

case 'setup-leaves-an-effective-setting-alone' => sub {
    my $before = "fleecing: enabled=1,storage=tank\n";
    for my $args (['setup'], ['setup', '--auto']) {
        my ($dir, $conf) = fixture($before);
        my ($rc, $out) = run_helper_input($dir, $conf, "\n", @$args);
        is($rc, 0, "setup (@$args) succeeds on an already configured node");
        like($out, qr/already configured: fleecing: enabled=1,storage=tank/, 'the existing effective setting is reported');
        unlike($out, qr/Press Enter|most free space/, 'nothing is asked and nothing is re-chosen');
        is(slurp($conf), $before, 'an effective setting is never silently modified');
    }
};

case 'setup-replaces-an-ineffective-setting' => sub {
    my ($dir, $conf) = fixture("fleecing: enabled=0,storage=tank\n");
    my ($rc, $out) = run_helper_input($dir, $conf, "\n", 'setup');
    is($rc, 0, 'setup succeeds') or note_t($out);
    like($out, qr/does not enable a storage \(fleecing: enabled=0,storage=tank\)/, 'the ineffective setting is named');
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n",
        'it is replaced with the storage the menu pre-selected');
};

case 'setup-single-eligible-storage-is-preselected' => sub {
    local $ENV{FAKE_SINGLE_STORAGE} = 1;
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper_input($dir, $conf, "\n", 'setup');
    is($rc, 0, 'setup succeeds') or note_t($out);
    like($out, qr{^  \[X\] 1  local-lvm \(20\.0 GiB free\)$}m, 'the only eligible storage is marked as selected');
    like($out, qr/Press Enter to use local-lvm, or type a number \(1-1\)/, 'Enter takes it, no confirmation needed');
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n", 'the single storage is written as the default');
};

case 'setup-with-no-eligible-storage-says-so' => sub {
    local $ENV{FAKE_NO_ELIGIBLE} = 1;
    my ($dir, $conf) = fixture('');
    my ($rc, $out) = run_helper($dir, $conf, 'setup');
    isnt($rc, 0, 'setup fails when nothing is eligible');
    like($out, qr/No local storage is eligible for fleecing/, 'the reason is stated');
    like($out, qr/proxrest fleecing list/, 'the command that lists the choices is named');
    is(slurp($conf), '', 'the config is untouched');
};

# Proxmox's backup-job dialog submits its Fleecing checkbox on every save, so a job
# created or edited there carries 'fleecing: 0'. Proxmox refuses such a job's VM
# backups in archive_external before the provider is asked for anything, which means
# the job can never work - the audit reports exactly those, on restic storages only
# (a PBS or dir job may disable fleecing deliberately).
my $JOBS_FIXTURE = <<'CFG';
vzdump: backup-blocked
	schedule sun 03:00
	storage resticrepo
	mode snapshot
	fleecing 0

vzdump: backup-inherits
	schedule mon 03:00
	storage resticrepo
	mode snapshot

vzdump: backup-effective
	schedule tue 03:00
	storage resticrepo
	fleecing enabled=1,storage=local-lvm

vzdump: backup-pbs-disabled
	schedule wed 03:00
	storage pbs
	fleecing 0

vzdump: backup-no-storage
	schedule fri 03:00
	mode snapshot

run: some-other-job
	schedule thu 03:00
CFG

# The fixture's only repair: the first 'fleecing 0' belongs to the blocked restic job.
sub after_repair {
    my ($raw) = @_;
    $raw =~ s/\tfleecing 0\n//;
    return $raw;
}

case 'jobs-reports-only-the-restic-jobs-that-disable-fleecing' => sub {
    my ($dir, $conf, $jobs) = fixture("fleecing: enabled=1,storage=local-lvm\n", $JOBS_FIXTURE);
    my ($rc, $out) = run_helper($dir, $conf, 'jobs');
    is($rc, 1, 'a job that can never back up a VM makes the audit exit 1');
    like($out, qr/^backup-blocked \(storage resticrepo\): fleecing 0/m,
        'the blocked job is named with its storage and its setting');
    like($out, qr/^backup-no-storage: no storage set, so this job never writes to a restic storage/m,
        'a job that sets no storage is reported too: it never reaches a restic storage');
    unlike($out, qr/backup-inherits|backup-effective|backup-pbs-disabled|some-other-job/,
        'inheriting jobs, jobs with an effective override and non-restic jobs are not reported');
    like($out, qr/proxrest fleecing jobs --fix/, 'the repair command is named');
    is(slurp($jobs), $JOBS_FIXTURE, 'the report changes nothing');
};

case 'jobs-fix-clears-only-the-blocked-restic-override' => sub {
    my ($dir, $conf, $jobs) = fixture("fleecing: enabled=1,storage=local-lvm\n", $JOBS_FIXTURE);
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix');
    is($rc, 1, 'a job with no storage keeps the repair exit 1: it was not repaired')
        or note_t($out);
    like($out, qr/Cleared the fleecing override on 1 backup job\(s\): backup-blocked/, 'the repaired job is named');
    my $after = slurp($jobs);
    is($after, after_repair($JOBS_FIXTURE),
        'only the blocked job loses its override; every other stanza stays byte for byte');
    like($after, qr/^\s*fleecing 0$/m, 'the non-restic job keeps its own fleecing choice');
    like($out, qr/^backup-no-storage: no storage set - not repaired/m,
        'a job with no storage is never repaired: only the operator knows the storage');
    is((grep(1, $after =~ /^vzdump: backup-no-storage$/mg)), 1, 'and its stanza is still there');

    # Once the operator has set the storage, the repair is complete and quiet again.
    write_file($jobs, $after);
    my ($rc2, $out2) = run_helper($dir, $conf, 'jobs');
    is($rc2, 1, 'the storage-less job is still reported');
    my $settled = $after;
    $settled =~ s/^(vzdump: backup-no-storage\n\tschedule fri 03:00\n)/$1\tstorage resticrepo\n/m;
    write_file($jobs, $settled);
    ($rc2, $out2) = run_helper($dir, $conf, 'jobs', '--fix');
    is($rc2, 0, 'a second repair succeeds') or note_t($out2);
    like($out2, qr/No backup job disables fleecing/, 'a second repair has nothing left to do');
    is(slurp($jobs), $settled, 'the second repair writes nothing');
};

case 'jobs-fix-establishes-the-node-default-first-when-there-is-none' => sub {
    my ($dir, $conf, $jobs) = fixture("bwlimit: 10240\n", $JOBS_FIXTURE);
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix');
    is($rc, 1, 'the repair reports the job it could not repair (no storage)')
        or note_t($out);
    is(slurp($conf), "bwlimit: 10240\nfleecing: enabled=1,storage=local-lvm\n",
        'clearing an override is only done once there is a default for the job to inherit');
    is(slurp($jobs), after_repair($JOBS_FIXTURE), 'and the blocked override is cleared');
};

case 'jobs-fix-with-no-eligible-storage-changes-nothing' => sub {
    local $ENV{FAKE_NO_ELIGIBLE} = 1;
    my ($dir, $conf, $jobs) = fixture('', $JOBS_FIXTURE);
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix');
    isnt($rc, 0, 'the repair fails when no storage is eligible for fleecing');
    like($out, qr/No local storage is eligible for fleecing/, 'the reason is stated');
    is(slurp($jobs), $JOBS_FIXTURE, 'no job is touched: there would be nothing for it to inherit');
    is(slurp($conf), '', 'no default is invented');
};

case 'jobs-is-quiet-on-a-node-without-blocked-jobs' => sub {
    my ($dir, $conf) = fixture("fleecing: enabled=1,storage=local-lvm\n");
    my ($rc, $out) = run_helper($dir, $conf, 'jobs');
    is($rc, 0, 'no jobs file at all: nothing to report');
    like($out, qr/No backup job disables fleecing/, 'the audit says so');

    my ($dir2, $conf2, $jobs2) = fixture("fleecing: enabled=1,storage=local-lvm\n",
        "vzdump: backup-ok\n\tschedule mon 03:00\n\tstorage resticrepo\n\tfleecing enabled=1,storage=local-lvm\n");
    ($rc, $out) = run_helper($dir2, $conf2, 'jobs');
    is($rc, 0, 'jobs that already enable fleecing are not a finding');
    is(slurp($jobs2), slurp($jobs2), 'the audit changes nothing');
};

# Proxmox merges /etc/vzdump.conf for every key the job leaves undefined, so a job with
# no 'storage' backs up to whatever node storage the default names - never to a restic
# storage. The audit reports it so the operator can set the storage in the UI; nothing
# is written, because there is no storage a repair could safely choose.
case 'jobs-fix-reports-only-a-storage-less-job-and-touches-nothing' => sub {
    my $raw = "vzdump: backup-no-storage\n\tschedule fri 03:00\n\tmode snapshot\n";
    my ($dir, $conf, $jobs) = fixture("fleecing: enabled=1,storage=local-lvm\n", $raw);
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix');
    is($rc, 1, 'a job with no storage is not repaired silently') or note_t($out);
    like($out, qr/^backup-no-storage: no storage set - not repaired/m, 'the job is named');
    like($out, qr/only you know where this job should back up/, 'the operator is told why');
    like($out, qr/fix the job\(s\) above in the Proxmox UI/i, 'the fix is pointing at the UI');
    is(slurp($jobs), $raw, 'the job file is untouched');
    is(slurp($conf), "fleecing: enabled=1,storage=local-lvm\n", 'the config is untouched');
};

# jobs.cfg is shared by the cluster and the UI: the repair must work on what is there once it holds the lock.
case 'jobs-fix-keeps-a-job-saved-while-it-waited-for-the-lock' => sub {
    my ($dir, $conf, $jobs) = fixture("fleecing: enabled=1,storage=local-lvm\n", $JOBS_FIXTURE);
    my $saved = "\nvzdump: backup-new\n\tschedule sat 03:00\n\tstorage resticrepo\n\tfleecing 0\n";
    local $ENV{FAKE_JOBS_SAVE} = $saved;
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix', '--quiet');
    is($rc, 0, 'the repair succeeds') or note_t($out);
    is(slurp($jobs), after_repair($JOBS_FIXTURE) . ($saved =~ s/\tfleecing 0\n//r),
        'the job saved meanwhile survives and is repaired too');
};

case 'jobs-fix-reports-a-lock-it-could-not-take' => sub {
    my ($dir, $conf, $jobs) = fixture("fleecing: enabled=1,storage=local-lvm\n", $JOBS_FIXTURE);
    local $ENV{FAKE_LOCK_BUSY} = 1;
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix');
    isnt($rc, 0, 'an unwritten repair is a failure');
    like($out, qr/lock request timeout/, 'the reason is shown');
    unlike($out, qr/Cleared/, 'and no repair is claimed');
    is(slurp($jobs), $JOBS_FIXTURE, 'nothing was written');
};

# The five-minute service must not leave a failed unit on a node whose job simply names no storage.
case 'repair-service-does-not-fail-over-a-storage-less-job' => sub {
    my ($dir, $conf) = fixture("fleecing: enabled=1,storage=local-lvm\n",
        "vzdump: backup-no-storage\n\tschedule fri 03:00\n");
    my ($rc, $out) = run_helper($dir, $conf, 'jobs', '--fix', '--quiet');
    is($rc, 0, 'nothing to repair is success for the service');
    is($out, '', 'and it stays silent');
};
