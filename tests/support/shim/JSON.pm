package JSON;   # test-only stand-in so unit tests run off a PVE host; core JSON::PP has the same API used here
use strict; use warnings;
use JSON::PP ();
our @ISA = ('JSON::PP');
my %alias = (to_json => 'encode_json', from_json => 'decode_json');
sub import {
    my $c = caller;
    my @want = @_ > 1 ? @_[1 .. $#_] : qw(encode_json decode_json);
    no strict 'refs';
    for my $name (@want) {
        my $impl = $alias{$name} // $name;
        die "JSON: $name is not exported by this test stand-in\n" if !JSON::PP->can($impl);
        *{"${c}::$name"} = \&{"JSON::PP::$impl"};
    }
}
# The real JSON module is a thin wrapper that also exposes the functions
# package-qualified, so `require JSON; JSON::decode_json(...)` works as well.
sub encode_json { JSON::PP::encode_json($_[0]) }
sub decode_json { JSON::PP::decode_json($_[0]) }
sub to_json     { JSON::PP::encode_json($_[0]) }
sub from_json   { JSON::PP::decode_json($_[0]) }
sub true () { JSON::PP::true() }
sub false () { JSON::PP::false() }
1;
