package Plugins::TrmHjemmeforbindelse::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Player::Client;
use Slim::Utils::Prefs;

sub name { 'PLUGIN_TRMHJEMMEFORBINDELSE' }
sub page { 'plugins/TrmHjemmeforbindelse/settings/basic.html' }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $P = 'Plugins::TrmHjemmeforbindelse::Plugin';

	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !$P->can('_isValidLocalHostHeader')->($req)) {
		$params->{feil} = 'Avvist ugyldig Host/Origin-header (DNS-rebinding-vern). Åpne Lyrion via serverens LAN-IP.';
		$params->{er_lan_klient} = 0;
		$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();
		$params->{rows} = [];
		return $class->SUPER::handler($client, $params, @rest);
	}

	my $peer = defined $httpClient ? $P->can('_extractHttpPeerIp')->($httpClient) : '';
	my $erLan = $P->can('_isLanPeer')->($peer) ? 1 : 0;
	my $erPost = (defined $req && uc($req->method // '') eq 'POST') ? 1 : 0;

	$params->{er_lan_klient} = $erLan;
	$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();

	# Bare Touch-er (fab4) har Hjemmeforbindelse
	my @clients = sort { lc($a->name) cmp lc($b->name) } grep { ($_->model // '') eq 'fab4' } Slim::Player::Client::clients();

	my $keyAction;
	for my $c (@clients) {
		(my $k = lc($c->id)) =~ s/[^0-9a-f]//g;
		for my $hva (qw(sperr tillat)) {
			if ($params->{"h_${k}_$hva"}) {
				$keyAction = [$c, $hva];
				last;
			}
		}
		last if $keyAction;
	}

	my $wantsMutation = (
		($params->{h_form_seen} && $params->{saveSettings})
		|| defined $keyAction
	) ? 1 : 0;

	my $mutationAllowed = 1;
	if ($wantsMutation) {
		if (!$erPost) {
			$params->{feil} = 'Handling krever HTTP POST.';
			$mutationAllowed = 0;
		} elsif (!$erLan) {
			$params->{feil} = 'Sikkerhetssperre: endring av hjemmeforbindelse og nøkler tillates kun direkte fra hjemme-LAN (ikke via tunnel).';
			$mutationAllowed = 0;
		} elsif (!$P->can('verifiserCsrfToken')->($params->{trm_csrf})) {
			$params->{feil} = 'Ugyldig eller utløpt CSRF-token. Last inn siden på nytt.';
			$mutationAllowed = 0;
		} elsif ($P->can('kreverAdminPin')->()) {
			my ($pinOk, $pinFeil) = $P->can('verifiserAdminPin')->($peer, $params->{trm_admin_pin});
			if (!$pinOk) {
				$params->{feil} = $pinFeil;
				$mutationAllowed = 0;
			}
		}
	}

	if ($wantsMutation && $mutationAllowed) {
		if ($params->{h_form_seen} && $params->{saveSettings}) {
			for my $c (@clients) {
				(my $k = lc($c->id)) =~ s/[^0-9a-f]//g;
				next unless defined $params->{"h_${k}_seen"};
				$P->can('settAktiv')->(lc($c->id), $params->{"h_${k}_aktiv"} ? 1 : 0);
			}
			$params->{melding} = 'Innstillinger for hjemmeforbindelse er lagret.' unless defined $keyAction;
		}
		if ($keyAction) {
			my ($c, $hva) = @$keyAction;
			my $feil = $P->can('settNokkel')->(lc($c->id), $hva eq 'sperr' ? 1 : 0);
			if ($feil) {
				$params->{feil} = $feil;
			} else {
				$params->{melding} = $c->name . ': nøkkelen er ' . ($hva eq 'sperr' ? 'sperret.' : 'tillatt igjen.');
			}
		}
	}

	$params->{trm_csrf} = $erLan ? $P->can('hentCsrfToken')->() : '';
	my $nokler = $P->can('nokkelStatus')->();
	my @rows;
	for my $c (@clients) {
		my $mac = lc($c->id);
		(my $k = $mac) =~ s/[^0-9a-f]//g;
		my $m  = $P->can('meldt')->($mac);
		my $ip = ($c->ip // '');
		my $status;
		if ($m && time() - $m->{tid} < 120) { $status = $m->{status} }
		elsif (!$c->connected)             { $status = 'Ingen kontakt' }
		elsif ($ip eq '127.0.0.1')          { $status = 'Via tunnelen' }
		else                                { $status = 'Direkte (ikke meldt)' }
		push @rows, { key => $k, mac => $mac, name => $c->name,
		              aktiv => $P->can('aktiv')->($mac), status => $status,
		              ip => $ip, nokkel => $nokler->{$mac} // 'mangler' };
	}
	$params->{rows} = \@rows;
	return $class->SUPER::handler($client, $params, @rest);
}

1;
