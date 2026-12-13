#!/usr/bin/perl
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP;
use lib "$FindBin::Bin/../support";
use ProxTest;

sub write_file {
    my ($path, $content) = @_;
    open my $file, '>', $path or die "$path: $!";
    print {$file} $content;
    close $file or die "$path: $!";
}

sub release {
    my ($tag, $published_at, @assets) = @_;
    return {
        tag_name => $tag,
        published_at => $published_at,
        prerelease => ($tag =~ /-beta/ ? JSON::PP::true : JSON::PP::false),
        assets => [map { { name => $_, state => 'uploaded' } } @assets],
    };
}

sub install_with {
    my ($tamper, @releases) = @_;
    my $dir = tempdir(CLEANUP => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    write_file("$dir/releases.json", encode_json(\@releases));
    write_file("$dir/pve-restic.deb", $tamper ? 'damaged package' : 'test package');
    write_file("$dir/SHA256SUMS", sha256_hex('test package') . "  pve-restic.deb\n");
    write_file("$dir/id", "#!/bin/sh\necho 0\n");
    write_file("$dir/apt-get", <<'SH');
#!/bin/sh
set -eu
# Every call must wait for a held lock instead of failing on it.
[ "$1" = -o ] && [ "$2" = DPkg::Lock::Timeout=120 ] || { echo "No lock wait: $*" >&2; exit 1; }
shift 2
case "$*" in
    update) touch "$FIXTURE_DIR/apt-called" ;;
    'install -y ./pve-restic.deb')
        [ -f "$FIXTURE_DIR/apt-called" ] && [ -f ./pve-restic.deb ] ;;
    *) exit 1 ;;
esac
SH
    write_file("$dir/curl", <<'SH');
#!/bin/sh
set -eu
until [ "$#" -eq 1 ]; do
    if [ "$1" = -o ]; then
        output=$2
        shift
    fi
    shift
done
case "$1" in
    'https://api.github.com/repos/dellarb/proxrest/releases?per_page=100&page=1')
        cat "$FIXTURE_DIR/releases.json" ;;
    https://github.com/dellarb/proxrest/releases/download/v1.2.4-beta1/pve-restic.deb|\
    https://github.com/dellarb/proxrest/releases/download/v1.2.4-beta1/SHA256SUMS)
        cp "$FIXTURE_DIR/${1##*/}" "$output" ;;
    *) echo "Unexpected download: $1" >&2; exit 1 ;;
esac
SH
    chmod 0755, map { "$dir/$_" } qw(curl id apt-get);

    my $status = system('sh', '-c', 'cat "$1" | sh', 'sh', "$FindBin::Bin/../../install.sh");
    return ($status, -e "$dir/apt-called" ? 1 : 0);
}

my @assets = qw(pve-restic.deb SHA256SUMS);
my $beta = release('v1.2.4-beta1', '2026-12-02T01:00:00Z', @assets);

case 'highest-published-installable-release' => sub {
    my $stable = release('v1.2.3', '2026-12-01T01:00:00Z', @assets);
    my $incomplete = release('v1.2.4-beta2', '2026-12-03T01:00:00Z', $assets[0]);
    my $draft = release('v1.2.4-beta3', '2026-12-04T01:00:00Z', @assets);
    $draft->{draft} = JSON::PP::true;
    is_deeply([install_with(0, $stable, $incomplete, $draft, $beta)], [0, 1],
        'selects the newest complete published release, refreshes APT and installs its package');
};

case 'rejects-bad-checksum-and-missing-release' => sub {
    for my $releases ([$beta], []) {
        my ($status, $apt_called) = install_with(1, @$releases);
        isnt($status, 0, 'installer exits with an error');
        is($apt_called, 0, 'APT was never called');
    }
};

case 'held-apt-lock-explains-rerun-is-safe' => sub {
    my $dir = tempdir(CLEANUP => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    write_file("$dir/id", "#!/bin/sh\necho 0\n");
    write_file("$dir/apt-get", "#!/bin/sh\necho 'E: Could not get lock /var/lib/dpkg/lock-frontend' >&2\nexit 100\n");
    chmod 0755, map { "$dir/$_" } qw(id apt-get);

    my $output = `sh "$FindBin::Bin/../../install.sh" 2>&1`;
    my $status = $? >> 8;
    isnt($status, 0, 'installer exits with an error when APT cannot run');
    like($output, qr/re-running this installer is safe/i,
        'the failure tells the operator that re-running is safe');
};
