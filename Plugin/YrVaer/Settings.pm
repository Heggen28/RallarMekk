package Plugins::YrVaer::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.yrvaer');

$prefs->setValidate({ validator => 'numlimit', low => -90,  high => 90  }, 'lat');
$prefs->setValidate({ validator => 'numlimit', low => -180, high => 180 }, 'lon');
# sted 2 og 3 kan stå tomme
my $tall = sub { my $m = shift; sub { defined $_[1] && ($_[1] eq '' || $_[1] =~ /^-?\d{1,3}(?:\.\d{1,4})?$/ && abs($_[1]) <= $m) } };
$prefs->setValidate({ validator => $tall->(90)  }, qw(lat2 lat3));
$prefs->setValidate({ validator => $tall->(180) }, qw(lon2 lon3));
$prefs->setValidate({ validator => 'intlimit', low => 15, high => 360 }, 'minutes');

sub name { 'PLUGIN_YRVAER' }
sub page { 'plugins/YrVaer/settings/basic.html' }
sub prefs { return ($prefs, qw(place lat lon place2 lat2 lon2 place3 lat3 lon3 minutes)) }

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

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	if ($params->{saveSettings} && !_canSave($httpClient, $response)) {
		delete $params->{saveSettings};
	}
	if ($params->{saveSettings}) {
		for my $p (map { ("pref_lat$_", "pref_lon$_") } '', 2, 3) {
			next unless defined $params->{$p};
			$params->{$p} =~ s/,/./;
			$params->{$p} =~ s/^\s+|\s+$//g;
			# MET ber om høyst fire desimaler
			$params->{$p} = sprintf('%.4f', $params->{$p}) if $params->{$p} =~ /^-?\d+\.\d{5,}$/;
		}
	}
	return $class->SUPER::handler($client, $params, @rest);
}

1;
