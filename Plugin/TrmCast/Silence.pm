package Plugins::TrmCast::Silence;

# A room must never start playing by itself. The daemon sees to that on its side. This is the lock on
# Lyrion's side, and it holds even if the daemon reports something it should not have.
#
# Lyrion starts music without anybody asking for it when:
#  - a player that was playing when it disappeared comes back, or its power is turned on (powerOnResume).
#    The mark for this (playingAtPowerOff) is saved, so it also works after a restart of the server;
#  - a paused player reports that its track has ended;
#  - a player comes back to a track or a sync group that Lyrion still believes it is playing.

use strict;
use warnings;

use Time::HiRes ();

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

# A player that has been gone for longer than this stays silent when it comes back.
use constant GONE_LIMIT => 30;

my $log = logger('plugin.trmcast');

my $installed = 0;

sub isTrmCast {
	my ($client) = @_;
	return ($client && (eval { $client->modelName } || '') =~ /TrmCast/) ? 1 : 0;
}

sub installed { return $installed }

# Returns false if this version of Lyrion does not have the functions we have to guard. The daemon is
# not started then: no sound is better than sound in the middle of the night.
sub install {
	return 1 if $installed;

	my %orig;
	eval {
		require Slim::Player::Player;
		require Slim::Player::StreamingController;

		for (
			['Slim::Player::Player',              'resumeOnPower'],
			['Slim::Player::Player',              'isReadyToStream'],
			['Slim::Player::StreamingController', 'playerReadyToStream'],
			['Slim::Player::StreamingController', 'playerStopped'],
			['Slim::Player::StreamingController', 'playerTrackStarted'],
			['Slim::Player::StreamingController', 'flush'],
		) {
			my ($package, $name) = @$_;
			$orig{$name} = $package->can($name) or die "$package has no $name\n";
		}
		for my $name (qw(isPaused isStopped stop onlyActivePlayer activePlayers playingSong streamingSong _pauseStreaming)) {
			Slim::Player::StreamingController->can($name) or die "Slim::Player::StreamingController has no $name\n";
		}
		1;
	} or do {
		$log->error("TrmCast cannot make sure that rooms stay silent on this version of Lyrion: $@");
		return 0;
	};

	no warnings 'redefine';

	*Slim::Player::Player::resumeOnPower = sub {
		my ($client) = @_;
		return $orig{resumeOnPower}->(@_) unless isTrmCast($client);
		my $own = preferences('server')->client($client);
		$own->set('playingAtPowerOff', 0) if $own->get('playingAtPowerOff');
		return;
	};

	# No new track is sent to a paused room. The next one is sent when somebody has pressed play.
	*Slim::Player::Player::isReadyToStream = sub {
		my ($client) = @_;
		return 0 if isTrmCast($client) && $client->controller->isPaused;
		return $orig{isReadyToStream}->(@_);
	};

	# While paused the daemon has nothing to report, so an end of track is a mistake or a device that
	# was lost. Lyrion would have gone on to the next track.
	*Slim::Player::StreamingController::playerReadyToStream = sub {
		my ($self, $client) = @_;
		return _hold($self, $client) if isTrmCast($client) && $self->isPaused;
		return $orig{playerReadyToStream}->(@_);
	};
	*Slim::Player::StreamingController::playerStopped = sub {
		my ($self, $client) = @_;
		return _hold($self, $client) if isTrmCast($client) && $self->isPaused;
		return $orig{playerStopped}->(@_);
	};

	# Lyrion would have taken this as the end of the pause.
	*Slim::Player::StreamingController::playerTrackStarted = sub {
		my ($self, $client) = @_;
		return if isTrmCast($client) && $self->isPaused;
		return $orig{playerTrackStarted}->(@_);
	};

	# The queue was changed. The daemon has only one track at a time, and a flush takes it away.
	*Slim::Player::StreamingController::flush = sub {
		my ($self) = @_;
		return _hold($self) if $self->isPaused && grep { isTrmCast($_) } $self->activePlayers;
		return $orig{flush}->(@_);
	};

	Slim::Control::Request::subscribe(\&_onDisconnect, [['client'], ['disconnect']]);

	return $installed = 1;
}

# The functions stay guarded until the server is restarted.
sub shutdown {
	Slim::Control::Request::unsubscribe(\&_onDisconnect);
}

# Take the track away from the players, but keep the pause and the place in the track. When somebody
# presses play, Lyrion sends the track again from there. It does the same itself after a long pause.
sub _hold {
	my ($controller, $client) = @_;
	my $song = $controller->playingSong;
	$log->warn($client->name . ': the track ended during a pause. Staying paused') if $client;
	Slim::Player::StreamingController::_pauseStreaming($controller, $song) if $song;
	$controller->stop unless $song && $controller->streamingSong == $song;
	return;
}

sub _onDisconnect {
	my $request = shift;
	my $client  = $request->client() || return;
	return unless isTrmCast($client);
	Slim::Utils::Timers::killTimers($client, \&_stopIfGone);
	Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + GONE_LIMIT, \&_stopIfGone);
}

# Lyrion keeps a lost player for five minutes, and goes on where it was if the player comes back.
sub _stopIfGone {
	my $client = shift;
	return unless $client->disconnected;

	if ($client->controller->onlyActivePlayer($client) && !$client->isStopped) {
		$log->warn($client->name . ': gone for ' . GONE_LIMIT . ' s. Stopped');
		$client->execute(['stop']);
	}
	if ($client->isSynced && $client->power) {
		# The others may go on. This room is turned off, or it would join them when it comes back.
		$log->warn($client->name . ': gone for ' . GONE_LIMIT . ' s. Turned off, the rest of the group is not affected');
		$client->power(0);
	}
}

1;
