package Plugins::TrmTouchBoard::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Control::Request;

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my $prefs = preferences('plugin.trmtouchboard');

sub name  { 'PLUGIN_TRMTOUCHBOARD' }
sub page  { 'plugins/TrmTouchBoard/settings/basic.html' }
sub prefs { return ($prefs, qw(roon_ip)) }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !Plugins::TrmTouchBoard::Plugin::_isValidLocalHostHeader($req)) {
		$params->{feil} = _tr($client, 'PLUGIN_TRMTOUCHBOARD_ERR_HOST_ORIGIN');
		$params->{er_lan_klient} = 0;
		$params->{krever_admin_pin} = Plugins::TrmTouchBoard::Plugin::kreverAdminPin();
		delete $params->{saveSettings};
	} else {
		my $peer = defined $httpClient ? Plugins::TrmTouchBoard::Plugin::_extractHttpPeerIp($httpClient) : '';
		my $erLan = (!defined($httpClient) && !Plugins::TrmTouchBoard::Plugin::_hasSshTunnelExposure()) ? 1 : (Plugins::TrmTouchBoard::Plugin::_isLanPeer($peer) ? 1 : 0);
		my $erPost = (!defined($req) || uc($req->method // '') eq 'POST') ? 1 : 0;
		$params->{er_lan_klient} = $erLan;
		$params->{krever_admin_pin} = Plugins::TrmTouchBoard::Plugin::kreverAdminPin();
		if ($params->{saveSettings}) {
			if (!$erPost) {
				$params->{feil} = _tr($client, 'PLUGIN_TRMTOUCHBOARD_ERR_HTTP_POST');
				delete $params->{saveSettings};
			} elsif (!$erLan) {
				$params->{feil} = _tr($client, 'PLUGIN_TRMTOUCHBOARD_ERR_TUNNEL_ROON');
				delete $params->{saveSettings};
			} elsif (!Plugins::TrmTouchBoard::Plugin::verifiserCsrfToken($params->{trm_csrf})) {
				$params->{feil} = _tr($client, 'PLUGIN_TRMTOUCHBOARD_ERR_CSRF');
				delete $params->{saveSettings};
			} elsif (Plugins::TrmTouchBoard::Plugin::kreverAdminPin()) {
				my ($pinOk, $pinFeil) = Plugins::TrmTouchBoard::Plugin::verifiserAdminPin($peer, $params->{trm_admin_pin});
				if (!$pinOk) {
					$params->{feil} = $pinFeil;
					delete $params->{saveSettings};
				}
			}
		}
		$params->{trm_csrf} = $erLan ? Plugins::TrmTouchBoard::Plugin::hentCsrfToken() : '';
	}
	my %can;
	for my $c (qw(nrk_live st_books pc_list)) {
		my $r = Slim::Control::Request::executeRequest(undef, ['can', 'trm', $c, '?']);
		$can{$c} = ($r && $r->getResult('_can')) ? 1 : 0;
	}
	$params->{svc} = \%can;
	$params->{board_count} = scalar keys %{ $prefs->get('boards') || {} };
	return $class->SUPER::handler($client, $params, @rest);
}

1;
