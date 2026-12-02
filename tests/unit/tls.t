#!/usr/bin/perl
# Unit tests for the TLS trust lifecycle of a pinned HTTPS (rest:) storage:
# initial attachment, unrelated edits, valid and invalid fingerprint rotation, missing or invalid
# certificate material (fail closed), system-trust fallback removal and the recovery export.
use strict;
use warnings;
use FindBin;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use lib "$FindBin::Bin/../support";
use ProxTest;

use PVE::Storage;
use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';
our $PLUGIN_NAME = 'PVE::Storage::Custom::ResticPlugin';
# Fixture certificate bodies and fingerprints, assigned below once the plugin has been loaded.
our (%CERT, $FP_A, $FP_B, $FP_NONE);
our %PEM_BODY;   # tag -> serialized certificate body (assigned below, after %CERT and the fingerprints)
our $inlined;    # plugin trust helpers lifted out of the source text below

%CERT = map { $_ => "CERTIFICATE-$_" } map { chr(64 + $_) } 1 .. 26;
%PEM_BODY = (A => $CERT{A}, B => $CERT{B});
# On a PVE host the installed plugin is compiled normally; in the offline suite its helpers are injected.
BEGIN {
    if (($ENV{LOAD_TLS_PLUGIN} // '') eq 'load') {
        require PVE::Storage::Custom::ResticPlugin;
    }
}

# Fingerprints are only computed once the plugin source has been compiled (see "TLS fixtures" below).

# Work inside a private tree: the pin path, endpoint and helpers are all redirected.
our $served;   # fingerprint the endpoint presents; undef means unreachable
our $trusted = 1;   # system trust of the presented certificate (as if it were in the CA store)
my $EP = '';   # set per case: the certificate the endpoint presents
my $dir = tempdir(CLEANUP => 1);
my $PIN = "$dir/etc/pve/priv/storage/test.ca.pem";
my $PW = "$dir/pw";
make_path("$dir/etc/pve/priv/storage");   # the real hook creates this under PVE
{
    open(my $fh, '>', $PW) or die $!; print $fh "pw\n"; close($fh);
    # the real hooks create /etc/pve/priv/storage relative to their own tree: create the test one
    make_path("$dir/etc/pve/priv/storage");
    no warnings 'redefine';
    *PVE::Storage::Custom::ResticPlugin::Restic::pin_path = sub { $PIN };
    # Only the TLS handshake is replaced; the pin write and read-back are the plugin's own code.
    *PVE::Storage::Custom::ResticPlugin::Restic::fetch_server_cert = sub {
        die "no TLS certificate received from backup.example:443\n" if !defined($served);
        return (pem_of($EP), $served, $trusted);
    };
    # The plugin reads a stored pin back with `openssl x509`; the offline suite has no certificate
    # tooling, so the fixture body identifies the certificate instead.
    *PVE::Storage::Custom::ResticPlugin::Restic::certificate_fingerprint = sub {
        my ($pem) = @_;
        my ($body) = $pem =~ m/^-----BEGIN CERTIFICATE-----\n([^\n]+)/m;
        die "no certificate in PEM text\n" if !defined $body;
        return fp_raw($body);
    };
}

# TLS fixtures: a fake SHA-256 fingerprint per certificate body, 32 two-digit groups.
# Distinct fixture bodies ("CERTIFICATE-A"/"CERTIFICATE-B") must map to distinct fingerprints.
sub fp_raw {
    my ($body) = @_;
    my $last = ord(substr($body, -1));
    return join(':', map { sprintf('%02X', ($_ == 1 ? $last : 0x11)) } 1 .. 32);
}
# A realistic-looking fixture certificate body: base64 only, like a real DER payload.
sub pem_of {
    my ($tag) = @_;
    my @lines = ('-----BEGIN CERTIFICATE-----', $PEM_BODY{$tag}, '-----END CERTIFICATE-----');
    return join("\n", @lines) . "\n";
}
sub slurp {
    my ($p) = @_;
    open(my $fh, '<', $p) or return '';
    local $/;
    my $content = <$fh>;
    close($fh);
    return $content // '';
}
($FP_A, $FP_B) = (fp_raw($PEM_BODY{A}), fp_raw($PEM_BODY{B}));
# a fingerprint the server never presents: valid form, matching no served certificate
$FP_NONE = join(':', ('00') x 32);
# fingerprint -> which fixture certificate the test server presents for it

# Compare the pinned certificate body with the expected fixture body, not a derived fingerprint:
# the fingerprint helper's own correctness is covered by tests/unit/catalogue.t.
sub pin_body {
    my $pem = slurp($PIN);
    return undef if !length $pem;
    my ($body) = $pem =~ m/^-----BEGIN CERTIFICATE-----\n(.+)$/m;
    return $body;
}
sub unlink_pin { unlink($PIN) }

sub repo { return 'rest:https://backup.example:443/repo' }
sub scfg { return { 'restic-repo' => repo(), @_ } }
# $check_trust: 1 = attach/activation (the endpoint's trust is verified), 0 = storage update
sub apply { return eval { $PLUGIN_NAME->apply_tls_trust($_[0], $_[1] // 1); 1 } }

sub check { return eval { $PLUGIN_NAME->check_tls_trust($_[0]); 1 } }
sub err { my $e = $@; $e =~ s/\s+$//; return $e }

# Lift the trust hooks out of the plugin source: the module itself needs a full PVE installation.
# LOAD_TLS_PLUGIN=load uses the installed module instead (run on a PVE host).
sub inline_plugin {
    my ($file) = @_;
    return '' if ($ENV{LOAD_TLS_PLUGIN} // '') eq 'load';
    open(my $fh, '<', $file) or die "$file: $!";
    my @lines = <$fh>;
    close($fh);
    # the real plugin module can only be compiled on a PVE host (PVE::Storage::Plugin); there the
    # installed package is used directly instead of the helpers below
    my $text = join('', @lines);
    my $body = '';
    for my $name (qw(check_settings effective_config apply_tls_trust check_tls_trust export_recovery
        on_add_hook on_update_hook)) {
        my ($sub) = $text =~ /^(sub \Q$name\E \{.*?^\}\n)/ms or die "cannot extract sub $name";
        $body .= $sub;
    }
    return $body;
}
$inlined = inline_plugin("$FindBin::Bin/../../src/PVE/Storage/Custom/ResticPlugin.pm");
if (length $inlined) {
    my $package = $PLUGIN_NAME;
    my $code = <<"EOP";
package $package;
use parent qw(PVE::Storage::Plugin);
use strict;
use warnings;
use JSON;
use File::Path;
use Fcntl qw(O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);
use PVE::INotify;
use PVE::Tools;
use PVE::Storage;
use PVE::Storage::Custom::ResticPlugin::Restic;
BEGIN { *RS:: = \\*PVE::Storage::Custom::ResticPlugin::Restic:: }
sub api { return 14 }
# Only the trust hooks are exercised here: repository setup and secrets are host-side concerns.
sub setup_stubs {
    no warnings 'redefine';
    *PVE::Storage::Custom::ResticPlugin::Restic::setup_repository = sub { return };
    *PVE::Storage::Custom::ResticPlugin::Restic::set_secret = sub { return };
}
setup_stubs();
$inlined
1;
EOP
    my $loaded = do { no strict 'refs'; eval $code };
    die "cannot load the plugin trust helpers: $@" if !$loaded;
}

sub create_storage { return $PLUGIN_NAME->create_storage('test', $_[0], %{ $_[1] // {} }) }

# PVE's storage update path (PVE::API2::Storage::Config::update): check_config() keeps only the
# changed options, PVE::Storage::Plugin::on_update_hook_full hands the plugin's on_update_hook those
# changed options, and the plugin must reconstruct the effective configuration from them.
sub update_storage {
    my ($stored, $changed, $sensitive) = @_;
    # the stored section, as PVE has persisted it when the hook runs (under the storage lock)
    local $PVE::Storage::CONFIG = { ids => { test => { %$stored } } };
    return $PLUGIN_NAME->update_storage('test', $stored, $changed, %{ $sensitive // {} });
}

case 'initial-attachment' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    ok(apply(scfg('restic-fingerprint' => $FP_A)), 'attachment with a matching fingerprint succeeds') or note_t(err());
    ok(-f $PIN, 'the server certificate is pinned locally');
    is(pin_body(), $PEM_BODY{A}, 'pin holds the verified server certificate');
    ok(check(scfg('restic-fingerprint' => $FP_A)), 'runtime trust check passes once the pin exists');
};

case 'unrelated-edit-keeps-pin' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    my $stored = create_storage({ 'restic-repo' => repo(), 'restic-fingerprint' => $FP_A,
        'restic-setup' => 'attach', 'restic-password' => 'secret' }, { 'restic-password' => 'secret' });
    is($stored->{'restic-fingerprint'}, $FP_A, 'the fingerprint is stored with the storage');
    my $before = slurp($PIN);
    ($served, $EP) = ('never presented', 'A'); # any endpoint contact during this edit would fail
    # PVE passes only the changed options: the fingerprint is not among them
    my $effective = update_storage($stored, { 'restic-verify' => 'basic', namespace => 'other' });
    is($effective->{'restic-fingerprint'}, $FP_A, 'the effective configuration keeps the fingerprint');
    is(slurp($PIN), $before, 'existing trust material is preserved');
    ok(check($effective), 'runtime trust check still passes');
};

case 'valid-rotation' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    apply(scfg('restic-fingerprint' => $FP_A));
    ($served, $EP) = ($FP_B, 'B');
    ok(apply(scfg('restic-fingerprint' => $FP_B)), 'rotation to the fingerprint of the new certificate succeeds')
        or note_t(err());
    is(pin_body(), $PEM_BODY{B}, 'pin rewritten to the rotated certificate');
    ok(check(scfg('restic-fingerprint' => $FP_B)), 'runtime trust check passes after rotation');
};

case 'invalid-rotation-keeps-working-trust' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    apply(scfg('restic-fingerprint' => $FP_A));
    ($served, $EP) = ($FP_B, 'B');
    ok(!apply(scfg('restic-fingerprint' => $FP_NONE)), 'a fingerprint the server does not present is refused');
    like(err(), qr/does not match restic-fingerprint/, 'refusal says why');
    ok(check(scfg('restic-fingerprint' => $FP_A)), 'the previous configuration keeps its trust material');
    is(pin_body(), $PEM_BODY{A}, 'the failed rotation did not overwrite the pin');
};

case 'rotation-to-unreachable-endpoint' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    apply(scfg('restic-fingerprint' => $FP_A));
    ($served, $EP) = (undef, 'A');
    ok(!apply(scfg('restic-fingerprint' => $FP_B)), 'a rotation that cannot fetch the certificate fails');
    is(pin_body(), $PEM_BODY{A}, 'old trust material is preserved');
};

case 'missing-or-invalid-material-fails-closed' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    my $scfg = scfg('restic-fingerprint' => $FP_A);
    apply($scfg);
    ok(check($scfg), 'baseline: pin present');

    unlink_pin();
    ok(!check($scfg), 'missing pin is refused');
    like(err(), qr/pinned certificate .* is missing/, 'refusal explains the missing material');
    ok(!eval { $R->can('restic_env')->($scfg, 'test', { file => $PW }); 1 },
        'restic is never started without the pinned CA');
    like(err(), qr/is missing/, 'restic_env refuses for the same reason');

    # invalid stored pin: never trusted, and an edit that cannot re-fetch keeps failing closed
    open(my $fh, '>', $PIN) or die $!; print $fh "garbage\n"; close($fh);
    ok(!check($scfg), 'a pin file without a certificate is refused');
    ($served, $EP) = (undef, 'A');
    ok(!apply($scfg), 'an edit with unusable material fails instead of falling back to system trust');
    unlink_pin();

    # a present but malformed fingerprint must never be treated as "no pin"
    ok(!check(scfg('restic-fingerprint' => 'nope')), 'malformed fingerprint fails the runtime check closed');
    ok(!apply(scfg('restic-fingerprint' => 'nope')), 'malformed fingerprint is refused when the storage is saved');
};

case 'system-trust-clears-pin' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    apply(scfg('restic-fingerprint' => $FP_A));
    ok(-f $PIN, 'pinned storage has a pin');
    my $plain = scfg();
    ok(apply($plain), 'clearing the fingerprint is accepted');
    ok(!-f $PIN, 'the stale pin is removed so restic uses system trust again');
    ok(check($plain), 'runtime check passes without a pin');
};

case 'system-trust-requires-a-trusted-certificate' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    local $trusted = 0;
    ok(!apply(scfg()), 'an untrusted certificate is refused without a fingerprint');
    like(err(), qr/set restic-fingerprint to \Q$FP_A\E/, 'the refusal names the fingerprint to verify');
    ok(!-f $PIN, 'a refused attach writes no trust material');
};

case 'fingerprint-requires-https' => sub {
    ok(!apply({ 'restic-repo' => 'rest:http://backup.example/repo', 'restic-fingerprint' => $FP_A }),
        'fingerprint on a plain HTTP repository is refused');
    like(err(), qr/only to rest:https/, 'refusal says why');
    ok(apply({ 'restic-repo' => '/mnt/x/repo', is_mountpoint => '/mnt/x' }), 'local repositories ignore the TLS hook');
};

case 'recovery-export-includes-fingerprint' => sub {
    unlink_pin();
    ($served, $EP) = ($FP_A, 'A');
    my $scfg = scfg('restic-fingerprint' => $FP_A, 'restic-verify' => 'basic', namespace => 'n1');
    apply($scfg);
    my $out = "$dir/export";
    unlink($out);
    ok(eval { $PLUGIN_NAME->export_recovery($scfg, 'test', $out, 0); 1 }, 'export written') or note_t(err());
    like(slurp($out), qr/^repository: \Q@{[repo()]}\E$/m, 'repository exported');
    like(slurp($out), qr/^restic-fingerprint: \Q$FP_A\E$/m, 'fingerprint exported');
    unlike(slurp($out), qr/restic-password/, 'no secret without --include-secrets');

    # the export must not depend on the local pin: it is rebuilt from the configured fingerprint
    unlink_pin();
    my $out2 = "$dir/export2";
    ok(eval { $PLUGIN_NAME->export_recovery($scfg, 'test', $out2, 0); 1 }, 'export works from configuration alone')
        or note_t(err());
    like(slurp($out2), qr/^restic-fingerprint: /m, 'fingerprint survives a lost pin file');
};
