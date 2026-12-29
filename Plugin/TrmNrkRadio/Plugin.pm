package Plugins::TrmNrkRadio::Plugin;

# English overview: TRM NRK Radio (Plugins::TrmNrkRadio::Plugin)
# Role: Norwegian public radio live channels (zero-CPU Icecast MP3 with on-demand 3h HLS
#       timeshift via ffmpeg), categories, series, podcasts, search, and OPML app (trmnrk://).
# Endpoints: CLI/JSON-RPC [trm nrk_*] and standard Slim::Plugin::OPMLBased integration.
# Architecture: Zero cross-plugin Perl imports; coordinates strictly via Lyrion dispatch.

# TRM NRK Radio – egen Lyrion-plugin i RallarMekk.
# NRK direkte (Icecast, HLS kun ved tidsskift), kategorier, serier, podkaster, innslag, søk og favoritter.
# Bruker ingen kode fra de andre TRM-pluginene; samarbeid skjer bare via Lyrion-kommandoer.

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use JSON::XS::VersionOneAndTwo;
use Time::HiRes ();
use Slim::Control::Request;
use Slim::Formats::RemoteMetadata;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;
use Slim::Web::ImageProxy;

use Plugins::TrmNrkRadio::Api;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmnrkradio',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMNRKRADIO',
});

my $prefs = preferences('plugin.trmnrkradio');

sub getDisplayName { 'PLUGIN_TRMNRKRADIO' }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my %sessions;   # client_id (MAC) => aktiv økt for denne tjenesten
my %urlMeta;    # strøm-URL => metadata for Lyrions «spilles nå»
my %playSeq;    # client_id => løpenummer mot dobbeltklikk
my %begun;      # client_id => siste løpenummer som er meldt med «trm playbegin»
my %stopped;    # client_id => løpenumre til og med dette er avbrutt av stopp, pause eller av
my %lastBegin;  # client_id => hvilken TRM-plugin som sist startet avspilling (fra «trm playbegin»)
my $ME = 'TrmNrkRadio';
my $NRK_ICON = 'plugins/TrmNrkRadio/html/images/icon.png';
my $metaRegistered = 0;

# Lyrion looks up metadata with Tie::RegexpHash, where the first match wins. This pattern
# matches URLs started by this plugin as well as any live NRK Icecast/HLS address so
# TrmNrkRadio always wins over RadioNowPlaying even when started from an external favourite.
# NRK's Icecast redirect and HLS URL for the same channel share one key, except timeshift
# URLs (?start=...) which keep a separate key.
sub _nokkel {
	my $u = shift // '';
	my $chId = Plugins::TrmNrkRadio::Api::channel_for_url($u);
	if ($chId) {
		return "ice:$chId:$1" if $u =~ /[?&]start=(\d+)/;
		return "ice:$chId";
	}
	return "ice:$1" if $u =~ m{/(?:nrk_radio_)?([a-z0-9_]+_mp3_h)\b};
	return $u;
}
my $META_RE = eval {
	no warnings 'regexp';
	use re 'eval';
	qr{(?#TrmNrkRadio)\A(?(?{ exists $urlMeta{ _nokkel($_) } || defined Plugins::TrmNrkRadio::Api::channel_for_url($_) })|(*FAIL))}
};

# Suppress ICY StreamTitle / external parsers on live NRK streams so talk topics never
# leak into current_title.
sub _metaParser {
	my ($client, $url) = @_;
	return 0 unless $url;
	return defined Plugins::TrmNrkRadio::Api::channel_for_url($url) ? 1 : 0;
}

sub _metaProvider {
	my ($client, $url) = @_;
	return undef unless $url;
	my $k = _nokkel($url);
	if (!$urlMeta{$k}) {
		my $chId = Plugins::TrmNrkRadio::Api::channel_for_url($url) or return undef;
		my $name = Plugins::TrmNrkRadio::Api::channel_name($chId);
		_rememberUrlMeta($url, {
			title  => $name,
			artist => $name,
			album  => _tr($client, 'PLUGIN_TRMNRKRADIO_ALBUM_LIVE'),
			cover  => $NRK_ICON,
			icon   => $NRK_ICON,
		});
	}
	if ($client && defined Plugins::TrmNrkRadio::Api::channel_for_url($url)) {
		my $curUrl = eval { Slim::Player::Playlist::url($client) } || '';
		if ($curUrl && _nokkel($curUrl) eq $k) {
			# Ensure no other plugin leaves a finite track duration on a live NRK stream
			my $song = eval { $client->playingSong() };
			if ($song && ($song->duration() || 0) > 0) {
				$song->duration(0);
			}
			my $known = $sessions{ $client->id };
			if (!$known || !_sessionMatchesCurrentTrack($client, $known)) {
				Slim::Utils::Timers::killTimers($client, \&_resumeLive);
				Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 0.1, \&_resumeLive);
			}
		}
	}
	return { %{ $urlMeta{$k} } };
}

sub _registerRemoteMetadata {
	return if $metaRegistered;
	$metaRegistered = 1;
	my $metaOk = $META_RE && eval {
		Slim::Formats::RemoteMetadata->registerProvider(match => $META_RE, func => \&_metaProvider);
		Slim::Formats::RemoteMetadata->registerParser(match => $META_RE, func => \&_metaParser);
		1;
	};
	if (!$metaOk) {
		$log->warn("TRM: failed to register RemoteMetadata pattern on this Perl version: " . ($@ || 'unknown'));
		if (Slim::Formats::RemoteMetadata->can('registerDefaultProvider')) {
			eval { Slim::Formats::RemoteMetadata->registerDefaultProvider(\&_metaProvider) };
		}
	}
}

sub preinitPlugin {
	my $class = shift;
	# Register before initPlugin so TrmNrkRadio precedes RadioNowPlaying in Tie::RegexpHash
	# deterministically across restarts.
	_registerRemoteMetadata();
	return $class->SUPER::preinitPlugin(@_) if $class->can('SUPER::preinitPlugin');
}

sub _rememberUrlMeta {
	my ($url, $meta) = @_;
	return unless $url;
	if (scalar(keys %urlMeta) > 300) {
		my %keep;
		for my $s (values %sessions) {
			next unless ref($s) eq 'HASH';
			$keep{ _nokkel($s->{url}) } = 1 if $s->{url};
			$keep{ _nokkel($s->{redirect_url}) } = 1 if $s->{redirect_url};
		}
		for my $k (keys %urlMeta) {
			delete $urlMeta{$k} unless $keep{$k};
		}
	}
	$urlMeta{ _nokkel($url) } = $meta;
}

sub _fail {
	my ($request, $why) = @_;
	$log->error("TRM: $why");
	$request->addResult('error', $why);
	$request->setStatusDone();
}

# Kontoen brettet (TrmTouchBoard) har valgt for denne spilleren. Uten TrmTouchBoard: ''.
sub _boardAcc {
	my ($client, $service) = @_;
	return '' unless $client;
	my $can = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'board_acc', '?']);
	return '' unless $can && $can->getResult('_can');
	my $r = Slim::Control::Request::executeRequest($client, ['trm', 'board_acc', "service:$service"]);
	return ($r && $r->getResult('acc')) || '';
}

# Først i hver avspillingskommando: lagrer posisjonen i det som spiller nå og gir et merke.
# En eldre forespørsel som blir ferdig etter en nyere (også fra en annen TRM-plugin) forkastes.
sub _beginPlay {
	my ($client) = @_;
	my $cid = $client->id;
	_syncClientSession($client, 1) if $sessions{$cid};
	$lastBegin{$cid} = $ME;
	# Si fra til de andre TRM-pluginene (de lytter på «trm playbegin»)
	my $seq = ++$playSeq{$cid};
	Slim::Control::Request::executeRequest($client, ['trm', 'playbegin', "src:$ME", "seq:$seq"]);
	return { seq => $seq };
}

sub _isCurrentPlay {
	my ($client, $t) = @_;
	my $cid = $client->id;
	return 0 unless ($playSeq{$cid} || 0) == $t->{seq};
	return 0 if ($stopped{$cid} || 0) >= $t->{seq};
	return (($lastBegin{$cid} || $ME) eq $ME) ? 1 : 0;
}

sub _noop { $_[0]->setStatusDone() }

sub _onPlayBegin {
	my $request = shift;
	my $client  = $request->client or return;
	my $src     = $request->getParam('src') || '';
	if ($src eq $ME) {
		$begun{ $client->id } = $request->getParam('seq') || 0;
		return;
	}
	return if !$src;
	$lastBegin{ $client->id } = $src;
}

# Stopp, pause eller av mens adressen fortsatt hentes: avspillingen skal ikke starte etterpå.
# Lyrion sender varslene i samme rekkefølge som kommandoene kom. Derfor avbrytes bare det som
# var meldt med «trm playbegin» før stoppet, ikke et nytt trykk rett etter.
sub _onStopCommand {
	my $request = shift;
	my $client  = $request->client or return;
	my $cmd     = $request->getRequest(0) || '';
	my $sub     = $request->getRequest(1) || '';
	my @clients = ($client, $client->syncedWith);
	if ($cmd eq 'power') {
		@clients = grep { !$_->power } @clients;
	} elsif ($cmd eq 'pause' || ($cmd eq 'mode' && $sub eq 'pause')) {
		return if $client->isPlaying;   # «pause» uten verdi kan også starte musikken
	} elsif (!($cmd eq 'stop' || ($cmd eq 'mode' && $sub eq 'stop') || ($cmd eq 'playlist' && $sub eq 'clear'))) {
		return;   # bl.a. «playlist stop», som også kommer når en spilleliste er ferdig
	}
	$stopped{ $_->id } = $begun{ $_->id } || 0 for @clients;
}

sub _superseded {
	my ($request) = @_;
	$request->addResult('ok', 0);
	$request->addResult('superseded', 1);
	$request->setStatusDone();
}

sub _sessionMatchesCurrentTrack {
	my ($client, $sess) = @_;
	return 0 unless $client && $sess;
	my $cur_url = eval { Slim::Player::Playlist::url($client) } || '';
	return 0 if !$cur_url;
	return 1 if !$sess->{url};
	(my $norm_cur  = $cur_url)     =~ s/^hlsplays?:/https:/i;
	(my $norm_sess = $sess->{url}) =~ s/^hlsplays?:/https:/i;
	return 1 if $cur_url eq $sess->{url} || $norm_cur eq $norm_sess;
	return 1 if $sess->{redirect_url} && $cur_url eq $sess->{redirect_url};
	# Another NRK live channel, or the same live channel after Icecast/HLS redirect
	my $cur_ch = Plugins::TrmNrkRadio::Api::channel_for_url($cur_url);
	if ($cur_ch) {
		return 0 unless ($sess->{source} || '') eq 'nrk_live';
		if (_nokkel($sess->{url}) eq _nokkel($cur_url)) {
			$sess->{redirect_url} = $cur_url;
			return 1;
		}
		return 0;
	}
	return 0 if ($sess->{source} || '') eq 'nrk_live';
	# On-demand episode redirect to NRK's CDN during the first seconds
	if ((time() - ($sess->{started_at} || 0)) <= 12
		&& $cur_url =~ m{^(?:https?|hlsplays?)://[^/]*(?:nrk\.no|contentdelivery\.net|akamaized\.net|telenorcdn\.net|podtrac\.com)/}i
		&& (($lastBegin{ $client->id } || $ME) eq $ME)) {
		$sess->{redirect_url} = $cur_url;
		$urlMeta{ _nokkel($cur_url) } = $urlMeta{ _nokkel($sess->{url}) } if $urlMeta{ _nokkel($sess->{url}) };
		return 1;
	}
	return 0;
}

sub _startSession {
	my ($client, $sess) = @_;
	$sessions{ $client->id } = $sess;
}

# Sessions are only kept in memory. A live channel that is started again from Lyrion's own queue,
# for example after Lyrion has been restarted, or from a favourite, gets a new session here.
# Otherwise nobody would fetch the programme and its picture, and Lyrion would show its radio mast.
sub _onNewSong {
	my $request = shift;
	my $client  = $request->client or return;
	Slim::Utils::Timers::killTimers($client, \&_resumeLive);
	return unless Plugins::TrmNrkRadio::Api::channel_for_url(eval { Slim::Player::Playlist::url($client) });
	# Wait briefly so that a start from the plugin itself can set up its session first
	Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 0.2, \&_resumeLive);
}

sub _resumeLive {
	my ($client) = @_;
	my $url  = eval { Slim::Player::Playlist::url($client) };
	my $chId = Plugins::TrmNrkRadio::Api::channel_for_url($url) or return;
	return unless $client->isPlaying || $client->isPaused;
	my $known = $sessions{ $client->id };
	if (_sessionMatchesCurrentTrack($client, $known)) {
		# Back on the channel after something else: the programme is not followed any more
		_oppdaterProgram($client, $known, $known->{channel}, $known->{url}, 0) if $known->{channel};
		return;
	}
	my $name = Plugins::TrmNrkRadio::Api::channel_name($chId);
	_rememberUrlMeta($url, {
		title  => $name,
		artist => $name,
		album  => _tr($client, 'PLUGIN_TRMNRKRADIO_ALBUM_LIVE'),
		cover  => $NRK_ICON,
		icon   => $NRK_ICON,
	}) unless $urlMeta{ _nokkel($url) };
	my $sess = {
		source     => 'nrk_live',
		started_at => time(),
		is_live    => 1,
		channel    => $chId,
		lag        => 0,
		url        => $url,
		title      => $name,
		subtitle   => _tr($client, 'PLUGIN_TRMNRKRADIO_LIVE_BROADCAST'),
		badge      => _tr($client, 'PLUGIN_TRMNRKRADIO_BADGE_LIVE'),
		duration   => 0,
		chapters   => [],
	};
	_startSession($client, $sess);
	_oppdaterProgram($client, $sess, $chId, $url, 0);
}

sub initPlugin {
	my $class = shift;
	$prefs->init({ use_icecast => 1, favorites => [] });

	if (main::WEBUI) {
		require Plugins::TrmNrkRadio::Settings;
		Plugins::TrmNrkRadio::Settings->new;
	}

	Slim::Control::Request::addDispatch(['trm', 'nrk_session'],  [1, 1, 0, \&sessionQuery]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_seek'],     [1, 0, 1, \&seekCmd]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_sync_now'], [1, 0, 0, \&syncNowCmd]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_live'], [0, 1, 1, \&nrkLiveQuery]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_play_live'], [1, 0, 1, \&nrkPlayLiveCmd]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_pages'], [0, 1, 1, \&nrkPagesQuery]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_series'], [0, 1, 1, \&nrkSeriesQuery]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_play_ep'], [1, 0, 1, \&nrkPlayEpCmd]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_search'], [0, 1, 1, \&nrkSearchQuery]);
	Slim::Control::Request::addDispatch(['trm', 'nrk_favs'], [0, 1, 0, \&favsQuery]);

	_registerRemoteMetadata();

	# Felles signal mellom TRM-pluginene: hvem startet sist noe på en spiller
	Slim::Control::Request::addDispatch(['trm', 'playbegin'], [1, 0, 1, \&_noop]);
	Slim::Control::Request::subscribe(\&_onPlayBegin, [['trm'], ['playbegin']]);
	Slim::Control::Request::subscribe(\&_onNewSong, [['playlist'], ['newsong']]);
	Slim::Control::Request::subscribe(\&_onStopCommand, [['stop', 'pause', 'mode', 'power', 'clear']]);

	# Vanlig Lyrion-app under «Mine tjenester» for Orange Squeeze, Material osv. (App.pm, TRM 2.2)
	eval { require Plugins::TrmNrkRadio::App; Plugins::TrmNrkRadio::App->init; 1 }
		or $log->error("TRM: kunne ikke starte appen: $@");

	$class->SUPER::initPlugin(@_);
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onPlayBegin);
	Slim::Control::Request::unsubscribe(\&_onNewSong);
	Slim::Control::Request::unsubscribe(\&_onStopCommand);
}

# trm nrk_session: brukes av TrmTouchBoard (trm session) for å vise «spilles nå»
sub sessionQuery {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMNRKRADIO_MISSING_PLAYER'));
	my $sess    = $sessions{ $client->id };
	if (!$sess || !_sessionMatchesCurrentTrack($client, $sess)) {
		$request->addResult('active', 0);
		$request->setStatusDone();
		return;
	}
	my $pos = $sess->{seek_pending}
		? int($sess->{last_pos} || 0)
		: int(eval { Slim::Player::Source::songTime($client) } || $sess->{last_pos} || 0);
	my $dur = int($sess->{duration} || eval { $client->playingSong()->duration() } || 0);
	$request->addResult('active',     1);
	$request->addResult('started_at', $sess->{started_at} || 0);
	$request->addResult('source',     $sess->{source}   || '');
	$request->addResult('title',      $sess->{title}    || '');
	$request->addResult('subtitle',   $sess->{subtitle} || '');
	$request->addResult('badge',      $sess->{badge}    || 'RallarMekk');
	$request->addResult('pos',        $pos);
	$request->addResult('duration',   $dur);
	$request->addResult('is_live',    $sess->{is_live} ? 1 : 0);
	$request->addResult('ready',      $sess->{shown} ? 1 : 0);
	$request->addResult('channel',    $sess->{channel} || '');
	$request->addResult('lag',        int($sess->{lag} || 0));
	$request->addResult('book_id',    $sess->{book_id} || '');
	$request->addResult('ep_uuid',    $sess->{ep_uuid} || '');
	$request->addResult('image',      $sess->{image}) if $sess->{image};
	$request->addResult('synced_at',  $sess->{last_sync_epoch} || 0);
	my $ci = 0;
	for my $ch (@{ $sess->{chapters} || [] }) {
		$request->addResultLoop('chapters_loop', $ci, 'title', $ch->{title} || _tr($client, 'PLUGIN_TRMNRKRADIO_PART_N', $ci + 1));
		$request->addResultLoop('chapters_loop', $ci, 'start', int($ch->{start} || 0));
		$ci++;
	}
	$request->addResult('chapters_count', $ci);
	$request->setStatusDone();
}

sub seekCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMNRKRADIO_MISSING_PLAYER'));
	my $pos     = int($request->getParam('pos') // 0);
	$pos = 0 if $pos < 0;
	my $sess = $sessions{ $client->id };
	return if _seekHook($request, $client, $sess);
	eval { $client->execute(['time', $pos]) };
	if ($sess) {
		delete $sess->{resume_pos};
		$sess->{last_pos}        = $pos;
		$sess->{last_synced_pos} = $pos;
		$sess->{last_sync_epoch} = time();
		_pushPosition($sess, $pos);
	}
	$request->addResult('pos', $pos);
	$request->setStatusDone();
}

sub syncNowCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMNRKRADIO_MISSING_PLAYER'));
	_syncClientSession($client, 1);
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub _syncClientSession { }   # NRK har ingen posisjon å lagre
sub _pushPosition { }   # NRK lagrer ingen posisjon i skyen

# Spoling på direkte = NRKs 3-timers tidsskift
sub _seekHook {
	my ($request, $client, $sess) = @_;
	return 0 unless $sess && $sess->{is_live} && $sess->{channel};
	my $new_lag = int($request->getParam('lag') // 0);
	_playNrkLiveInternal($request, $client, $sess->{channel}, { offset_back => $new_lag });
	return 1;
}

# Mine NRK-favoritter (settes på pluginens side under Avansert)
sub favsQuery {
	my $request = shift;
	my $i = 0;
	for my $f (@{ $prefs->get('favorites') || [] }) {
		next unless ref($f) eq 'HASH' && $f->{ref};
		for my $k (qw(kind ref name)) {
			$request->addResultLoop('favs_loop', $i, $k, $f->{$k} // '');
		}
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}
sub nrkLiveQuery {
	my $request = shift;
	my $chs = Plugins::TrmNrkRadio::Api::channels_static();
	my $i = 0;
	for my $c (@$chs) {
		$request->addResultLoop('channels_loop', $i, 'id',   $c->{id});
		$request->addResultLoop('channels_loop', $i, 'name', $c->{name});
		$request->addResultLoop('channels_loop', $i, 'tag',  $c->{tag});
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}
sub _playNrkLiveInternal {
	my ($request, $client, $chId, $opts) = @_;
	$request->setStatusProcessing();
	my $seq = _beginPlay($client);
	Plugins::TrmNrkRadio::Api::resolve_live_channel($chId, $opts, sub {
		my $d = shift;
		return _superseded($request) unless _isCurrentPlay($client, $seq);
		my $initCover = $d->{raw_cover} || $NRK_ICON;
		_rememberUrlMeta($d->{url}, {
			title  => $d->{program} || $d->{name},
			artist => $d->{name},
			album  => _tr($client, 'PLUGIN_TRMNRKRADIO_ALBUM_LIVE'),
			cover  => $initCover,
			icon   => $initCover,
		});

		_startSession($client, {
			source     => 'nrk_live',
			started_at => time(),
			is_live    => 1,
			channel  => $chId,
			lag      => $d->{lag} || 0,
			url      => $d->{url},
			title    => $d->{name},
			subtitle => $d->{program} || _tr($client, 'PLUGIN_TRMNRKRADIO_LIVE_BROADCAST'),
			badge    => ($d->{lag} ? _tr($client, 'PLUGIN_TRMNRKRADIO_BADGE_TIMESHIFT') : _tr($client, 'PLUGIN_TRMNRKRADIO_BADGE_LIVE')),
			duration => 0,
			chapters => [],
			image    => $d->{image},
		});

		$client->execute(['playlist', 'play', $d->{url}, $d->{name}]);
		$request->addResult('ok',      1);
		$request->addResult('url',     $d->{url});
		$request->addResult('name',    $d->{name});
		$request->addResult('program', $d->{program});
		$request->addResult('lag',     $d->{lag} || 0);
		$request->setStatusDone();

		# The programme, the song and the picture are fetched after the sound has started, and again every 15 seconds
		if ($d->{meta_at}) {
			_oppdaterProgram($client, $sessions{ $client->id }, $chId, $d->{url}, time() - $d->{meta_at});
		}
	}, sub { _fail($request, $_[0]) });
}
sub _oppdaterProgram {
	my ($client, $sess, $chId, $url, $lag) = @_;
	Slim::Utils::Timers::killTimers($client, \&_programTimer);
	return unless $client && $sess && $url;
	Slim::Utils::Timers::killTimers($client, \&_showNow);
	# Show the programme and the song in one go. If one of the answers is late, show what is known.
	Slim::Utils::Timers::setTimer($client, time() + 4, \&_showNow, $sess, $url);
	my $left = 2;
	my $show = sub {
		return if --$left || ($sessions{ $client->id } || {}) != $sess;
		Slim::Utils::Timers::killTimers($client, \&_showNow);
		_showNow($client, $sess, $url);
	};
	my $at = time() - ($lag || 0);
	Plugins::TrmNrkRadio::Api::program_at($chId, $at, sub {
		my $np = shift || {};
		$sess->{program} = { title => $np->{program}, cover => $np->{raw_cover} } if $np->{program} || $np->{raw_cover};
		$show->();
	});
	if (($sess->{song_wait} || 0) > time()) {
		$show->();
	} else {
		Plugins::TrmNrkRadio::Api::song_at($chId, $at, sub {
			my $song = shift;
			# Some channels have no songs at all, so ask them less often
			if (!$song) {
				$sess->{song_wait} = time() + 60;
				$song = $sess->{song} if ($sess->{song} || {})->{end} && $sess->{song}{end} > $at;
			}
			$sess->{song} = $song || {};
			$show->();
		});
	}
	# Again in 15 seconds, as long as the same live channel plays. The programme itself is cached for a minute.
	Slim::Utils::Timers::setTimer($client, time() + 15, \&_programTimer, $sess, $chId, $url, $lag);
}

# The song while music plays, otherwise the programme. The picture is always the one of the programme.
# Covers of songs are left out on purpose, they may not suit a family room.
sub _showNow {
	my ($client, $sess, $url) = @_;
	return unless ($sessions{ $client->id } || {}) == $sess;
	return if $client->isPaused;   # leave the picture alone, the next round after the pause takes it
	my $meta = $urlMeta{ _nokkel($url) } or return;
	my $prog = $sess->{program} || {};
	my $song = $sess->{song}    || {};
	return unless $song->{title} || $prog->{title} || $prog->{cover};
	# A programme without a picture gets the NRK icon, not the picture of the previous programme
	my $raw   = $prog->{cover};
	my $cover = $raw || 'plugins/TrmNrkRadio/html/images/icon.png';
	my $live  = _tr($client, 'PLUGIN_TRMNRKRADIO_ALBUM_LIVE');
	my %new = $song->{title}
		? (title => $song->{title}, artist => $song->{artist} || $sess->{title}, album => $sess->{title})
		: (title => $prog->{title} || $sess->{title}, artist => $sess->{title}, album => $live);
	@new{qw(cover icon)} = ($cover, $cover);
	$sess->{subtitle} = $song->{title} ? join(', ', grep { $_ } $song->{title}, $song->{artist}) : $prog->{title} || $sess->{subtitle};
	$sess->{image}    = $raw ? Slim::Web::ImageProxy::proxiedImage($raw) : $cover;
	@$meta{keys %new} = values %new;
	# Rooms on the same channel share the text, but each of them must be told
	my $shown = join("\n", @new{qw(title artist album cover)});
	return if ($sess->{shown} // '') eq $shown;
	$sess->{shown} = $shown;
	Slim::Control::Request::notifyFromArray($client, ['newmetadata']);
}

sub _programTimer {
	my ($c, $sess, $chId, $url, $lag) = @_;
	return unless ($sessions{ $c->id } || {}) == $sess;
	return unless _sessionMatchesCurrentTrack($c, $sess);
	if (!$c->isPlaying) {
		Slim::Utils::Timers::setTimer($c, time() + 15, \&_programTimer, $sess, $chId, $url, $lag);
		return;
	}
	_oppdaterProgram($c, $sess, $chId, $url, $lag);
}

sub nrkPlayLiveCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMNRKRADIO_MISSING_PLAYER'));
	my $chId    = $request->getParam('id') || 'p1';
	my $opts    = {
		from_start  => $request->getParam('from_start') ? 1 : 0,
		offset_back => int($request->getParam('offset_back') || 0),
	};
	_playNrkLiveInternal($request, $client, $chId, $opts);
}
sub nrkPagesQuery {
	my $request = shift;
	my $pageId  = $request->getParam('page') || '';
	$request->setStatusProcessing();
	Plugins::TrmNrkRadio::Api::pages($pageId, sub {
		my $list = shift;
		my $i = 0;
		for my $it (@$list) {
			for my $k (qw(id kind title section image)) {
				$request->addResultLoop('items_loop', $i, $k, $it->{$k}) if defined $it->{$k};
			}
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}
sub nrkSeriesQuery {
	my $request = shift;
	my $id      = $request->getParam('id') || 'dagsnytt_atten';
	$request->setStatusProcessing();
	Plugins::TrmNrkRadio::Api::series_episodes($id, sub {
		my $d = shift;
		$request->addResult('title', $d->{title});
		$request->addResult('id',    $d->{id});
		$request->addResult('image', $d->{image}) if $d->{image};
		my $i = 0;
		for my $e (@{ $d->{episodes} || [] }) {
			for my $k (qw(id pod title subtitle duration date image)) {
				$request->addResultLoop('episodes_loop', $i, $k, $e->{$k}) if defined $e->{$k};
			}
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}
sub nrkPlayEpCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMNRKRADIO_MISSING_PLAYER'));
	my $pod     = $request->getParam('pod') || '';
	my $epId    = $request->getParam('id')  || '';

	$request->setStatusProcessing();
	my $seq = _beginPlay($client);

	my $do_resolve = sub {
		my ($p, $eid) = @_;
		Plugins::TrmNrkRadio::Api::resolve_episode($p, $eid, sub {
			my $d = shift;
			return _superseded($request) unless _isCurrentPlay($client, $seq);
			_rememberUrlMeta($d->{url}, {
				title    => $d->{title},
				artist   => $d->{subtitle} || 'NRK Radio',
				album    => 'NRK Radio',
				duration => $d->{duration},
				($d->{raw_cover} ? (cover => $d->{raw_cover}, icon => $d->{raw_cover}) : ()),
			});

			_startSession($client, {
				source     => 'nrk_prog',
				started_at => time(),
				url        => $d->{url},
				title    => $d->{title},
				subtitle => $d->{subtitle} || 'NRK Radio',
				badge    => 'NRK Radio',
				duration => $d->{duration} || 0,
				chapters => $d->{segments} || [],
				image    => $d->{image},
			});

			$client->execute(['playlist', 'play', $d->{url}, $d->{title}]);
			$request->addResult('ok',       1);
			$request->addResult('title',    $d->{title});
			$request->addResult('subtitle', $d->{subtitle});
			$request->addResult('duration', $d->{duration} || 0);
			$request->addResult('segments', scalar @{ $d->{segments} || [] });
			$request->setStatusDone();
		}, sub { _fail($request, $_[0]) });
	};

	if (!$epId || $request->getParam('latest')) {
		return Plugins::TrmNrkRadio::Api::series_episodes($pod || 'dagsnytt_atten', sub {
			my $s = shift;
			my $e0 = ($s->{episodes} || [])->[0] or return _fail($request, _tr($client, 'PLUGIN_TRMNRKRADIO_NO_EPISODES_FOUND'));
			$do_resolve->($e0->{pod} || $pod, $e0->{id});
		}, sub { _fail($request, $_[0]) });
	}
	$do_resolve->($pod, $epId);
}
sub nrkSearchQuery {
	my $request = shift;
	my $q       = $request->getParam('q') || '';
	$request->setStatusProcessing();
	Plugins::TrmNrkRadio::Api::search($q, sub {
		my $hits = shift;
		my $i = 0;
		for my $h (@$hits) {
			for my $k (qw(id kind title subtitle image)) {
				$request->addResultLoop('hits_loop', $i, $k, $h->{$k}) if defined $h->{$k};
			}
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

1;
