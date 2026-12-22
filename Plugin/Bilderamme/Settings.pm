package Plugins::Bilderamme::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.bilderamme');
$prefs->setValidate({ validator => 'intlimit', low => 5,  high => 7200 }, 'seconds');
$prefs->setValidate({ validator => 'intlimit', low => 1,  high => 168 },  'hours');
$prefs->setValidate({ validator => 'intlimit', low => 10, high => 2000 }, 'max');

sub name  { 'PLUGIN_BILDERAMME' }
sub page  { 'plugins/Bilderamme/settings/basic.html' }
sub prefs { return ($prefs, qw(albums seconds hours max)) }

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
	if ($params->{saveSettings} && defined $params->{pref_albums}) {
		my @all = grep { length } split /[\s,]+/, $params->{pref_albums};
		$params->{pref_albums} = join "\n", @all;
		$params->{badalbums} = [grep { !Plugins::Bilderamme::Album::validUrl($_) } @all];
	}
	my $r = $class->SUPER::handler($client, $params, @rest);
	return $r;
}

sub beforeRender {
	my ($class, $params) = @_;
	$params->{bilderamme_ferdig} = $Plugins::Bilderamme::Plugin::ferdig;
	$params->{bilderamme_totalt} = $Plugins::Bilderamme::Plugin::totalt;
	$params->{bilderamme_status} = $Plugins::Bilderamme::Plugin::status;
}

1;
