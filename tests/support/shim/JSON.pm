package JSON;   # test-only stand-in so unit tests run off a PVE host; core JSON::PP has the same API used here
use strict; use warnings;
use JSON::PP ();
our @ISA = ('JSON::PP');
sub import { my $c = caller; no strict 'refs'; *{"${c}::$_"} = \&{"JSON::PP::$_"} for qw(encode_json decode_json) }
sub true () { JSON::PP::true() }
sub false () { JSON::PP::false() }
1;
