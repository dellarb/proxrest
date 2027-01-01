package PVE::Storage::Custom::ResticPlugin::Damage;

# Tell the operator, through Proxmox's own notification system, about backups that the
# restore list hides. Run from backup jobs only: browsing never notifies.

use strict;
use warnings;

use PVE::Tools ();
use PVE::Storage::Custom::ResticPlugin::Restic;

BEGIN { *RS:: = \*PVE::Storage::Custom::ResticPlugin::Restic:: }

my $MIN_INCOMPLETE_AGE = 86400;    # same as 'proxrest cleanup': younger may still be running
my $MAX_LISTED = 20;

# uuid => { id, status, detail } for every backup that is confirmed unusable right now
sub scan {
    my ($scfg, $storeid) = @_;
    # complete: a partial listing would make good backups look damaged, so die instead
    my (undef, $rejected, $incomplete, $snaps)
        = RS::recovery_points($scfg, $storeid, use_cache => 1, complete => 1);

    my %found = map {
        $_->{uuid} => { id => substr($_->{uuid}, 0, 8), status => 'damaged', detail => $_->{reason} }
    } @$rejected;

    # no component left means leftover notes of a deleted backup, not a backup
    my ($old) = RS::select_orphans([grep { $_->{members} } @$incomplete], $snaps, time(), $MIN_INCOMPLETE_AGE);
    # a lock holder may be a writer, or a removal that has only deleted the commit so far
    if (@$old && !grep { $_->{state} ne 'stale' } RS::lock_holders($scfg, $storeid)) {
        $found{ $_->{uuid} } = {
            id => substr($_->{uuid}, 0, 8),
            status => 'incomplete',
            detail => 'never finished, or only partly removed',
        } for @$old;
    }
    return \%found;
}

# The only state: the ids last notified, so a nightly job does not repeat itself.
sub state_file {
    my ($storeid) = @_;
    return RS::cache_dir($storeid, 1) ? "$RS::CACHE_ROOT/$storeid/notified-damaged" : undef;
}

sub send_notification {
    my ($data) = @_;
    require PVE::Notify;
    PVE::Notify::warning('proxrest-damaged', { %{ PVE::Notify::common_template_data() }, %$data },
        { type => 'proxrest-damaged', hostname => $data->{node}, storage => $data->{storage} });
}

sub report {
    my ($scfg, $storeid, $node, $logfunc) = @_;
    my $found = scan($scfg, $storeid);

    my $file = state_file($storeid);
    my %known = map { $_ => 1 }
        split /\n/, (defined($file) && -f $file ? PVE::Tools::file_get_contents($file) : '');

    if (grep { !$known{$_} } keys %$found) {
        # look twice: another node may have been removing a backup during the first look
        my $again = scan($scfg, $storeid);
        delete @$found{ grep { !$again->{$_} } keys %$found };
    }

    my @ids = sort keys %$found;
    if (grep { !$known{$_} } @ids) {
        my @listed = @ids > $MAX_LISTED ? @ids[0 .. $MAX_LISTED - 1] : @ids;
        send_notification({
            storage => $storeid,
            node => $node,
            count => scalar(@ids),
            backups => [@$found{@listed}],
            more => @ids - @listed,
        });
        $logfunc->('warn', scalar(@ids) . " damaged or incomplete backup(s) on '$storeid' are not restorable;"
            . " notification sent. Details: proxrest list $storeid");
    }

    return if !defined($file);
    # also forgets backups that are gone or healthy again, so a recurrence is reported
    if (@ids) {
        PVE::Tools::file_set_contents($file, join('', map { "$_\n" } @ids), 0600);
    } else {
        unlink $file;
    }
}

1;
