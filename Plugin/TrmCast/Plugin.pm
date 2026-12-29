package Plugins::TrmCast::Plugin;

use strict;
use warnings;
use utf8;

use base qw(Slim::Plugin::Base);
use Time::HiRes ();
use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.trmcast');

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmcast',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMCAST',
});

my $squeezePlayGuarded = 0;

use constant MP3_BITRATE => 320;

sub getDisplayName { 'PLUGIN_TRMCAST' }

sub _installSqueezePlayGuards {
	return if $squeezePlayGuarded;
	eval {
		require Slim::Player::SqueezePlay;
		my $origHasOutput = Slim::Player::SqueezePlay->can('hasOutputChannels');
		my $origFadeVol   = Slim::Player::SqueezePlay->can('fade_volume');

		no warnings 'redefine';
		if ($origHasOutput) {
			*Slim::Player::SqueezePlay::hasOutputChannels = sub {
				my ($self) = @_;
				my $mn = eval { $self->modelName } || '';
				return 0 if $mn =~ /TrmCast/;
				return $origHasOutput->(@_);
			};
		}
		if ($origFadeVol) {
			*Slim::Player::SqueezePlay::fade_volume = sub {
				my ($client, $fade, $callback, $callbackargs) = @_;
				my $mn = eval { $client->modelName } || '';
				if ($mn =~ /TrmCast/ && defined($fade) && $fade <= 0) {
					# Skip fade-out to 0 on pause/stop so Chromecast volume is never left at 0.
					return $callback->(@{ $callbackargs || [] }) if $callback;
					return;
				}
				return $origFadeVol->($client, $fade, $callback, $callbackargs);
			};
		}
		$squeezePlayGuarded = 1;
	};
	$log->warn("TrmCast SqueezePlay guard install skipped: $@") if $@;
}

sub _onClientConnected {
	my $request = shift;
	my $client  = $request->client() || return;
	return unless (eval { $client->modelName } || '') =~ /TrmCast/;

	_setPowerOnResume($client);
	_setBitrate($client);
}

# Lyrion's default is to go on playing when a player is turned on. A room must not do that. This is done
# only the first time we see the room, so what the user chooses later is kept.
sub _setPowerOnResume {
	my ($client) = @_;
	my $own = $prefs->client($client);
	return if $own->get('resume_set');

	my $server = preferences('server')->client($client);
	$server->set('powerOnResume', 'PauseOff-NoneOn') if ($server->get('powerOnResume') || '') eq 'PauseOff-PlayOn';
	$own->set('resume_set', 1);
}

# Without a bitrate limit Lyrion calls LAME with its default, 128 kbps. Set 320 kbps for rooms that
# use MP3, and take it back when the room goes over to FLAC. A limit chosen by the user is kept.
sub _setBitrate {
	my ($client) = @_;

	my $mac = lc($client->id);
	my ($dev) = grep { ref($_) eq 'HASH' && lc($_->{mac} || '') eq $mac }
		@{ Plugins::TrmCast::Daemon->readConfig->{devices} };
	my $mp3   = $dev && ($dev->{audio_mode} || '') eq 'mp3';
	my $limit = preferences('server')->client($client);
	my $own   = $prefs->client($client);

	if ($mp3 && !$limit->get('maxBitrate')) {
		$limit->set('maxBitrate', MP3_BITRATE);
		$own->set('bitrate_set', 1);
	} elsif (!$mp3 && $own->get('bitrate_set')) {
		$limit->set('maxBitrate', 0) if ($limit->get('maxBitrate') || 0) == MP3_BITRATE;
		$own->set('bitrate_set', 0);
	}
}

# The song Lyrion is sending to the player. "status" answers with the song that is heard, and that is
# still the previous one when the next track is about to start.
sub _streamingQuery {
	my $request = shift;
	my $client  = $request->client();
	my $song    = $client && $client->controller()->streamingSong();
	$request->addResult('index', $song->index()) if $song && defined $song->index();
	$request->setStatusDone();
}

# The time of day here, in seconds since midnight. The daemon asks for it because it does not
# understand every way a system can give its time zone.
sub _clockQuery {
	my $request = shift;
	my $now     = Time::HiRes::time();
	my ($sec, $min, $hour) = localtime($now);
	$request->addResult('seconds', $hour * 3600 + $min * 60 + $sec + $now - int($now));
	$request->setStatusDone();
}

sub _trmSession {
	my ($client, $sub) = @_;
	return undef unless $client && $sub;
	my $can = eval { Slim::Control::Request::executeRequest(undef, ['can', 'trm', $sub, '?']) };
	return undef unless $can && $can->getResult('_can');
	my $r = eval { Slim::Control::Request::executeRequest($client, ['trm', $sub]) };
	return undef unless $r && $r->getResult('active');
	return $r->getResults();
}

sub _proxiedArtwork {
	my ($url) = @_;
	return '' unless $url;
	if ($url =~ m{^https?://}i) {
		my $proxied = eval { require Slim::Web::ImageProxy; Slim::Web::ImageProxy::proxiedImage($url) };
		return $proxied if $proxied;
	}
	return $url;
}

# Station or programme picture for live radio, never a song cover.
sub _liveArtwork {
	my ($client, $song, $nrk) = @_;
	if ($nrk && $nrk->{is_live} && $nrk->{image}) {
		return $nrk->{image};
	}
	my $track   = eval { $song->track() };
	my $baseUrl = ($track && eval { $track->url }) || eval { $song->streamUrl() } || '';
	$baseUrl =~ s/^hlsplays?:/https:/i;

	my $baseHandler = $baseUrl ? eval {
		require Slim::Player::ProtocolHandlers;
		Slim::Player::ProtocolHandlers->handlerForURL($baseUrl);
	} : undef;

	my $meta = ($baseHandler && $baseHandler->can('getMetadataFor'))
		? eval { $baseHandler->getMetadataFor($client, $baseUrl, 'full') }
		: undef;

	if (ref($meta) eq 'HASH') {
		my $icon = $meta->{icon} || '';
		if ($icon && $icon !~ m{(?:^|/)html/images/radio\.png$}) {
			return _proxiedArtwork($icon);
		}
		my $cover = $meta->{cover} || '';
		my $hasDynamic = eval { $song->pluginData('httpCover') || $song->pluginData('wmaMeta') };
		if ($cover && !$hasDynamic) {
			return _proxiedArtwork($cover);
		}
	}

	if ($baseHandler && $baseHandler->can('getIcon')) {
		my $icon = eval { $baseHandler->getIcon($baseUrl) };
		return _proxiedArtwork($icon) if $icon;
	}
	return 'html/images/radio.png';
}

# Ground-truth live broadcast classification for "Show info from".
# Live radio shows the time of day and station/programme art even if another plugin
# (e.g. RadioNowPlaying) injects a song duration or song cover on the playing song.
sub _liveQuery {
	my $request = shift;
	my $client  = $request->client();
	my $song    = $client && eval { $client->playingSong() };
	if (!$song) {
		$request->addResult('live', 0);
		$request->addResult('pending', 0);
		$request->setStatusDone();
		return;
	}

	my ($live, $pending) = (0, 0);
	my $nrk = _trmSession($client, 'nrk_session');
	if ($nrk) {
		if ($nrk->{is_live}) {
			$live    = 1;
			$pending = (!$nrk->{ready} && (time() - ($nrk->{started_at} || 0)) <= 2) ? 1 : 0;
		} else {
			$live = 0;
		}
	} elsif (_trmSession($client, 'pc_session') || _trmSession($client, 'st_session')) {
		$live = 0;
	} elsif (!eval { $song->isRemote() }) {
		$live = 0;
	} else {
		my $track     = eval { $song->track() };
		my $trackUrl  = ($track && eval { $track->url }) || '';
		my $streamUrl = eval { $song->streamUrl() } || $trackUrl;
		my $handler   = eval { $song->currentTrackHandler() } || '';

		if ($handler =~ /HLSPLAY/i || $streamUrl =~ /^hlsplays?:/i || $trackUrl =~ /\.m3u8(?:$|\?)/i) {
			my $hls = eval { $client->pluginData('hls_scandata') };
			if (ref($hls) eq 'HASH' && defined $hls->{endlist}) {
				$live = $hls->{endlist} ? 0 : 1;
			} else {
				my $secs  = ($track && eval { $track->secs }) || 0;
				my $fsize = ($track && eval { $track->filesize }) || 0;
				$live = ($secs > 0 || $fsize > 0) ? 0 : 1;
			}
		} elsif ($handler =~ /^Slim::Player::Protocols::(?:HTTP|HTTPS|MMS)$/i
			|| (!$handler && $trackUrl =~ m{^(?:https?|mms)://}i)) {
			# RadioNowPlaying sets $song->duration, never $track->secs/filesize/audio_size.
			my $secs  = ($track && eval { $track->secs }) || 0;
			my $fsize = ($track && eval { $track->filesize }) || 0;
			my $asize = ($track && eval { $track->audio_size }) || 0;
			$live = ($secs > 0 || $fsize > 0 || $asize > 0) ? 0 : 1;
		} else {
			my $canSeek   = eval { $handler->can('canSeek') ? $handler->canSeek($client, $song) : 0 } ? 1 : 0;
			my $repeating = eval { $handler->can('isRepeatingStream') ? $handler->isRepeatingStream($song) : 0 } ? 1 : 0;
			my $scrob     = eval { $handler->can('audioScrobblerSource') ? $handler->audioScrobblerSource($client, $song) : '' } || '';
			if ($scrob eq 'P' || $canSeek) {
				$live = 0;
			} elsif ($repeating) {
				$live = 1;
			} else {
				my $secs = ($track && eval { $track->secs }) || 0;
				$live = ($secs > 0 || ((eval { $song->duration() } || 0) > 0)) ? 0 : 1;
			}
		}
	}

	$request->addResult('live',    $live ? 1 : 0);
	$request->addResult('pending', $pending ? 1 : 0);
	$request->addResult('artwork_url', _liveArtwork($client, $song, $nrk)) if $live;
	$request->setStatusDone();
}

sub initPlugin {
	my $class = shift;

	$prefs->init({
		autorun               => 1,
		http_port             => 49200,
		idle_disconnect_sec   => 45,
		volume_mode           => 'bidirectional',
		stop_receiver_on_stop => 0,
		start_debounce_ms     => 250,
		bind_ip               => '',
	});

	_installSqueezePlayGuards();

	# Before any player can connect.
	require Plugins::TrmCast::Silence;
	Plugins::TrmCast::Silence::install();

	$class->SUPER::initPlugin(@_);

	Slim::Control::Request::addDispatch(['trmcast', 'streaming'], [1, 1, 0, \&_streamingQuery]);
	Slim::Control::Request::addDispatch(['trmcast', 'clock'], [0, 1, 0, \&_clockQuery]);
	Slim::Control::Request::addDispatch(['trmcast', 'live'], [1, 1, 0, \&_liveQuery]);

	require Plugins::TrmCast::Daemon;
	Slim::Control::Request::subscribe(\&_onClientConnected, [['client'], ['new', 'reconnect']]);
	if ($prefs->get('autorun')) {
		Plugins::TrmCast::Daemon->start;
	}

	if (main::WEBUI) {
		require Plugins::TrmCast::Settings;
		Plugins::TrmCast::Settings->new;
	}
}

sub shutdownPlugin {
	require Plugins::TrmCast::Daemon;
	Slim::Control::Request::unsubscribe(\&_onClientConnected);
	Plugins::TrmCast::Silence::shutdown();
	Plugins::TrmCast::Daemon->stop;
}

1;
