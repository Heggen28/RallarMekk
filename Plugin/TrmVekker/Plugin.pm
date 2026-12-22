package Plugins::TrmVekker::Plugin;

# English overview: TRM Alarm Restore (Plugins::TrmVekker::Plugin)
# Role: Snapshots each player's active playlist, item, offset, and play state before an alarm
#       fires, suppresses wake-up volume glitches, and restores playback cleanly when stopped.
# Endpoints: Wraps Slim::Utils::Alarm::sound, stop, _timeout, and _playFallback.
# Architecture: Standalone LMS hook plugin with zero dependencies on other TRM plugins.

# Lyrion bytter ut spillelisten når vekkerklokka ringer, og setter den ikke tilbake.
# Dette tillegget husker spillelisten, sangen, tiden og om det spilte, og legger det
# tilbake når vekkerklokka slås av. Slumring regnes ikke som av.
# En Touch som var av, kan sende sitt gamle volum i det den våkner. Det rettes i
# det første minuttet.

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

use Slim::Control::Request;
use Slim::Player::Playlist;
use Slim::Player::Source;
use Slim::Utils::Alarm;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Time::HiRes;

my $log = Slim::Utils::Log->addLogCategory({
	category => 'plugin.trmvekker', defaultLevel => 'ERROR', description => 'PLUGIN_TRMVEKKER',
});
my $prefs = preferences('server');

my %husk;      # spiller-id => det som var før vekkerklokka
my $pakket;

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);
	return if $pakket++;

	no warnings 'redefine';
	my ($lyd, $stopp, $tid, $reserve) = map { Slim::Utils::Alarm->can($_) } qw(sound stop _timeout _playFallback);
	unless ($lyd && $stopp) {
		$log->error('fant ikke vekkerklokka i Lyrion');
		return;
	}
	*Slim::Utils::Alarm::sound = sub {
		my ($alarm) = @_;
		eval { _foer($alarm); 1 } or $log->error("foer: $@");
		my @r = $lyd->(@_);
		eval { _ringer($alarm); 1 } or $log->error("ringer: $@");
		return wantarray ? @r : $r[0];
	};
	*Slim::Utils::Alarm::stop = sub {
		my ($alarm) = @_;
		my $aktiv = $alarm->{_active};
		my @r = $stopp->(@_);
		eval { _etter($alarm); 1 } or $log->error("etter: $@") if $aktiv;
		return wantarray ? @r : $r[0];
	};
	if ($tid) {
		*Slim::Utils::Alarm::_timeout = sub {
			my ($alarm) = @_;
			$alarm->{_trmTid} = 1;         # ingen trykket: musikken skal ikke starte
			my @r = $tid->(@_);
			delete $alarm->{_trmTid};
			return wantarray ? @r : $r[0];
		};
	}
	if ($reserve) {
		*Slim::Utils::Alarm::_playFallback = sub {
			my ($alarm) = @_;
			my $c = $alarm->client;
			$husk{ $c->id }{liste} = undef if $c && $husk{ $c->id };
			return $reserve->(@_);
		};
	}
}

sub getDisplayName { 'PLUGIN_TRMVEKKER' }

sub _url { my $t = shift; return ref $t ? $t->url : $t }

# kjennetegn på spillelisten, for å se om noen har byttet den
sub _merke {
	my $c = shift;
	my $l = Slim::Player::Playlist::playList($c);
	return join '|', scalar(@$l), @$l ? _url($l->[0]) // '' : '';
}

sub _foer {
	my $alarm = shift;
	my $c = $alarm->client or return;
	# ringer en ny vekker oppå en annen, er det fortsatt det gamle som skal tilbake
	my $naa = $c->alarmData->{currentAlarm};
	if ($husk{ $c->id } && ($naa || $husk{ $c->id }{venter})) {
		Slim::Utils::Timers::killTimers($c, \&_tilbake);
		$husk{ $c->id }{ny} = 1;
		return;
	}
	my $pos = eval { Slim::Player::Source::songTime($c) } || 0;
	$husk{ $c->id } = {
		spor   => [ @{ Slim::Player::Playlist::playList($c) } ],
		stokk  => [ @{ Slim::Player::Playlist::shuffleList($c) } ],
		plass  => Slim::Player::Source::playingSongIndex($c) || 0,
		tid    => $pos,
		spilte => $c->power && $c->isPlaying ? 1 : 0,
		liste  => undef,
	};
}

sub _ringer {
	my $alarm = shift;
	my $c = $alarm->client or return;
	my $h = $husk{ $c->id } or return;
	unless ($alarm->{_active}) {            # vekkeren ringte ikke likevel
		delete $husk{ $c->id } unless $h->{ny};
		return;
	}
	delete @$h{qw(ny venter)};
	my $defVol = $prefs->client($c)->get('alarmDefaultVolume') // $prefs->get('alarmDefaultVolume');
	$h->{vol}  = $alarm->volume // $defVol;
	$h->{orig} = $alarm->{_originalVolume};
	$h->{vakt} = time() + 60;
	Slim::Utils::Timers::killTimers($c, \&_vaktVolum);
	Slim::Utils::Timers::setTimer($c, Time::HiRes::time() + 1, \&_vaktVolum, $alarm);
	Slim::Utils::Timers::killTimers($c, \&_merkListe);
	Slim::Utils::Timers::setTimer($c, Time::HiRes::time() + 8, \&_merkListe, $alarm);
}

sub _merkListe {
	my ($c, $alarm) = @_;
	my $h = $husk{ $c->id } or return;
	$h->{liste} = _merke($c) if $alarm->{_active};
}

# bare hopp tilbake til nøyaktig det gamle, høyere volumet rettes
sub _vaktVolum {
	my ($c, $alarm) = @_;
	my $h = $husk{ $c->id } or return;
	return if !$alarm->{_active} || time() > $h->{vakt};
	my $v = $prefs->client($c)->get('volume');
	if (defined $h->{orig} && defined $h->{vol} && $h->{orig} > $h->{vol} && defined $v && $v == $h->{orig}) {
		$log->warn($c->name . ": volumet hoppet til $v, satt tilbake til $h->{vol}");
		$c->execute(['mixer', 'volume', $h->{vol}]);
	}
	Slim::Utils::Timers::setTimer($c, Time::HiRes::time() + 1, \&_vaktVolum, $alarm);
}

sub _etter {
	my $alarm = shift;
	my $c = $alarm->client or return;
	my $h = $husk{ $c->id } or return;
	Slim::Utils::Timers::killTimers($c, $_) for \&_vaktVolum, \&_merkListe;
	$h->{venter} = 1;
	$h->{start}  = $h->{spilte} && !$alarm->{_trmTid} && $c->power ? 1 : 0;
	# Lyrion setter volum og av/på tilbake etter ett sekund
	Slim::Utils::Timers::setTimer($c, Time::HiRes::time() + 2.5, \&_tilbake);
}

sub _tilbake {
	my $c = shift;
	my $h = delete $husk{ $c->id } or return;
	# spilles det noe nå, eller har noen valgt noe annet, rører vi ingenting
	return if $c->isPlaying;
	return if defined $h->{liste} && $h->{liste} ne _merke($c);

	# Lyrion lar volumet stå hvis det ikke var helt likt alarmvolumet
	my $v = $prefs->client($c)->get('volume');
	$c->execute(['mixer', 'volume', $h->{orig}]) if defined $h->{orig} && defined $h->{vol} && defined $v && $v == $h->{vol} && $v != $h->{orig};

	Slim::Player::Playlist::stopAndClear($c);
	return _meld($c) unless @{ $h->{spor} };

	@{ Slim::Player::Playlist::playList($c) }    = @{ $h->{spor} };
	@{ Slim::Player::Playlist::shuffleList($c) } = @{ $h->{stokk} };
	my $plass = $h->{plass} < @{ $h->{spor} } ? $h->{plass} : 0;
	$c->currentPlaylistModified(1);

	# aldri høyere enn volumet fra før vekkerklokka
	my $start = $h->{start} && $c->power;
	if ($start && defined $h->{orig}) {
		my $n = $prefs->client($c)->get('volume');
		$c->execute(['mixer', 'volume', $h->{orig}]) if $n > $h->{orig};
	}
	if ($start) {
		$c->execute(['playlist', 'jump', $plass]);
		if ($h->{tid} > 5) {
			my $tid = $h->{tid};
			Slim::Utils::Timers::setTimer($c, Time::HiRes::time() + 2.5, sub {
				my $song = $c->playingSong;
				$c->execute(['time', $tid]) if $song && $c->isPlaying && $song->canSeek;
			});
		}
	} else {
		$c->controller->resetSongqueue($plass);
	}
	_meld($c);
}

sub _meld {
	my $c = shift;
	$c->currentPlaylistUpdateTime(Time::HiRes::time());
	Slim::Player::Playlist::refreshPlaylist($c);
	Slim::Control::Request::notifyFromArray($c, ['playlist', 'load_done']);
}

1;
