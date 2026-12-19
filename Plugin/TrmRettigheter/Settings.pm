package Plugins::TrmRettigheter::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.trmrettigheter');

sub name { 'PLUGIN_TRMRETTIGHETER' }
sub page { 'plugins/TrmRettigheter/settings/basic.html' }

sub handler {
	my ($class, $client, $params) = @_;
	my @clients = sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients();
	# Alle alarmkilder Lyrion tilbyr, til nedtrekkslistene for godkjente vekkerlyder
	my $valg  = Plugins::TrmRettigheter::Plugin::alarmChoices($clients[0]);
	my %tittel = map {; $_->{url} => $_->{title} } @$valg;

	# Storytel-valget vises bare når tjenesten er installert
	my $can = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'st_books', '?']);
	my $har_storytel = ($can && $can->getResult('_can')) ? 1 : 0;
	$params->{har_storytel} = $har_storytel;

	if ($params->{saveSettings} || $params->{copy_go}) {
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
			$all->{$id} = Plugins::TrmRettigheter::Plugin::_clean(\%r);
		}
		$prefs->set('rights', $all);
	}
	if ($params->{copy_go}) {
		my $err = Plugins::TrmRettigheter::Plugin::copySetup($params->{copy_from}, $params->{copy_to});
		$params->{copy_msg} = $err || 'Oppsettet er kopiert.';
	}

	my @rows;
	for my $c (@clients) {
		(my $k = lc($c->id)) =~ s/[^0-9a-f]//g;
		my $known = exists(($prefs->get('rights') || {})->{ lc($c->id) });
		push @rows, { key => $k, mac => lc($c->id), name => $c->name, model => $c->model,
		              known => $known ? 1 : 0, r => Plugins::TrmRettigheter::Plugin::get($c->id) };
	}
	$params->{rows} = \@rows;
	$params->{alarm_choices} = $valg;
	return $class->SUPER::handler($client, $params);
}

1;
