package Plugins::TrmPocketCasts::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

my $prefs = preferences('plugin.trmpocketcasts');

sub name { 'PLUGIN_TRMPOCKETCASTS' }
sub page { 'plugins/TrmPocketCasts/settings/basic.html' }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !Plugins::TrmPocketCasts::Plugin::_isValidLocalHostHeader($req)) {
		$params->{feil} = $client
			? cstring($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_HOST_ORIGIN')
			: string('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_HOST_ORIGIN');
		$params->{er_lan_klient} = 0;
		$params->{krever_admin_pin} = Plugins::TrmPocketCasts::Plugin::kreverAdminPin();
		$params->{accounts} = [];
		return $class->SUPER::handler($client, $params, @rest);
	}
	my $peer = defined $httpClient ? Plugins::TrmPocketCasts::Plugin::_extractHttpPeerIp($httpClient) : '';
	my $erLan = (!defined($httpClient) && !Plugins::TrmPocketCasts::Plugin::_hasSshTunnelExposure()) ? 1 : (Plugins::TrmPocketCasts::Plugin::_isLanPeer($peer) ? 1 : 0);
	$params->{er_lan_klient} = $erLan;
	$params->{krever_admin_pin} = Plugins::TrmPocketCasts::Plugin::kreverAdminPin();
	$params->{trm_csrf} = $erLan ? Plugins::TrmPocketCasts::Plugin::hentCsrfToken() : '';
	my $all = $prefs->get('accounts_pocketcasts') || {};
	$params->{accounts} = [ map { { id => $_, label => $all->{$_}{label} || $_, email => $all->{$_}{email} || '' } } sort keys %$all ];
	return $class->SUPER::handler($client, $params, @rest);
}

1;
