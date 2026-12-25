package Plugins::TrmRettigheter::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

my $prefs = preferences('plugin.trmrettigheter');

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub name { 'PLUGIN_TRMRETTIGHETER' }
sub page { 'plugins/TrmRettigheter/settings/basic.html' }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !Plugins::TrmRettigheter::Plugin::_isValidLocalHostHeader($req)) {
		$params->{feil} = _tr($client, 'PLUGIN_TRMRETTIGHETER_ERR_INVALID_HOST');
		$params->{er_lan_klient} = 0;
		$params->{krever_admin_pin} = Plugins::TrmRettigheter::Plugin::kreverAdminPin();
		$params->{rows} = [];
		$params->{alarm_choices} = [];
		return $class->SUPER::handler($client, $params, @rest);
	}
	my $peer = defined $httpClient ? Plugins::TrmRettigheter::Plugin::_extractHttpPeerIp($httpClient) : '';
	my $erLan = (!defined($httpClient) && !Plugins::TrmRettigheter::Plugin::_hasSshTunnelExposure()) ? 1 : (Plugins::TrmRettigheter::Plugin::_isLanPeer($peer) ? 1 : 0);
	my $erPost = (!defined($req) || uc($req->method // '') eq 'POST') ? 1 : 0;
	$params->{er_lan_klient} = $erLan;
	$params->{krever_admin_pin} = Plugins::TrmRettigheter::Plugin::kreverAdminPin();
	my @clients = sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients();
	# Alle alarmkilder Lyrion tilbyr, til nedtrekkslistene for godkjente vekkerlyder
	my $valg  = Plugins::TrmRettigheter::Plugin::alarmChoices($clients[0]);
	my %tittel = map {; $_->{url} => $_->{title} } @$valg;

	# Storytel-valget vises bare når tjenesten er installert
	my $can = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'st_books', '?']);
	my $har_storytel = ($can && $can->getResult('_can')) ? 1 : 0;
	$params->{har_storytel} = $har_storytel;

	my $wantsMutation = ($params->{saveSettings} || $params->{copy_go}) ? 1 : 0;
	my $mutationAllowed = 1;
	if ($wantsMutation) {
		if (!$erPost) {
			$params->{feil} = _tr($client, 'PLUGIN_TRMRETTIGHETER_ERR_POST_REQUIRED');
			$mutationAllowed = 0;
		} elsif (!$erLan) {
			$params->{feil} = _tr($client, 'PLUGIN_TRMRETTIGHETER_ERR_SSH_TUNNEL_WEB');
			$mutationAllowed = 0;
		} elsif (!Plugins::TrmRettigheter::Plugin::verifiserCsrfToken($params->{trm_csrf})) {
			$params->{feil} = _tr($client, 'PLUGIN_TRMRETTIGHETER_ERR_CSRF');
			$mutationAllowed = 0;
		} elsif (Plugins::TrmRettigheter::Plugin::kreverAdminPin()) {
			my ($pinOk, $pinFeil) = Plugins::TrmRettigheter::Plugin::verifiserAdminPin($peer, $params->{trm_admin_pin});
			if (!$pinOk) {
				$params->{feil} = $pinFeil;
				$mutationAllowed = 0;
			}
		}
	}
	if ($wantsMutation && $mutationAllowed) {
		my $all = { %{ $prefs->get('rights') || {} } };
		my $n = Plugins::TrmRettigheter::Plugin::neutral();
		for my $c (@clients) {
			my $id = lc($c->id);
			(my $k = $id) =~ s/[^0-9a-f]//g;
			next unless defined $params->{"r_${k}_seen"};
			my %r;
			for my $f (keys %$n) {
				my $v = $params->{"r_${k}_$f"};
				$r{$f} = ($f =~ /^(window_on|lock_menu|hide_settings|block_favs|app_nrkradio|app_storytel|app_pocketcasts|alarm_restrict)$/) ? ($v ? 1 : 0) : $v;
			}
			# Avkrysningen er skjult uten Storytel: behold det som var lagret
			$r{app_storytel} = Plugins::TrmRettigheter::Plugin::get($id)->{app_storytel} unless $har_storytel;
			# Godkjente vekkerlyder: opptil 5 nedtrekkslister; en kilde som er godkjent fra før beholder navnet
			my %gammel = map {; $_->{url} => $_->{title} } @{ Plugins::TrmRettigheter::Plugin::get($id)->{alarm_allowed} };
			$r{alarm_allowed} = [ map { +{ url => $_, title => $tittel{$_} // $gammel{$_} // $_ } }
			                      grep { defined && length } map { $params->{"r_${k}_alarm_url_$_"} } 1 .. 5 ];
			my $cleaned = Plugins::TrmRettigheter::Plugin::_clean(\%r);
			if (Plugins::TrmRettigheter::Plugin::hasRestrictions($cleaned)) {
				$all->{$id} = $cleaned;
			} else {
				delete $all->{$id};
			}
			Plugins::TrmRettigheter::Plugin::_clamp($c);
		}
		$prefs->set('rights', $all);
		if ($params->{copy_go}) {
			my $err = Plugins::TrmRettigheter::Plugin::copySetup($params->{copy_from}, $params->{copy_to});
			$params->{copy_msg} = $err || _tr($client, 'PLUGIN_TRMRETTIGHETER_COPY_DONE');
		}
	}
	$params->{trm_csrf} = $erLan ? Plugins::TrmRettigheter::Plugin::hentCsrfToken() : '';

	my @rows;
	for my $c (@clients) {
		(my $k = lc($c->id)) =~ s/[^0-9a-f]//g;
		my $known = Plugins::TrmRettigheter::Plugin::hasRestrictions(Plugins::TrmRettigheter::Plugin::get($c->id));
		push @rows, { key => $k, mac => lc($c->id), name => $c->name, model => $c->model,
		              known => $known ? 1 : 0, r => Plugins::TrmRettigheter::Plugin::get($c->id) };
	}
	$params->{rows} = \@rows;
	$params->{alarm_choices} = $valg;
	return $class->SUPER::handler($client, $params, @rest);
}

1;
