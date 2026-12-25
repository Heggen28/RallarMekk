package Plugins::TrmNrkRadio::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

my $prefs = preferences('plugin.trmnrkradio');
my $SLOTS = 20;

sub name  { 'PLUGIN_TRMNRKRADIO' }
sub page  { 'plugins/TrmNrkRadio/settings/basic.html' }
sub prefs { return ($prefs, qw(use_icecast)) }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub _hasSshTunnelExposure {
	return 1 if -d '/usr/local/etc/ssh/tunnel' || -d '/etc/trm-ssh-tunnel' || -f '/usr/local/sbin/trm-tunnel-nokkel.sh';
	my $devs = eval { preferences('plugin.trmmobilserver')->get('devices') };
	return 1 if ref($devs) eq 'HASH' && scalar(keys %$devs) > 0;
	my $ute = eval { preferences('plugin.trmmobilserver')->get('ute') };
	return 1 if ref($ute) eq 'ARRAY' && scalar(@$ute) > 0;
	return 1 if !ref($ute) && defined($ute) && $ute =~ /\S/;
	return 0;
}

sub _canSave {
	my ($httpClient, $response) = @_;
	my $req = defined $response ? eval { $response->request } : undef;
	return 0 if defined $req && uc($req->method // '') ne 'POST';
	return 1 if !defined($httpClient) && !_hasSshTunnelExposure();
	my $peer = '';
	$peer = eval { $httpClient->peerhost } if ref($httpClient);
	$peer = $Slim::Web::HTTP::peeraddr{$httpClient} if !defined($peer) || !length($peer);
	$peer //= '';
	$peer =~ s/^\s+|\s+$//g;
	$peer =~ s/^::ffff://i;
	$peer = $1 if $peer =~ /^(\d+\.\d+\.\d+\.\d+):\d+$/;
	return 0 unless length $peer;
	if ($peer eq '127.0.0.1' || $peer eq '::1' || $peer =~ /^127\./) {
		return _hasSshTunnelExposure() ? 0 : 1;
	}
	return 1;
}

# Hvert felt sender «type|id|navn», der type er nrk_live (kanal) eller nrk_pod (podkast, serie har id «serie:<id>»).
sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	if ($params->{saveSettings} && !_canSave($httpClient, $response)) {
		delete $params->{saveSettings};
	}
	if ($params->{saveSettings}) {
		$params->{pref_use_icecast} = $params->{pref_use_icecast} ? 1 : 0;
		my (@favs, %seen);
		for my $n (1 .. $SLOTS) {
			my $v = $params->{"fav_$n"} // '';
			my ($kind, $ref, $name) = split /\|/, $v, 3;
			next unless $kind && ($kind eq 'nrk_live' || $kind eq 'nrk_pod') && defined $ref && $ref ne '';
			next if $seen{"$kind|$ref"}++;
			push @favs, { kind => $kind, ref => $ref, name => (defined $name && $name ne '' ? $name : $ref) };
		}
		$prefs->set('favorites', \@favs);
	}
	my @favs = grep { ref($_) eq 'HASH' && $_->{ref} } @{ $prefs->get('favorites') || [] };
	$params->{fav_slots} = [ map { my $f = $favs[$_ - 1]; { n => $_, value => ($f ? "$f->{kind}|$f->{ref}|$f->{name}" : '') } } 1 .. $SLOTS ];
	$params->{fav_channels} = [ map { { value => "nrk_live|$_->{id}|$_->{name}", name => $_->{name} } } @{ Plugins::TrmNrkRadio::Api::channels_static() } ];
	$params->{fav_pods} = [ map { { value => "$_->{kind}|$_->{ref}|$_->{name}", name => $_->{name} . ' ' . ($_->{ref} =~ /^serie:/ ? _tr($client, 'PLUGIN_TRMNRKRADIO_TYPE_SERIES') : _tr($client, 'PLUGIN_TRMNRKRADIO_TYPE_PODCAST')) } } grep { $_->{kind} eq 'nrk_pod' } @favs ];
	return $class->SUPER::handler($client, $params, @rest);
}

1;
