package Plugins::TrmHjemmeforbindelse::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Player::Client;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub name { 'PLUGIN_TRMHJEMMEFORBINDELSE' }
sub page { 'plugins/TrmHjemmeforbindelse/settings/basic.html' }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $P = 'Plugins::TrmHjemmeforbindelse::Plugin';

	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !$P->can('_isValidLocalHostHeader')->($req)) {
		$params->{feil} = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_ERR_INVALID_HOST');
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

	# Squeezebox Touch (fab4) and Squeezebox Radio (baby) support Home Connection
	my @allClients = Slim::Player::Client::clients();
	my @clients = sort { lc($a->name) cmp lc($b->name) } grep { ($_->model // '') =~ /^(?:fab4|baby)$/ } @allClients;
	my $mobilDevs = eval { preferences('plugin.trmmobilserver')->get('devices') } || {};
	$mobilDevs = {} unless ref($mobilDevs) eq 'HASH';
	my @otherClients = sort { lc($a->name) cmp lc($b->name) } grep {
		($_->model // '') !~ /^(?:fab4|baby)$/ && !exists $mobilDevs->{lc($_->id)}
	} @allClients;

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
			$params->{feil} = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_ERR_POST_REQUIRED');
			$mutationAllowed = 0;
		} elsif (!$erLan) {
			$params->{feil} = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_ERR_LAN_ONLY');
			$mutationAllowed = 0;
		} elsif (!$P->can('verifiserCsrfToken')->($params->{trm_csrf})) {
			$params->{feil} = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_ERR_INVALID_CSRF');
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
		if ($params->{h_form_seen} && ($params->{saveSettings} || defined $keyAction)) {
			for my $c (@clients) {
				(my $k = lc($c->id)) =~ s/[^0-9a-f]//g;
				if (defined $params->{"h_${k}_seen"}) {
					$P->can('settAktiv')->(lc($c->id), $params->{"h_${k}_aktiv"} ? 1 : 0);
				}
				if (defined $params->{"h_${k}_gseen"}) {
					$P->can('settGruppe')->(lc($c->id), $params->{"h_${k}_gruppe"});
				}
			}
			for my $c (@otherClients) {
				(my $k = lc($c->id)) =~ s/[^0-9a-f]//g;
				next unless defined $params->{"h_${k}_gseen"};
				$P->can('settGruppe')->(lc($c->id), $params->{"h_${k}_gruppe"});
			}
			$params->{melding} = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_SAVED') unless defined $keyAction;
		}
		if ($keyAction) {
			my ($c, $hva) = @$keyAction;
			my $feil = $P->can('settNokkel')->(lc($c->id), $hva eq 'sperr' ? 1 : 0);
			if ($feil) {
				$params->{feil} = $feil;
			} else {
				$params->{melding} = _tr(
					$client,
					$hva eq 'sperr' ? 'PLUGIN_TRMHJEMMEFORBINDELSE_KEY_BLOCKED_MSG' : 'PLUGIN_TRMHJEMMEFORBINDELSE_KEY_ALLOWED_MSG',
					$c->name
				);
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
		elsif (!$c->connected)             { $status = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_STATUS_NO_CONTACT') }
		elsif ($ip eq '127.0.0.1')          { $status = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_STATUS_VIA_TUNNEL') }
		else                                { $status = _tr($client, 'PLUGIN_TRMHJEMMEFORBINDELSE_STATUS_DIRECT_UNREPORTED') }
		push @rows, {
			key           => $k,
			mac           => $mac,
			name          => $c->name,
			aktiv         => $P->can('aktiv')->($mac),
			reise_tillatt => $P->can('erReiseTillatt')->($mac),
			gruppe        => $P->can('gruppeFor')->($mac),
			status        => $status,
			ip            => $ip,
			nokkel        => $nokler->{$mac} // 'mangler',
		};
	}
	my @otherRows;
	my $harOtherGruppe = 0;
	for my $c (@otherClients) {
		my $mac = lc($c->id);
		(my $k = $mac) =~ s/[^0-9a-f]//g;
		my $gr = $P->can('gruppeFor')->($mac);
		$harOtherGruppe = 1 if length($gr);
		push @otherRows, {
			key    => $k,
			mac    => $mac,
			name   => $c->name,
			gruppe => $gr,
		};
	}
	$params->{rows}             = \@rows;
	$params->{other_rows}       = \@otherRows;
	$params->{har_other_gruppe} = $harOtherGruppe;
	return $class->SUPER::handler($client, $params, @rest);
}

1;
