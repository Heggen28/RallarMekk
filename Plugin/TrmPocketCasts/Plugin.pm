package Plugins::TrmPocketCasts::Plugin;

# English overview: TRM Pocket Casts (Plugins::TrmPocketCasts::Plugin)
# Role: Global podcast integration with Up Next, In Progress, New Releases, subscriptions,
#       per-MAC account mapping, two-way progress sync, and OPML app (trmpc://).
# Endpoints: CLI/JSON-RPC [trm pc_*] and standard Slim::Plugin::OPMLBased integration.
# Architecture: Zero cross-plugin Perl imports; coordinates strictly via Lyrion dispatch.

# TRM Pocket Casts – egen Lyrion-plugin i RallarMekk.
# Pocket Casts: Up Next, Påbegynt, Nye, Abonnementer og toveis synk. Personlige kontoer, ingen deling.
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
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;
use Slim::Web::HTTP;
use Slim::Web::ImageProxy;

use Plugins::TrmPocketCasts::Api;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmpocketcasts',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMPOCKETCASTS',
});

my $prefs = preferences('plugin.trmpocketcasts');

sub getDisplayName { 'PLUGIN_TRMPOCKETCASTS' }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my $URL_META_MAX      = 200;
my $HOST_IP_CACHE_MAX = 32;
my $pluginCacheSeq    = 0;

my %sessions;    # client_id (MAC) => aktiv økt for denne tjenesten
my %urlMeta;     # strøm-URL => metadata for Lyrions «spilles nå»
my %urlMetaSeq;  # strøm-URL => accessed seq
my %playSeq;    # client_id => løpenummer mot dobbeltklikk
my %begun;      # client_id => siste løpenummer som er meldt med «trm playbegin»
my %stopped;    # client_id => løpenumre til og med dette er avbrutt av stopp, pause eller av
my %lastBegin;  # client_id => hvilken TRM-plugin som sist startet avspilling (fra «trm playbegin»)
my $ME = 'TrmPocketCasts';
my %saved;      # client_id => session from before a Lyrion restart, until its player is back with the same episode
my $savedSig = '';
my $SESS_KEY = 'trmpocketcasts:sessions:1';
my $SESS_TTL = 30 * 86400;

# Lyrion slår opp metadata med Tie::RegexpHash, der første treff vinner. Dette mønsteret
# treffer bare URL-er som denne pluginen selv har startet, så ingen andre plugins skygges.
# (?#TrmPocketCasts) gir mønsteret en egen tekst: Lyrion lagrer leverandørene etter mønsterets tekst,
# så like mønstre i flere plugins overskriver hverandre.
my $META_RE = eval { no warnings 'regexp'; use re 'eval'; qr{(?#TrmPocketCasts)\A(?(?{ exists $urlMeta{$_} })|(*FAIL))} };

sub _metaProvider {
	my ($client, $url) = @_;
	return undef unless $url && $urlMeta{$url};
	$urlMetaSeq{$url} = ++$pluginCacheSeq;
	return { %{ $urlMeta{$url} } };
}

sub _rememberUrlMeta {
	my ($url, $meta) = @_;
	return unless $url;
	$urlMeta{$url}    = $meta;
	$urlMetaSeq{$url} = ++$pluginCacheSeq;
	while (scalar(keys %urlMeta) > $URL_META_MAX) {
		my ($oldest) = sort { ($urlMetaSeq{$a} || 0) <=> ($urlMetaSeq{$b} || 0) } keys %urlMeta;
		last unless defined $oldest;
		delete $urlMeta{$oldest};
		delete $urlMetaSeq{$oldest};
	}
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
	if (my $sess = $sessions{$cid}) {
		_syncClientSession($client, 1);
		_closeSession($client, $sess) if $sessions{$cid} && $sessions{$cid} == $sess;
	}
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
	return 1 if $cur_url eq $sess->{url};
	return 1 if $sess->{redirect_url} && $cur_url eq $sess->{redirect_url};

	# Lyrion replaces a redirected track with a new one and keeps the address we started in «redir».
	# This is exact, so it holds for slow redirects and when something else was playing before.
	my $track = eval { Slim::Player::Playlist::track($client) };
	my $redir = (ref($track) && eval { $track->can('redir') }) ? (eval { $track->redir } || '') : '';
	if ($redir && $redir eq $sess->{url}) {
		$sess->{redirect_url} = $cur_url;
		_rememberUrlMeta($cur_url, $urlMeta{ $sess->{url} }) if $urlMeta{ $sess->{url} };
		return 1;
	}
	
	# Omdirigering til CDN de første sekundene, men bare hvis ingen annen TRM-plugin har startet noe siden
	if (!$sess->{stopped} && (time() - ($sess->{started_at} || 0)) <= 12 && $cur_url =~ m{^https?://}
		&& (($lastBegin{ $client->id } || $ME) eq $ME)) {
		$sess->{redirect_url} = $cur_url;
		_rememberUrlMeta($cur_url, $urlMeta{ $sess->{url} }) if $urlMeta{ $sess->{url} };
		return 1;
	}
	return 0;
}

sub _startSession {
	my ($client, $sess) = @_;
	delete $saved{ $client->id };
	$sessions{ $client->id } = $sess;
}

# Sessions live in memory, but a copy is kept in Lyrion's cache so that a restart does not take away
# skipping, chapters and the position. The copy never holds account credentials, only the account id.
sub _storeSessions {
	my %out = %saved;
	my $sig = '';
	for my $cid (keys %sessions) {
		my $sess = $sessions{$cid};
		next unless ref($sess) eq 'HASH' && $sess->{url} && $sess->{ep_uuid};
		my %c = map { $_ => $sess->{$_} } grep { defined $sess->{$_} }
			qw(source started_at acc ep_uuid pod_uuid url redirect_url title subtitle badge duration last_pos heard image chapters);
		$c{meta} = { %{ $urlMeta{ $sess->{url} } } } if $urlMeta{ $sess->{url} };
		$out{$cid} = \%c;
	}
	for my $cid (sort keys %out) {
		my $c = $out{$cid};
		$sig .= join('|', $cid, $c->{started_at} || 0, $c->{redirect_url} || '', $c->{last_pos} || 0, scalar(@{ $c->{chapters} || [] })) . "\n";
	}
	return if $sig eq $savedSig;
	$savedSig = $sig;
	eval { Slim::Utils::Cache->new->set($SESS_KEY, \%out, $SESS_TTL); 1 }
		or $log->warn("TRM: could not keep the sessions for a restart: $@");
}

sub _loadSessions {
	my $in = eval { Slim::Utils::Cache->new->get($SESS_KEY) };
	return unless ref($in) eq 'HASH';
	%saved = map { $_ => $in->{$_} } grep { ref($in->{$_}) eq 'HASH' && $in->{$_}{url} } keys %$in;
}

# Gives the player its session back after a restart, if the same episode is still the current track.
sub _restoreSession {
	my ($client) = @_;
	my $cid  = $client->id;
	my $sess = $saved{$cid} or return;
	return delete $saved{$cid} if $sessions{$cid};
	return unless eval { Slim::Player::Playlist::url($client) };    # the playlist is not loaded yet
	delete $saved{$cid};
	return unless Plugins::TrmPocketCasts::Api::get_account($sess->{acc});
	my $meta = delete $sess->{meta};
	$sess->{acc_epoch}      = Plugins::TrmPocketCasts::Api::account_epoch($sess->{acc});
	$sess->{pos_unverified} = 1;    # another device may have moved on in the meantime
	$sess->{seek_pending}   = 0;
	$sess->{stopped}        = 1;
	return unless _sessionMatchesCurrentTrack($client, $sess);
	if (ref($meta) eq 'HASH') {
		_rememberUrlMeta($_, $meta) for grep { $_ } $sess->{url}, $sess->{redirect_url};
	}
	$sess->{resume_pos} = $sess->{restart_pos} = int($sess->{last_pos}) if ($sess->{last_pos} || 0) > 15;
	$sessions{$cid} = $sess;
	_resumeAfterRestart($client, $sess) if $client->isPlaying();
}

# The playlist starts the episode from the beginning after a restart. Goes back to where it was, once.
sub _resumeAfterRestart {
	my ($client, $sess) = @_;
	$sess->{stopped} = 0;
	my $pos = delete $sess->{restart_pos} or return;
	return if int(eval { Slim::Player::Source::songTime($client) } || 0) > 15;
	$sess->{seek_pending} = 1;
	_seekWhenPlaying($client, $sess, $pos, 0);
}

sub clear_account_sessions {
	my ($id) = @_;
	return unless defined $id && length $id;
	for my $cid (keys %sessions) {
		delete $sessions{$cid} if ref($sessions{$cid}) eq 'HASH' && ($sessions{$cid}{acc} // '') eq $id;
	}
	for my $cid (keys %saved) {
		delete $saved{$cid} if ($saved{$cid}{acc} // '') eq $id;
	}
}

# Non-blocking chapters hydration for NowPlaying (never delays playback start).
sub _hydrateSessionChapters {
	my ($client, $sess, $acc, $podUuid, $epUuid) = @_;
	return unless $client && $sess && defined($acc) && length($acc)
		&& defined($podUuid) && length($podUuid)
		&& defined($epUuid) && length($epUuid);
	my $cid = $client->id;
	Plugins::TrmPocketCasts::Api::episode_details($acc, $podUuid, $epUuid, sub {
		my $info = shift || {};
		my $chs  = $info->{chapters} || [];
		if (@$chs && $sessions{$cid} && $sessions{$cid} == $sess) {
			$sess->{chapters} = [ map { { title => $_->{title}, start => int($_->{start} || 0) } } @$chs ];
		}
	}, sub {});
}

sub _seekWhenPlaying {
	my ($client, $sess, $targetPos, $attempt) = @_;
	return unless $client && $sess && ($sessions{ $client->id } || {}) == $sess;
	if (!$targetPos || $targetPos <= 2) {
		$sess->{seek_pending} = 0;
		return;
	}
	$sess->{resume_pos} = int($targetPos);
	$sess->{resume_until} = time() + 12;
	my $is_playing = $client->isPlaying();
	my $dur = eval { $client->playingSong() ? $client->playingSong()->duration() : 0 } || 0;
	if ($is_playing && ($dur > 0 || $attempt >= 4)) {
		eval { $client->execute(['time', int($targetPos)]) };
		$sess->{last_pos}     = int($targetPos);
		$sess->{seek_pending} = 0;
		my $tries = ($sess->{seek_verify} || 0) + 1;
		$sess->{seek_verify} = $tries;
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 3, sub {
			return unless ($sessions{ $client->id } || {}) == $sess;
			my $now = int(eval { Slim::Player::Source::songTime($client) } || 0);
			if ($now >= $targetPos - 30) {
				delete $sess->{resume_pos};
				return;
			}
			if ($tries < 3) {
				_seekWhenPlaying($client, $sess, $targetPos, 4);
			} else {
				$log->warn("TRM: spoling til $targetPos s ble ikke bekreftet (står på $now s); bokmerket beholdes");
			}
		});
		return;
	}
	if ($attempt < 15) {
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.45, sub {
			_seekWhenPlaying($client, $sess, $targetPos, $attempt + 1);
		});
	} else {
		$sess->{seek_pending} = 0;
		$log->warn("TRM: spillet startet ikke i tide for spoling til $targetPos s; bokmerket beholdes");
	}
}

sub _syncClientSession {
	my ($client, $force) = @_;
	return unless $client;
	my $cid  = $client->id;
	my $sess = $sessions{$cid} or return;
	if (!Plugins::TrmPocketCasts::Api::get_account($sess->{acc})
		|| (defined($sess->{acc_epoch})
			&& Plugins::TrmPocketCasts::Api::account_epoch($sess->{acc}) != $sess->{acc_epoch})) {
		delete $sessions{$cid};
		return;
	}
	if (!_sessionMatchesCurrentTrack($client, $sess)) {
		_closeSession($client, $sess);
		delete $sessions{$cid};
		return;
	}
	$sess->{stopped} = 0 if $client->isPlaying();
	return if $sess->{stopped};
	return if $sess->{seek_pending};
	my $pos = int(eval { Slim::Player::Source::songTime($client) } || 0);
	return if $pos < 3 && ($sess->{last_pos} || 0) > 15;
	return if $sess->{resume_pos} && $pos < $sess->{resume_pos} - 60;
	$sess->{heard} = 1 if $pos >= 3;
	$pos ||= int($sess->{last_pos} || 0);
	# Never push an unchanged position, even on forced syncs.
	return if defined($sess->{last_synced_pos}) && $pos == $sess->{last_synced_pos};
	return if !$force && defined($sess->{last_synced_pos}) && abs($pos - $sess->{last_synced_pos}) < 10;
	$sess->{last_pos} = $pos;
	_savePosition($sess, $pos);
}

# Reads the position every few seconds, without any network traffic. A stopped player reports 0,
# so this is what tells whether the episode was heard to the end, and where a stop happened.
sub _samplePosition {
	my ($client, $sess) = @_;
	return if $sess->{stopped} || $sess->{seek_pending} || !$client->isPlaying(1);
	return unless _sessionMatchesCurrentTrack($client, $sess);
	my $pos = int(eval { Slim::Player::Source::songTime($client) } || 0);
	return if $pos < 3;
	return if $sess->{resume_pos} && $pos < $sess->{resume_pos} - 60;
	$sess->{last_pos} = $pos;
	$sess->{heard}    = 1;
}

sub _sampleAll {
	Slim::Utils::Timers::killTimers(undef, \&_sampleAll);
	Slim::Utils::Timers::setTimer(undef, time() + 5, \&_sampleAll);
	for my $cid (keys %saved) {
		my $client = Slim::Player::Client::getClient($cid) or next;
		_restoreSession($client);
	}
	for my $cid (keys %sessions) {
		my $client = Slim::Player::Client::getClient($cid) or next;
		_samplePosition($client, $sessions{$cid});
	}
	_storeSessions();
}

sub _heardToEnd {
	my ($sess) = @_;
	my $dur = int($sess->{duration} || 0);
	return ($sess->{heard} && !$sess->{stopped} && $dur >= 60 && ($sess->{last_pos} || 0) >= $dur - 20) ? 1 : 0;
}

# Playback of the episode is over: mark it as played if it was heard to the end, otherwise save where it stopped.
sub _closeSession {
	my ($client, $sess) = @_;
	return if $sess->{stopped} || !$sess->{heard};
	return unless $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid};
	my $pos = int($sess->{last_pos} || 0);
	if (_heardToEnd($sess)) {
		delete $sessions{ $client->id } if ($sessions{ $client->id } || {}) == $sess;
		_whenVerified($sess, $pos, sub {
			Plugins::TrmPocketCasts::Api::update_progress(
				$sess->{acc}, $sess->{ep_uuid}, $sess->{pod_uuid}, int($sess->{duration}), 3, undef, 0, $sess->{acc_epoch}
			);
		});
		return;
	}
	return if defined($sess->{last_synced_pos}) && $pos == $sess->{last_synced_pos};
	_savePosition($sess, $pos);
}

sub _accountUnchanged {
	my ($sess) = @_;
	return (Plugins::TrmPocketCasts::Api::get_account($sess->{acc})
		&& (!defined($sess->{acc_epoch})
			|| Plugins::TrmPocketCasts::Api::account_epoch($sess->{acc}) == $sess->{acc_epoch})) ? 1 : 0;
}

# Runs $code only when writing $pos cannot overwrite newer progress on the account.
sub _whenVerified {
	my ($sess, $pos, $code) = @_;
	return unless _accountUnchanged($sess);
	return if defined($sess->{account_min_pos}) && $pos < $sess->{account_min_pos};

	# If account state was unreadable at playback start, verify before writing.
	if ($sess->{pos_unverified}) {
		return unless $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid};
		Plugins::TrmPocketCasts::Api::_fetch_user_podcast_sync($sess->{acc}, $sess->{pod_uuid}, sub {
			my ($syncMap, $syncOk) = @_;
			return unless $syncOk;
			return unless $sess->{pos_unverified};
			return unless _accountUnchanged($sess);
			$sess->{pos_unverified} = 0;
			my $sy           = (ref($syncMap) eq 'HASH') ? $syncMap->{ $sess->{ep_uuid} } : undef;
			my $remotePos    = (ref($sy) eq 'HASH') ? int($sy->{playedUpTo}    || 0) : 0;
			my $remoteStatus = (ref($sy) eq 'HASH') ? int($sy->{playingStatus} || 0) : 0;
			$sess->{account_min_pos} = ($remoteStatus == 3 ? 999_999_999 : $remotePos);
			return if $pos < $sess->{account_min_pos};
			$code->();
		}, undef, $sess->{acc_epoch});
		return;
	}
	$code->();
}

sub _savePosition {
	my ($sess, $pos) = @_;
	_whenVerified($sess, $pos, sub {
		$sess->{last_synced_pos} = $pos;
		$sess->{last_sync_epoch} = time();
		_pushPosition($sess, $pos);
	});
}

sub _periodicSync {
	Slim::Utils::Timers::killTimers(undef, \&_periodicSync);
	Slim::Utils::Timers::setTimer(undef, time() + 30, \&_periodicSync);
	for my $client (Slim::Player::Client::clients()) {
		next unless $client->isPlaying();
		_syncClientSession($client, 0);
	}
}

sub _onPlayerEvent {
	my $request = shift;
	my $client  = $request->client or return;
	my $cmd     = $request->getRequest(0) || '';
	my $subcmd  = $request->getRequest(1) || '';
	my $cid     = $client->id;
	_restoreSession($client) if $saved{$cid};
	if ($cmd eq 'play') {
		my $sess = $sessions{$cid};
		if ($sess) {
			if (_sessionMatchesCurrentTrack($client, $sess)) {
				_resumeAfterRestart($client, $sess);
			} else {
				delete $sessions{$cid};
			}
		}
		return;
	}
	if ($cmd eq 'playlist' && ($subcmd eq 'play' || $subcmd eq 'load' || $subcmd eq 'loadtracks' || $subcmd eq 'playtracks' || $subcmd eq 'clear')) {
		my $sess = $sessions{$cid};
		if ($sess) {
			my $item = $request->getParam('_item') // '';
			if ($subcmd eq 'clear' || ($item ne '' && $item ne ($sess->{url} // '') && $item ne ($sess->{redirect_url} // ''))) {
				_samplePosition($client, $sess);
				_closeSession($client, $sess);
				delete $sessions{$cid};
			}
		}
		return;
	}
	if ($cmd eq 'playlist' && ($subcmd eq 'stop' || $subcmd eq 'newsong')) {
		my $sess = $sessions{$cid} or return;
		if ($subcmd eq 'stop') {
			_closeSession($client, $sess);
			$sess->{stopped} = 1;
		} elsif (!_sessionMatchesCurrentTrack($client, $sess)) {
			_closeSession($client, $sess);
			delete $sessions{$cid} if ($sessions{$cid} || {}) == $sess;
		} elsif (_heardToEnd($sess) && (eval { Slim::Player::Source::songTime($client) } || 0) < 5) {
			_closeSession($client, $sess);    # the playlist repeats the same episode
		} elsif ($sess->{restart_pos}) {
			_resumeAfterRestart($client, $sess);
		}
		return;
	}
	if ($cmd eq 'pause') {
		if ($client->isPlaying()) {
			my $sess = $sessions{$cid};
			if ($sess) {
				if (_sessionMatchesCurrentTrack($client, $sess)) {
					_resumeAfterRestart($client, $sess);
				} else {
					delete $sessions{$cid};
				}
			}
		} else {
			_syncClientSession($client, 1);
			$sessions{$cid}{stopped} = 1 if $sessions{$cid};
		}
	} elsif ($cmd eq 'stop') {
		_closeSession($client, $sessions{$cid}) if $sessions{$cid};
		$sessions{$cid}{stopped} = 1 if $sessions{$cid};
	}
}

sub initPlugin {
	my $class = shift;
	$prefs->init({ accounts_pocketcasts => {} });
	# Første oppstart: hent kontoer fra TrmKomplett (de gamle innstillingene står urørt)
	my $old = preferences('plugin.trmkomplett');
	if (!%{ $prefs->get('accounts_pocketcasts') || {} } && ref($old->get('accounts_pocketcasts')) eq 'HASH') {
		$prefs->set('accounts_pocketcasts', $old->get('accounts_pocketcasts'));
		$log->warn("TRM: kopierte accounts_pocketcasts fra TrmKomplett");
	}

	if (main::WEBUI) {
		require Plugins::TrmPocketCasts::Settings;
		Plugins::TrmPocketCasts::Settings->new;
	}

	Slim::Control::Request::addDispatch(['trm', 'pc_session'],  [1, 1, 0, \&sessionQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_seek'],     [1, 0, 1, \&seekCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_sync_now'], [1, 0, 0, \&syncNowCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_list'],          [0, 1, 1, \&pcListQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_pod'],           [0, 1, 1, \&pcPodQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_play'],          [1, 0, 1, \&pcPlayCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_done'],          [1, 0, 1, \&pcDoneCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_search'],        [0, 1, 1, \&pcSearchQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_discover'],      [0, 1, 1, \&pcDiscoverQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_discover_list'], [0, 1, 1, \&pcDiscoverListQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_subscribe'],     [0, 0, 1, \&pcSubscribeCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_unsubscribe'],   [0, 0, 1, \&pcUnsubscribeCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_upnext'],        [0, 0, 1, \&pcUpNextCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_ep_state'],      [0, 0, 1, \&pcEpStateCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_episode_info'],  [0, 1, 1, \&pcEpisodeInfoQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_folders'],       [0, 1, 1, \&pcFoldersQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_folder', '_op'], [0, 0, 1, \&pcFolderCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_playlists'],     [0, 1, 1, \&pcPlaylistsQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_resume_info'],   [0, 1, 1, \&resumeInfoQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_accounts'], [0, 1, 0, \&accountsQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_admin_login'], [0, 0, 1, \&adminLoginCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_admin_import_tok'], [0, 0, 1, \&adminImportTokCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_admin_del_account'], [0, 0, 1, \&adminDelAccountCmd]);

	my $metaOk = $META_RE && eval {
		Slim::Formats::RemoteMetadata->registerProvider(match => $META_RE, func => \&_metaProvider);
		1;
	};
	if (!$metaOk) {
		$log->warn("TRM: kunne ikke registrere RemoteMetadata-mønster på denne Perl-versjonen: " . ($@ || 'ukjent'));
		if (Slim::Formats::RemoteMetadata->can('registerDefaultProvider')) {
			eval { Slim::Formats::RemoteMetadata->registerDefaultProvider(\&_metaProvider) };
		}
	}

	# Felles signal mellom TRM-pluginene: hvem startet sist noe på en spiller
	Slim::Control::Request::addDispatch(['trm', 'playbegin'], [1, 0, 1, \&_noop]);
	Slim::Control::Request::subscribe(\&_onPlayBegin, [['trm'], ['playbegin']]);
	Slim::Control::Request::subscribe(\&_onStopCommand, [['stop', 'pause', 'mode', 'power', 'clear']]);

	# Ett abonnement: Lyrion husker bare det siste per funksjon, så to kall ville tatt bort pause og stopp
	Slim::Control::Request::subscribe(\&_onPlayerEvent, [['play', 'pause', 'stop', 'playlist']]);
	Slim::Utils::Timers::setTimer(undef, time() + 30, \&_periodicSync);
	Slim::Utils::Timers::setTimer(undef, time() + 5, \&_sampleAll);
	_loadSessions();

	# Vanlig Lyrion-app under «Mine tjenester» for Orange Squeeze, Material osv. (App.pm, TRM 2.2)
	eval { require Plugins::TrmPocketCasts::App; Plugins::TrmPocketCasts::App->init; 1 }
		or $log->error("TRM: kunne ikke starte appen: $@");

	$class->SUPER::initPlugin(@_);
}

sub shutdownPlugin {
	_storeSessions();
	Slim::Control::Request::unsubscribe(\&_onPlayBegin);
	Slim::Control::Request::unsubscribe(\&_onStopCommand);
	Slim::Control::Request::unsubscribe(\&_onPlayerEvent);
	Slim::Utils::Timers::killTimers(undef, \&_periodicSync);
	Slim::Utils::Timers::killTimers(undef, \&_sampleAll);
}

# trm pc_session: brukes av TrmTouchBoard (trm session) for å vise «spilles nå»
sub sessionQuery {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_PLAYER'));
	_restoreSession($client) if $saved{ $client->id };
	my $sess    = $sessions{ $client->id };
	if (!$sess || !_sessionMatchesCurrentTrack($client, $sess)) {
		$request->addResult('active', 0);
		$request->setStatusDone();
		return;
	}
	my $pos = $sess->{seek_pending}
		? int($sess->{last_pos} || 0)
		: int(eval { Slim::Player::Source::songTime($client) } || $sess->{last_pos} || 0);
	# The player counts from 0 for a few seconds before it gets to the place it was sent to.
	$pos = $sess->{resume_pos}
		if $sess->{resume_pos} && time() < ($sess->{resume_until} || 0) && $pos < $sess->{resume_pos} - 10;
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
	$request->addResult('channel',    $sess->{channel} || '');
	$request->addResult('lag',        int($sess->{lag} || 0));
	$request->addResult('book_id',    $sess->{book_id} || '');
	$request->addResult('ep_uuid',    $sess->{ep_uuid} || '');
	$request->addResult('podcast_uuid', $sess->{pod_uuid} || '');
	$request->addResult('image',      $sess->{image}) if $sess->{image};
	$request->addResult('synced_at',  $sess->{last_sync_epoch} || 0);
	my $ci = 0;
	for my $ch (@{ $sess->{chapters} || [] }) {
		$request->addResultLoop('chapters_loop', $ci, 'title', $ch->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PART_N', $ci + 1));
		$request->addResultLoop('chapters_loop', $ci, 'start', int($ch->{start} || 0));
		$ci++;
	}
	$request->addResult('chapters_count', $ci);
	$request->setStatusDone();
}

sub seekCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_PLAYER'));
	my $pos     = int($request->getParam('pos') // 0);
	$pos = 0 if $pos < 0;
	_restoreSession($client) if $saved{ $client->id };
	my $sess = $sessions{ $client->id };
	return if _seekHook($request, $client, $sess);
	eval { $client->execute(['time', $pos]) };
	if ($sess) {
		if (!_sessionMatchesCurrentTrack($client, $sess)) {
			delete $sessions{ $client->id };
		} else {
			delete $sess->{resume_pos};
			delete $sess->{restart_pos};
			delete $sess->{pos_unverified};
			delete $sess->{account_min_pos};
			$sess->{last_pos}        = $pos;
			$sess->{last_synced_pos} = $pos;
			$sess->{last_sync_epoch} = time();
			_pushPosition($sess, $pos);
		}
	}
	$request->addResult('pos', $pos);
	$request->setStatusDone();
}

sub syncNowCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_PLAYER'));
	_syncClientSession($client, 1);
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub _pushPosition {
	my ($sess, $pos) = @_;
	return unless $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid};
	return unless Plugins::TrmPocketCasts::Api::get_account($sess->{acc});
	return if defined($sess->{acc_epoch})
		&& Plugins::TrmPocketCasts::Api::account_epoch($sess->{acc}) != $sess->{acc_epoch};
	Plugins::TrmPocketCasts::Api::update_progress($sess->{acc}, $sess->{ep_uuid}, $sess->{pod_uuid}, $pos, 2, undef, 0, $sess->{acc_epoch});
}

sub _seekHook { return 0 }

# Til «Fortsett podkast»-flisa på brettet
sub resumeInfoQuery {
	my $request = shift;
	my $acc = $request->getParam('acc') || '';
	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::resume_episode($acc, sub {
		my ($ep) = @_;
		if ($ep) {
			$request->addResult('title',         $ep->{title});
			$request->addResult('podcast_title', $ep->{podcast_title});
			$request->addResult('image',         $ep->{image}) if $ep->{image};
		}
		$request->setStatusDone();
	}, sub { $request->setStatusDone() });
}

my $csrfToken = '';
my $rngCounter = 0;
my %hostIpCache;
my @kernelRoutesCache;
my $kernelRoutesAt = 0;

sub _trim {
	my $s = shift // '';
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _randHex16 {
	my $bytes = '';
	if (open(my $ur, '<:raw', '/dev/urandom')) {
		my $n = read($ur, $bytes, 16);
		close $ur;
		return unpack('H*', $bytes) if defined($n) && $n == 16;
	}
	my $prng = eval { require Crypt::PRNG; Crypt::PRNG::random_bytes_hex(16) };
	return lc($prng) if defined($prng) && $prng =~ /^[0-9a-f]{32}$/i;
	# Kryssplattform fallback for Windows Lyrion uten /dev/urandom (aldri die i WebUI)
	require Digest::SHA;
	require Time::HiRes;
	$rngCounter++;
	my $tick = eval { require Win32; Win32::GetTickCount() } // 0;
	my $seed = join(':', Time::HiRes::time(), $$, $rngCounter, $tick, rand(), rand(), \$csrfToken);
	return substr(Digest::SHA::hmac_sha256_hex($seed, "TRM-CSRF-$^O-$$"), 0, 32);
}

sub _constTimeEq {
	my ($a, $b) = @_;
	return 0 unless defined $a && defined $b;
	return 0 unless length($a) == length($b) && length($a) > 0;
	my $diff = 0;
	for my $i (0 .. length($a) - 1) {
		$diff |= ord(substr($a, $i, 1)) ^ ord(substr($b, $i, 1));
	}
	return $diff == 0 ? 1 : 0;
}

sub hentCsrfToken {
	if (!length($csrfToken)) {
		$csrfToken = _randHex16() . _randHex16();
	}
	return $csrfToken;
}

sub verifiserCsrfToken {
	my ($cand) = @_;
	return 0 unless length($csrfToken);
	return _constTimeEq(_trim($cand), $csrfToken);
}

sub _cleanIp {
	my ($ip) = @_;
	$ip //= '';
	$ip =~ s/^\s+|\s+$//g;
	$ip =~ s/^::ffff://i;
	$ip = $1 if $ip =~ /^(\d+\.\d+\.\d+\.\d+):\d+$/;
	return $ip;
}

sub _isLoopbackIp {
	my ($ip) = @_;
	$ip = _cleanIp($ip);
	return 0 unless length($ip);
	return 1 if $ip eq '127.0.0.1' || $ip eq '::1' || $ip =~ /^127\./;
	return 0;
}

sub _hasSshTunnelExposure {
	return 1 if -d '/usr/local/etc/ssh/tunnel' || -d '/etc/trm-ssh-tunnel' || -f '/usr/local/sbin/trm-tunnel-nokkel.sh';
	my $devs = eval { preferences('plugin.trmmobilserver')->get('devices') };
	return 1 if ref($devs) eq 'HASH' && scalar(keys %$devs) > 0;
	my $ute = eval { preferences('plugin.trmmobilserver')->get('ute') };
	return 1 if ref($ute) eq 'ARRAY' && scalar(@$ute) > 0;
	return 1 if !ref($ute) && defined($ute) && length(_trim($ute)) > 0;
	return 0;
}

sub _extractHttpPeerIp {
	my ($httpClient) = @_;
	return '' unless defined $httpClient;
	my $peer;
	$peer = eval { $httpClient->peerhost } if ref($httpClient);
	$peer = $Slim::Web::HTTP::peeraddr{$httpClient} if !defined($peer) || !length($peer);
	return _cleanIp($peer);
}

sub _extractRpcPeerIp {
	my ($request) = @_;
	my $conn = $request->connectionID;
	return '' unless defined $conn;
	return _extractHttpPeerIp($conn);
}

sub _isPrivateLanIpv4 {
	my ($ip) = @_;
	return 0 unless defined $ip && $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
	my ($a, $b, $c, $d) = (int($1), int($2), int($3), int($4));
	return 0 if $a > 255 || $b > 255 || $c > 255 || $d > 255;
	return 0 if $a == 127 || $a == 0;
	return 0 if $d < 1 || $d > 254;
	return 1 if $a == 10;
	return 1 if $a == 192 && $b == 168;
	return 1 if $a == 172 && $b >= 16 && $b <= 31;
	return 0;
}

sub _ipv4ToU32 {
	my ($ip) = @_;
	return undef unless _isPrivateLanIpv4($ip);
	my ($a, $b, $c, $d) = map { int($_) } split(/\./, $ip);
	return ($a << 24) | ($b << 16) | ($c << 8) | $d;
}

sub _peerMatchesLocalKernelSubnet {
	my ($peerIp, $serverIp) = @_;
	my $peerU32 = _ipv4ToU32($peerIp);
	return undef unless defined $peerU32;
	my $now = time();
	if ($now - $kernelRoutesAt >= 60) {
		@kernelRoutesCache = ();
		$kernelRoutesAt = $now;
		if (open(my $rfh, '<', '/proc/net/route')) {
			while (my $line = <$rfh>) {
				next if $line =~ /^Iface\b/;
				my ($iface, $destHex, $gwHex, undef, undef, undef, undef, $maskHex) = split(/\s+/, $line);
				next unless defined $maskHex && $gwHex eq '00000000';
				next if $iface =~ /^(?:lo|tun|tap|wg|tailscale|docker|br-|veth|virbr|cni)/i;
				next unless $destHex =~ /^[0-9A-Fa-f]{8}$/ && $maskHex =~ /^[0-9A-Fa-f]{8}$/;
				my $destU32 = unpack('N', pack('V', hex($destHex)));
				my $maskU32 = unpack('N', pack('V', hex($maskHex)));
				next if $maskU32 == 0 || $maskU32 == 0xFFFFFFFF;
				push @kernelRoutesCache, [$destU32, $maskU32];
			}
			close $rfh;
		}
	}
	return undef unless @kernelRoutesCache;
	my $srvU32 = defined($serverIp) ? _ipv4ToU32($serverIp) : undef;
	if (defined $srvU32) {
		for my $rt (@kernelRoutesCache) {
			my ($d, $m) = @$rt;
			if (($srvU32 & $m) == ($d & $m)) {
				return (($peerU32 & $m) == ($d & $m)) ? 1 : 0;
			}
		}
	}
	for my $rt (@kernelRoutesCache) {
		my ($d, $m) = @$rt;
		return 1 if ($peerU32 & $m) == ($d & $m);
	}
	return 0;
}

sub _resolveHostIpv4 {
	my ($host) = @_;
	$host = _trim($host);
	return undef unless length $host;
	return $host if _isPrivateLanIpv4($host);
	my $now = time();
	if (exists $hostIpCache{$host} && ($now - ($hostIpCache{$host}{ts} // 0)) < 60) {
		$hostIpCache{$host}{accessed} = ++$pluginCacheSeq;
		return $hostIpCache{$host}{ip};
	}
	my $packed = eval { (gethostbyname($host))[4] };
	my $ip;
	if (defined $packed && length($packed) == 4) {
		my $cand = join('.', unpack('C4', $packed));
		$ip = $cand if _isPrivateLanIpv4($cand);
	}
	$hostIpCache{$host} = { ip => $ip, ts => $now, accessed => ++$pluginCacheSeq };
	while (scalar(keys %hostIpCache) > $HOST_IP_CACHE_MAX) {
		my ($oldest) = sort { ($hostIpCache{$a}{accessed} || 0) <=> ($hostIpCache{$b}{accessed} || 0) } keys %hostIpCache;
		last unless defined $oldest;
		delete $hostIpCache{$oldest};
	}
	return $ip;
}

sub _isLanPeer {
	my ($peer) = @_;
	$peer = _cleanIp($peer);
	return 0 unless length($peer);
	if (_isLoopbackIp($peer)) {
		# På en lokal PC/Mac/Linux uten oppsatt SSH-tunnel skal http://localhost:9000 fungere normalt.
		# På piCorePlayer/Linux med SSH-tunnel sperres 127.0.0.1 strengt.
		return _hasSshTunnelExposure() ? 0 : 1;
	}
	return 0 if $peer eq '0.0.0.0';
	return 0 unless _isPrivateLanIpv4($peer);

	my $mobilLanHost = eval { _trim(preferences('plugin.trmmobilserver')->get('lan_host')) } // '';
	my $srvAddr = eval { _trim(Slim::Utils::Network::serverAddr()) } // '';
	my $lanIp = _resolveHostIpv4($mobilLanHost) || _resolveHostIpv4($srvAddr);

	my $kernelMatch = _peerMatchesLocalKernelSubnet($peer, $lanIp);
	return $kernelMatch if defined $kernelMatch;

	if (defined $lanIp && $lanIp =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})$/) {
		my $prefix = "$1.";
		return ($peer =~ /^\Q$prefix\E(\d{1,3})$/ && int($1) >= 1 && int($1) <= 254) ? 1 : 0;
	}
	# Fallback når serverens eget vertsnavn løses til 127.0.1.1 (Debian/Windows uten TrmMobilServer)
	return 1;
}

sub _isAllowedOriginOrHostValue {
	my ($rawHost) = @_;
	$rawHost = lc(_trim($rawHost));
	return 0 unless length $rawHost;
	my $h;
	if ($rawHost =~ /^\[([0-9a-f:]+)\](?::\d+)?$/i) {
		$h = "[$1]";
	} elsif ($rawHost =~ /^([^:]+)(?::\d+)?$/) {
		$h = $1;
	} else {
		return 0;
	}
	return 1 if $h eq '127.0.0.1' || $h eq 'localhost' || $h eq '[::1]';
	return 1 if _isPrivateLanIpv4($h);
	my $mobilLanHost = eval { lc(_trim(preferences('plugin.trmmobilserver')->get('lan_host'))) } // '';
	my $srvAddr = eval { lc(_trim(Slim::Utils::Network::serverAddr())) } // '';
	return 1 if length($mobilLanHost) && $h eq $mobilLanHost;
	return 1 if length($srvAddr) && $h eq $srvAddr;
	return 0;
}

sub _isValidLocalHostHeader {
	my ($req) = @_;
	return 0 unless defined $req;

	my $secFetch = lc(_trim(eval { $req->header('Sec-Fetch-Site') } // ''));
	return 0 if $secFetch eq 'cross-site';

	my $host = eval { $req->header('Host') };
	return 0 unless _isAllowedOriginOrHostValue($host);

	my $origin = lc(_trim(eval { $req->header('Origin') } // ''));
	if (length $origin) {
		return 0 if $origin eq 'null';
		return 0 unless $origin =~ m{^https?://([^/]+)};
		return 0 unless _isAllowedOriginOrHostValue($1);
	}
	return 1;
}

sub kreverAdminPin {
	my $harPinFn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'harAdminPin');
	return ($harPinFn && $harPinFn->()) ? 1 : 0;
}

sub verifiserAdminPin {
	my ($peer, $pin) = @_;
	my $harPinFn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'harAdminPin');
	return (1, undef) unless $harPinFn && $harPinFn->();
	my $fn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'verifiserAdminPin');
	return $fn->($peer, $pin) if $fn;
	return (1, undef);
}

sub _authorizeAccountAdminRpc {
	my ($request) = @_;
	my $src = $request->source // '';
	return (1, undef) if !length($src) && !defined($request->connectionID);
	my $peer = _extractRpcPeerIp($request);
	if (!_isLanPeer($peer)) {
		$log->warn("TrmPocketCasts: avviste kontoendring fra '$peer'");
		return (0, _tr($request->client, 'PLUGIN_TRMPOCKETCASTS_ERR_NO_SSH_ACCOUNT_CHANGE'));
	}
	if (!verifiserCsrfToken($request->getParam('csrf'))) {
		return (0, _tr($request->client, 'PLUGIN_TRMPOCKETCASTS_ERR_CSRF'));
	}
	if (kreverAdminPin()) {
		my ($ok, $err) = verifiserAdminPin($peer, $request->getParam('pin'));
		return (0, $err) unless $ok;
	}
	return (1, undef);
}

sub adminImportTokCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeAccountAdminRpc($request);
	return _fail($request, $authErr) unless $authOk;
	my $id   = lc($request->getParam('id') || 'main');
	my $tok  = $request->getParam('token') || '';
	return _fail($request, _tr($request->client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_TOKEN')) unless $tok;
	Plugins::TrmPocketCasts::Api::save_account($id, {
		label         => $request->getParam('label') || $id,
		email         => '',
		token         => $tok,
		refresh_token => ($request->getParam('refresh_token') || ''),
		uuid          => $request->getParam('uuid') || '',
	});
	Plugins::TrmPocketCasts::Api::bump_account_epoch($id);
	clear_account_sessions($id);
	Plugins::TrmPocketCasts::Api::clear_account_cache($id);
	eval { Plugins::TrmPocketCasts::App::clear_account_cache($id) };
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub accountsQuery {
	my $request = shift;
	my $all = Plugins::TrmPocketCasts::Api::accounts();
	my $i = 0;
	for my $id (sort keys %$all) {
		$request->addResultLoop('accounts_loop', $i, 'id',    $id);
		$request->addResultLoop('accounts_loop', $i, 'label', $all->{$id}{label} || $id);
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}

sub adminLoginCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeAccountAdminRpc($request);
	return _fail($request, $authErr) unless $authOk;
	my $id      = lc($request->getParam('id') || 'main');
	$id =~ s/[^a-z0-9_-]//g;
	my $label   = $request->getParam('label')    || $id;
	my $email   = $request->getParam('email')    || '';
	my $pwd     = $request->getParam('password') || '';
	return _fail($request, _tr($request->client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_CREDENTIALS')) unless $email && $pwd;
	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::login($id, $label, $email, $pwd, sub {
		$request->addResult('ok', 1);
		$request->addResult('id', $id);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub adminDelAccountCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeAccountAdminRpc($request);
	return _fail($request, $authErr) unless $authOk;
	my $id      = $request->getParam('id') || '';
	my $all = { %{ $prefs->get('accounts_pocketcasts') || {} } };
	delete $all->{$id};
	$prefs->set('accounts_pocketcasts', $all);
	Plugins::TrmPocketCasts::Api::bump_account_epoch($id);
	clear_account_sessions($id);
	Plugins::TrmPocketCasts::Api::clear_account_cache($id);
	eval { Plugins::TrmPocketCasts::App::clear_account_cache($id) };
	$request->addResult('ok', 1);
	$request->setStatusDone();
}
# Check TrmRettigheter app_pocketcasts permission for a player (when installed).
sub _checkPocketRights {
	my ($client) = @_;
	return (1, undef) unless $client;
	my $can = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'rights', '?']);
	if ($can && $can->getResult('_can')) {
		my $r = Slim::Control::Request::executeRequest($client, ['trm', 'rights']);
		my $res = $r ? $r->getResults : undef;
		if (ref($res) eq 'HASH' && exists $res->{app_pocketcasts} && !$res->{app_pocketcasts}) {
			return (0, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FORBIDDEN'));
		}
	}
	return (1, undef);
}

# Authorize player rights and resolve the Pocket Casts account for player RPCs.
# Never falls back to another player's account.
sub _authorizePlayerAccount {
	my ($request) = @_;
	my $client = $request->client;
	my ($rOk, $rErr) = _checkPocketRights($client);
	return (0, $rErr) unless $rOk;

	my $reqAcc   = _trim($request->getParam('acc') // '');
	my $boardAcc = $client ? _trim(_boardAcc($client, 'pocket')) : '';

	if (length $boardAcc) {
		if (length($reqAcc) && $reqAcc ne $boardAcc) {
			return (0, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FORBIDDEN'));
		}
		return (0, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $boardAcc))
			unless Plugins::TrmPocketCasts::Api::get_account($boardAcc);
		return (1, $boardAcc);
	}

	if (!length $reqAcc) {
		return (0, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	}
	return (0, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $reqAcc))
		unless Plugins::TrmPocketCasts::Api::get_account($reqAcc);
	return (1, $reqAcc);
}

sub _normalizeLang {
	my ($client, $raw) = @_;
	my $l = _trim($raw // '');
	if (!length $l) {
		$l = ($client && $client->can('languageOverride') ? ($client->languageOverride // '') : '')
			|| (eval { preferences('server')->get('language') } // '')
			|| 'EN';
	}
	return uc($l) =~ /^N[OB]/ ? 'NO' : 'EN';
}

sub pcListQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $tab    = lc(_trim($request->getParam('tab') // 'in_progress')) || 'in_progress';
	my $force  = $request->getParam('force') ? 1 : 0;
	my $offset = int($request->getParam('offset') // 0);
	$offset = 0 if $offset < 0;
	my $limit  = int($request->getParam('limit') // 500);
	$limit = 500  if $limit <= 0;
	$limit = 1000 if $limit > 1000;
	my $q      = _trim($request->getParam('q') // '');

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::fetch_tab($acc, $tab, $force, sub {
		my ($items, $accInfo) = @_;
		$request->addResult('account_label', ($accInfo && $accInfo->{label}) || $acc || 'Pocket Casts');
		$request->addResult('tab', $tab);

		my @filtered = @{ $items || [] };
		if (length $q) {
			my $qlc = lc($q);
			@filtered = grep {
				index(lc($_->{title} // ''), $qlc) >= 0
					|| index(lc($_->{author} // ''), $qlc) >= 0
					|| index(lc($_->{podcast_title} // ''), $qlc) >= 0
			} @filtered;
		}
		my $total = scalar(@filtered);
		my $end   = $offset + $limit - 1;
		$end = $total - 1 if $end >= $total;
		my @slice = ($offset < $total) ? @filtered[$offset .. $end] : ();

		my $i = 0;
		for my $it (@slice) {
			for my $k (qw(uuid podcast_uuid podcast_title title author url duration pos status image published sort_position)) {
				$request->addResultLoop('items_loop', $i, $k, $it->{$k}) if defined $it->{$k};
			}
			# When it was heard, in seconds, so that the history can be merged with other services.
			$request->addResultLoop('items_loop', $i, 'heard', int($it->{history_modified} / 1000)) if $it->{history_modified};
			if ($it->{state_known}) {
				$request->addResultLoop('items_loop', $i, 'starred',  $it->{starred}  ? 1 : 0);
				$request->addResultLoop('items_loop', $i, 'archived', $it->{archived} ? 1 : 0);
			} else {
				$request->addResultLoop('items_loop', $i, 'starred',  $it->{starred}  ? 1 : 0) if defined $it->{starred};
				$request->addResultLoop('items_loop', $i, 'archived', $it->{archived} ? 1 : 0) if defined $it->{archived};
			}
			$i++;
		}
		$request->addResult('count',    $i);
		$request->addResult('total',    $total);
		$request->addResult('offset',   $offset);
		$request->addResult('limit',    $limit);
		$request->addResult('has_more', ($offset + $i < $total) ? 1 : 0);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcPodQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc             = $accOrErr;
	my $uuid            = _trim($request->getParam('uuid') // '');
	my $offset          = int($request->getParam('offset') // 0);
	$offset = 0 if $offset < 0;
	my $limit           = int($request->getParam('limit') // 100);
	$limit = 100 if $limit <= 0;
	$limit = 500 if $limit > 500;
	my $sort            = lc(_trim($request->getParam('sort') // 'newest'));
	$sort = 'newest' unless $sort =~ /^(?:newest|oldest|shortest|longest|title)$/;
	my $q               = _trim($request->getParam('q') // '');
	my $force           = $request->getParam('force') ? 1 : 0;
	my $includeArchived = $request->getParam('include_archived') ? 1 : 0;

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::podcast_episodes($acc, $uuid, sub {
		my $d = shift || {};
		$request->addResult('uuid',              $d->{uuid} // $uuid);
		$request->addResult('title',             $d->{title} // '');
		$request->addResult('author',            $d->{author} // '');
		$request->addResult('description',       $d->{description} // '');
		$request->addResult('category',          $d->{category} // '');
		$request->addResult('episode_frequency', $d->{episode_frequency} // '');
		$request->addResult('show_type',         $d->{show_type} // '');
		$request->addResult('image',             $d->{image}) if defined $d->{image};
		$request->addResult('subscribed',        $d->{subscribed} ? 1 : 0);
		$request->addResult('default_sort',      $d->{default_sort} || 'newest');
		$request->addResult('total_episodes',    int($d->{total_episodes} // 0));
		$request->addResult('unfiltered_total',  int($d->{unfiltered_total} // $d->{total_episodes} // 0));
		$request->addResult('offset',            int($d->{offset} // $offset));
		$request->addResult('limit',             int($d->{limit} // $limit));
		$request->addResult('sort',              $d->{sort} || $sort);
		$request->addResult('has_more',          $d->{has_more} ? 1 : 0);

		my $i = 0;
		for my $ep (@{ $d->{episodes} || [] }) {
			for my $k (qw(uuid podcast_uuid podcast_title title url duration pos status image published season number episode_type)) {
				$request->addResultLoop('episodes_loop', $i, $k, $ep->{$k}) if defined $ep->{$k};
			}
			$request->addResultLoop('episodes_loop', $i, 'starred',  $ep->{starred}  ? 1 : 0);
			$request->addResultLoop('episodes_loop', $i, 'archived', $ep->{archived} ? 1 : 0);
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) }, {
		offset           => $offset,
		limit            => $limit,
		sort             => $sort,
		q                => $q,
		force            => $force,
		include_archived => $includeArchived,
	});
}

sub pcPlayCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_PLAYER'));
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc              = $accOrErr;
	my $startEpoch       = Plugins::TrmPocketCasts::Api::account_epoch($acc);
	my $seq              = _beginPlay($client);
	my $hasExplicitStart = 0;

	my $play_ep = sub {
		my ($ep) = @_;
		return _superseded($request) unless _isCurrentPlay($client, $seq);
		if (!Plugins::TrmPocketCasts::Api::get_account($acc)
			|| Plugins::TrmPocketCasts::Api::account_epoch($acc) != $startEpoch) {
			return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $acc));
		}
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_AUDIO_URL')) unless $ep && $ep->{url};
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_AUDIO_URL')) unless $ep->{url} =~ m{^https?://\S+$}i;
		my $pos = int($ep->{pos} || 0);
		my $dur = int($ep->{duration} || 0);
		$pos = 0 if !$hasExplicitStart && $dur > 60 && $pos >= $dur - 10;

		_rememberUrlMeta($ep->{url}, {
			title    => $ep->{title},
			artist   => $ep->{podcast_title} || 'Pocket Casts',
			album    => 'Pocket Casts',
			duration => $dur,
			($ep->{raw_cover} ? (cover => $ep->{raw_cover}, icon => $ep->{raw_cover}) : ()),
		});

		my $accInfo = Plugins::TrmPocketCasts::Api::get_account($acc) || {};
		my $sessAcc = $accInfo->{id} || $acc;
		my $sess = {
			source          => 'pocket',
			started_at      => time(),
			acc             => $sessAcc,
			acc_epoch       => Plugins::TrmPocketCasts::Api::account_epoch($sessAcc),
			ep_uuid         => $ep->{uuid},
			pod_uuid        => $ep->{podcast_uuid},
			url             => $ep->{url},
			title           => $ep->{title},
			subtitle        => $ep->{podcast_title} || 'Pocket Casts',
			badge           => 'Pocket Casts · ' . ($accInfo->{label} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST')),
			duration        => $dur,
			last_pos        => $pos,
			last_synced_pos => $pos,
			pos_unverified  => ($hasExplicitStart ? 0 : ($ep->{pos_unverified} ? 1 : 0)),
			seek_pending    => ($pos > 2 ? 1 : 0),
			chapters        => [],
			image           => $ep->{image},
		};
		_startSession($client, $sess);
		_hydrateSessionChapters($client, $sess, $acc, $ep->{podcast_uuid}, $ep->{uuid});

		$client->execute(['playlist', 'play', $ep->{url}, "$ep->{podcast_title}: $ep->{title}"]);
		_seekWhenPlaying($client, $sess, $pos, 0) if $pos > 2;

		$request->addResult('ok',       1);
		$request->addResult('title',    $ep->{title});
		$request->addResult('subtitle', $ep->{podcast_title});
		$request->addResult('pos',      $pos);
		$request->addResult('duration', $dur);
		$request->setStatusDone();
	};

	if ($request->getParam('resume')) {
		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::resume_episode($acc, sub {
			my ($ep) = @_;
			$play_ep->($ep);
		}, sub { _fail($request, $_[0]) });
	}

	my $epUuid     = _trim($request->getParam('uuid')        // '');
	my $podUuid    = _trim($request->getParam('podcast')     // '');
	my $epUrl      = _trim($request->getParam('url')         // '');
	my $startPos   = _trim($request->getParam('start_pos')   // '');
	my $chapterPos = _trim($request->getParam('chapter_pos') // '');
	my $fromStart  = $request->getParam('from_start') ? 1 : 0;
	my $explicitPos = 0;
	if (length($startPos) && $startPos =~ /^\d+(?:\.\d+)?$/) {
		$hasExplicitStart = 1;
		$explicitPos      = int($startPos);
	} elsif (length($chapterPos) && $chapterPos =~ /^\d+(?:\.\d+)?$/) {
		$hasExplicitStart = 1;
		$explicitPos      = int($chapterPos);
	} elsif ($fromStart) {
		$hasExplicitStart = 1;
		$explicitPos      = 0;
	}
	my $raw_cov = $podUuid
		? "https://static.pocketcasts.com/discover/images/200/$podUuid.jpg"
		: undef;
	my $hint = {
		uuid               => $epUuid,
		podcast_uuid       => $podUuid,
		podcast_title      => $request->getParam('pod_title') || 'Pocket Casts',
		title              => $request->getParam('title')     || 'Episode',
		url                => $epUrl,
		pos                => ($hasExplicitStart ? $explicitPos : ($request->getParam('pos') || 0)),
		has_explicit_start => $hasExplicitStart,
		explicit_pos       => $explicitPos,
		duration           => $request->getParam('duration')  || 0,
		raw_cover          => $raw_cov,
		image              => $raw_cov ? Slim::Web::ImageProxy::proxiedImage($raw_cov) : undef,
	};

	if (Plugins::TrmPocketCasts::Api::_is_valid_uuid($epUuid) && Plugins::TrmPocketCasts::Api::_is_valid_uuid($podUuid)) {
		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::resolve_episode($acc, $podUuid, $epUuid, $hint, sub {
			$play_ep->($_[0]);
		}, sub { _fail($request, $_[0]) });
	}

	$play_ep->($hint);
}

sub pcDoneCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_PLAYER'));
	my $sess    = $sessions{ $client->id };
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	if (!$authOk) {
		my ($rOk, $rErr) = _checkPocketRights($client);
		return _fail($request, $rErr) unless $rOk;
		my $reqAcc = _trim($request->getParam('acc') // '');
		if (!($sess && $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid} && !length($reqAcc))) {
			return _fail($request, $accOrErr);
		}
	}
	if ($sess && $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid}) {
		if (Plugins::TrmPocketCasts::Api::get_account($sess->{acc})
			&& (!defined($sess->{acc_epoch})
				|| Plugins::TrmPocketCasts::Api::account_epoch($sess->{acc}) == $sess->{acc_epoch})) {
			Plugins::TrmPocketCasts::Api::update_progress(
				$sess->{acc}, $sess->{ep_uuid}, $sess->{pod_uuid}, $sess->{duration} || $sess->{last_pos} || 0, 3, undef, 0, $sess->{acc_epoch}
			);
		}
		delete $sessions{ $client->id };
		$client->execute(['stop']);
	}
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub pcSearchQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $q      = _trim($request->getParam('q') // $request->getParam('term') // '');
	my $type   = lc(_trim($request->getParam('type') // 'all'));
	$type = 'all' unless $type =~ /^(?:all|podcasts|episodes)$/;
	my $offset = int($request->getParam('offset') // 0);
	$offset = 0 if $offset < 0;
	my $limit  = int($request->getParam('limit') // 30);
	$limit = 30  if $limit <= 0;
	$limit = 100 if $limit > 100;

	if (!length $q) {
		$request->addResult('query',          '');
		$request->addResult('podcasts_count', 0);
		$request->addResult('episodes_count', 0);
		$request->addResult('count',          0);
		$request->setStatusDone();
		return;
	}

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::search_combined($acc, $q, {
		type   => $type,
		offset => $offset,
		limit  => $limit,
	}, sub {
		my $res = shift || {};
		$request->addResult('query', $res->{query} // $q);

		my $pi = 0;
		for my $p (@{ $res->{podcasts} || [] }) {
			for my $k (qw(uuid title author image)) {
				$request->addResultLoop('podcasts_loop', $pi, $k, $p->{$k}) if defined $p->{$k};
			}
			$request->addResultLoop('podcasts_loop', $pi, 'subscribed', $p->{subscribed} ? 1 : 0);
			$pi++;
		}
		$request->addResult('podcasts_count', $pi);

		my $ei = 0;
		for my $ep (@{ $res->{episodes} || [] }) {
			for my $k (qw(uuid podcast_uuid podcast_title title url duration published image)) {
				$request->addResultLoop('episodes_loop', $ei, $k, $ep->{$k}) if defined $ep->{$k};
			}
			$ei++;
		}
		$request->addResult('episodes_count', $ei);
		$request->addResult('count',          $pi + $ei);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcDiscoverQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc        = $accOrErr;
	my $region     = lc(_trim($request->getParam('region') // ''));
	my $saveRegion = $request->getParam('save_region') ? 1 : 0;
	my $lang       = _normalizeLang($request->client, $request->getParam('lang'));

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::discover_index($acc, {
		region      => $region,
		save_region => $saveRegion,
		lang        => $lang,
	}, sub {
		my $d = shift || {};
		$request->addResult('region',      $d->{region}      // '');
		$request->addResult('region_name', $d->{region_name} // '');

		my $ri = 0;
		for my $r (@{ $d->{regions} || [] }) {
			for my $k (qw(code name)) {
				$request->addResultLoop('regions_loop', $ri, $k, $r->{$k}) if defined $r->{$k};
			}
			$ri++;
		}
		$request->addResult('regions_count', $ri);

		my $si = 0;
		for my $s (@{ $d->{sections} || [] }) {
			for my $k (qw(id title kind style source_id)) {
				$request->addResultLoop('sections_loop', $si, $k, $s->{$k}) if defined $s->{$k};
			}
			$si++;
		}
		$request->addResult('sections_count', $si);

		my $ci = 0;
		for my $c (@{ $d->{categories} || [] }) {
			for my $k (qw(id name source_id)) {
				$request->addResultLoop('categories_loop', $ci, $k, $c->{$k}) if defined $c->{$k};
			}
			$ci++;
		}
		$request->addResult('categories_count', $ci);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcDiscoverListQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc      = $accOrErr;
	my $sourceId = _trim($request->getParam('source_id') // '');
	return _fail($request, _tr($request->client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_SOURCE_ID')) unless length $sourceId;
	my $region   = lc(_trim($request->getParam('region') // ''));
	my $lang     = _normalizeLang($request->client, $request->getParam('lang'));
	my $offset   = int($request->getParam('offset') // 0);
	$offset = 0 if $offset < 0;
	my $limit    = int($request->getParam('limit') // 30);
	$limit = 30  if $limit <= 0;
	$limit = 100 if $limit > 100;

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::discover_list($acc, $sourceId, {
		region => $region,
		lang   => $lang,
		offset => $offset,
		limit  => $limit,
	}, sub {
		my $d = shift || {};
		$request->addResult('title',       $d->{title}       // '');
		$request->addResult('subtitle',    $d->{subtitle}    // '');
		$request->addResult('description', $d->{description} // '');

		my $i = 0;
		for my $it (@{ $d->{items} || [] }) {
			for my $k (qw(item_type uuid podcast_uuid podcast_title title author description url duration published image)) {
				$request->addResultLoop('items_loop', $i, $k, $it->{$k}) if defined $it->{$k};
			}
			$request->addResultLoop('items_loop', $i, 'subscribed', $it->{subscribed} ? 1 : 0)
				if exists $it->{subscribed};
			$i++;
		}
		$request->addResult('count',    $i);
		$request->addResult('total',    int($d->{total} // $i));
		$request->addResult('offset',   int($d->{offset} // $offset));
		$request->addResult('has_more', $d->{has_more} ? 1 : 0);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub _pcSetSubscriptionCmd {
	my ($request, $subscribe) = @_;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc  = $accOrErr;
	my $uuid = _trim($request->getParam('uuid') // '');
	return _fail($request, _tr($request->client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless $uuid =~ /^[0-9a-f-]+$/i;

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::set_podcast_subscription($acc, $uuid, $subscribe ? 1 : 0, sub {
		my $res = shift || {};
		$request->addResult('ok',         $res->{ok} ? 1 : 0);
		$request->addResult('uuid',       $res->{uuid} || $uuid);
		$request->addResult('subscribed', $res->{subscribed} ? 1 : 0);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcSubscribeCmd   { return _pcSetSubscriptionCmd($_[0], 1) }
sub pcUnsubscribeCmd { return _pcSetSubscriptionCmd($_[0], 0) }

sub pcUpNextCmd {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $client = $request->client;

	my $op = lc(_trim($request->getParam('op') // ''));
	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_OP'))
		unless $op =~ /^(?:play_next|play_last|remove|move|reorder|clear)$/;

	if ($op eq 'clear' && !$request->getParam('confirm')) {
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_CONFIRM_REQUIRED'));
	}

	my %params = (
		uuid      => _trim($request->getParam('uuid')      // ''),
		podcast   => _trim($request->getParam('podcast')   // ''),
		title     => $request->getParam('title')           // '',
		url       => _trim($request->getParam('url')       // ''),
		published => _trim($request->getParam('published') // ''),
		dir       => lc(_trim($request->getParam('dir')    // '')),
	);

	my $rawToIndex = $request->getParam('to_index');
	if (defined $rawToIndex && _trim($rawToIndex) =~ /^-?\d+$/) {
		$params{to_index} = int(_trim($rawToIndex));
	}

	my $rawUuids = $request->getParam('uuids');
	if (defined $rawUuids && length(_trim($rawUuids))) {
		$params{uuids} = [ grep { length $_ } map { _trim($_) } split /,/, $rawUuids ];
	}

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::up_next_mutate($acc, $op, \%params, sub {
		my $res = shift || {};
		$request->addResult('ok',    1);
		$request->addResult('op',    $res->{op} || $op);
		$request->addResult('count', int($res->{count} // 0));
		$request->addResult('unplayed_reset', $res->{unplayed_reset} ? 1 : 0) if exists $res->{unplayed_reset};
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcEpStateCmd {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $client = $request->client;

	my $epUuid  = _trim($request->getParam('uuid')    // '');
	my $podUuid = _trim($request->getParam('podcast') // '');
	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless $podUuid =~ /^[0-9a-f-]+$/i;
	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_EPISODE_ID'))
		unless $epUuid =~ /^[0-9a-f-]+$/i;

	my %changes;
	for my $flag (qw(played starred archived)) {
		my $v = $request->getParam($flag);
		if (defined $v && length(_trim($v))) {
			$changes{$flag} = $v ? 1 : 0;
		}
	}
	my $dur = $request->getParam('duration');
	if (defined $dur && length(_trim($dur)) && int($dur) > 0) {
		$changes{duration} = int($dur);
	}
	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_STATE_CHANGE'))
		unless exists($changes{played}) || exists($changes{starred}) || exists($changes{archived});

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::set_episode_state($acc, $podUuid, $epUuid, \%changes, sub {
		my $res = shift || {};
		$request->addResult('ok',           1);
		$request->addResult('uuid',         $res->{uuid}         || $epUuid);
		$request->addResult('podcast_uuid', $res->{podcast_uuid} || $podUuid);
		$request->addResult('status',       int($res->{status}))      if defined $res->{status};
		$request->addResult('pos',          int($res->{pos}))         if defined $res->{pos};
		$request->addResult('starred',      $res->{starred}  ? 1 : 0) if defined $res->{starred};
		$request->addResult('archived',     $res->{archived} ? 1 : 0) if defined $res->{archived};
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcEpisodeInfoQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $client = $request->client;

	my $epUuid  = _trim($request->getParam('uuid')    // '');
	my $podUuid = _trim($request->getParam('podcast') // '');
	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless $podUuid =~ /^[0-9a-f-]+$/i;
	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_EPISODE_ID'))
		unless $epUuid =~ /^[0-9a-f-]+$/i;

	my %hints;
	my $hTitle = _trim($request->getParam('title') // '');
	$hints{title} = $hTitle if length $hTitle;
	my $hPodTitle = _trim($request->getParam('pod_title') // $request->getParam('podcast_title') // '');
	$hints{podcast_title} = $hPodTitle if length $hPodTitle;
	my $hPub = _trim($request->getParam('published') // '');
	$hints{published} = $hPub if length $hPub;
	my $hDur = $request->getParam('duration');
	if (defined $hDur && _trim($hDur) =~ /^\d+$/ && int(_trim($hDur)) > 0) {
		$hints{duration} = int(_trim($hDur));
	}
	my $hPos = $request->getParam('pos');
	if (defined $hPos && _trim($hPos) =~ /^\d+$/) {
		$hints{pos} = int(_trim($hPos));
	}

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::episode_details($acc, $podUuid, $epUuid, sub {
		my $info = shift || {};
		my $notes = $info->{show_notes} // '';
		$request->addResult('uuid',           $info->{uuid}          // $epUuid);
		$request->addResult('podcast_uuid',   $info->{podcast_uuid}  // $podUuid);
		$request->addResult('title',          $info->{title})          if defined($info->{title})         && length($info->{title});
		$request->addResult('podcast_title',  $info->{podcast_title})  if defined($info->{podcast_title}) && length($info->{podcast_title});
		$request->addResult('published',      $info->{published})      if defined($info->{published})     && length($info->{published});
		$request->addResult('duration',       int($info->{duration}))  if defined($info->{duration})      && int($info->{duration}) > 0;
		$request->addResult('pos',            int($info->{pos}))       if defined($info->{pos});
		$request->addResult('status',         int($info->{status}))    if defined($info->{status})        && int($info->{status}) > 0;
		$request->addResult('starred',        $info->{starred}  ? 1 : 0) if defined($info->{starred});
		$request->addResult('archived',       $info->{archived} ? 1 : 0) if defined($info->{archived});
		$request->addResult('image',          $info->{image}) if defined $info->{image};
		$request->addResult('show_notes',     $notes);
		$request->addResult('has_show_notes', $info->{has_show_notes} ? 1 : (length($notes) ? 1 : 0));

		my $ci = 0;
		for my $ch (@{ $info->{chapters} || [] }) {
			$request->addResultLoop('chapters_loop', $ci, 'index', defined($ch->{index}) ? int($ch->{index}) : $ci);
			$request->addResultLoop('chapters_loop', $ci, 'title', $ch->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PART_N', $ci + 1));
			$request->addResultLoop('chapters_loop', $ci, 'start', int($ch->{start} || 0));
			$request->addResultLoop('chapters_loop', $ci, 'end',   int($ch->{end})) if defined $ch->{end};
			$request->addResultLoop('chapters_loop', $ci, 'url',   $ch->{url})      if defined $ch->{url} && length($ch->{url});
			$ci++;
		}
		$request->addResult('chapters_count', $ci);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) }, \%hints);
}

sub pcFoldersQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc        = $accOrErr;
	my $client     = $request->client;
	my $force      = $request->getParam('force') ? 1 : 0;
	my $folderUuid = _trim($request->getParam('folder_uuid') // '');
	my $offset     = int($request->getParam('offset') // 0);
	$offset = 0 if $offset < 0;
	my $limit      = int($request->getParam('limit') // 500);
	$limit = 500  if $limit <= 0;
	$limit = 1000 if $limit > 1000;

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::fetch_folders_and_podcasts($acc, $force, sub {
		my $res = shift || {};
		my $hasPlus = $res->{has_plus} ? 1 : 0;

		if (length $folderUuid) {
			return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED')) unless $hasPlus;
			my $folder;
			for my $f (@{ $res->{folders} || [] }) {
				if (defined($f->{folder_uuid}) && $f->{folder_uuid} eq $folderUuid) {
					$folder = $f;
					last;
				}
			}
			return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless $folder;

			my @pods  = @{ $folder->{podcasts} || [] };
			my $total = scalar(@pods);
			my $end   = $offset + $limit - 1;
			$end = $total - 1 if $end >= $total;
			my @slice = ($offset < $total) ? @pods[$offset .. $end] : ();

			$request->addResult('has_plus',    1);
			$request->addResult('folder_uuid', $folder->{folder_uuid});
			$request->addResult('folder_name', $folder->{name} // '');
			$request->addResult('color',       int($folder->{color} // 0));

			my $i = 0;
			for my $p (@slice) {
				for my $k (qw(uuid title author image)) {
					$request->addResultLoop('items_loop', $i, $k, $p->{$k}) if defined $p->{$k};
				}
				$request->addResultLoop('items_loop', $i, 'folder_uuid', $p->{folder_uuid} // $folder->{folder_uuid});
				$i++;
			}
			$request->addResult('total',    $total);
			$request->addResult('offset',   $offset);
			$request->addResult('limit',    $limit);
			$request->addResult('has_more', ($offset + $i < $total) ? 1 : 0);
			$request->addResult('count',    $i);
			$request->setStatusDone();
			return;
		}

		$request->addResult('has_plus', $hasPlus);
		$request->addResult('tier',     $res->{tier} // 'free');

		my $fi = 0;
		if ($hasPlus) {
			for my $f (@{ $res->{folders} || [] }) {
				$request->addResultLoop('folders_loop', $fi, 'uuid',               $f->{folder_uuid}) if defined $f->{folder_uuid};
				$request->addResultLoop('folders_loop', $fi, 'name',               $f->{name} // '');
				$request->addResultLoop('folders_loop', $fi, 'color',              int($f->{color} // 0));
				$request->addResultLoop('folders_loop', $fi, 'podcast_count',      int($f->{podcast_count} // scalar(@{ $f->{podcasts} || [] })));
				$request->addResultLoop('folders_loop', $fi, 'sort_position',      int($f->{sort_position} // 0));
				$request->addResultLoop('folders_loop', $fi, 'podcasts_sort_type', int($f->{podcasts_sort_type} // 0));
				my $firstImg = ($f->{podcasts} && @{ $f->{podcasts} }) ? $f->{podcasts}[0]{image} : undef;
				$request->addResultLoop('folders_loop', $fi, 'image', $firstImg) if defined $firstImg && length $firstImg;
				$fi++;
			}
		}
		$request->addResult('folders_count', $fi);

		my $ri = 0;
		for my $p (@{ $res->{unfiled_podcasts} || [] }) {
			for my $k (qw(uuid title author image)) {
				$request->addResultLoop('root_podcasts_loop', $ri, $k, $p->{$k}) if defined $p->{$k};
			}
			$request->addResultLoop('root_podcasts_loop', $ri, 'sort_position', int($p->{sort_position})) if defined $p->{sort_position};
			$ri++;
		}
		$request->addResult('root_count', $ri);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub pcFolderCmd {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $client = $request->client;
	my $op     = lc(_trim($request->getParam('_op') // $request->getParam('op') // ''));

	if ($op eq 'create') {
		my $name = _trim($request->getParam('name') // '');
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_FOLDER_NAME')) unless length $name;

		my %opts;
		my $rawColor = $request->getParam('color');
		if (defined $rawColor && _trim($rawColor) =~ /^-?\d+$/) {
			$opts{color} = int(_trim($rawColor));
		}
		my $rawPods = $request->getParam('podcasts');
		if (defined $rawPods && length(_trim($rawPods))) {
			$opts{podcast_uuids} = [ grep { length $_ } map { _trim($_) } split /,/, $rawPods ];
		}

		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::folder_create($acc, $name, \%opts, sub {
			my $res = shift || {};
			$request->addResult('ok',          1);
			$request->addResult('op',          'create');
			$request->addResult('folder_uuid', $res->{folder_uuid} // '');
			$request->addResult('name',        $res->{name} // $name);
			$request->addResult('color',       int($res->{color} // 0));
			$request->setStatusDone();
		}, sub { _fail($request, $_[0]) });
	}

	if ($op eq 'rename') {
		my $folderUuid = _trim($request->getParam('folder_uuid') // '');
		my $name       = _trim($request->getParam('name') // '');
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless length $folderUuid;
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_FOLDER_NAME')) unless length $name;

		my %opts;
		my $rawColor = $request->getParam('color');
		if (defined $rawColor && _trim($rawColor) =~ /^-?\d+$/) {
			$opts{color} = int(_trim($rawColor));
		}

		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::folder_rename($acc, $folderUuid, $name, \%opts, sub {
			my $res = shift || {};
			$request->addResult('ok',          1);
			$request->addResult('op',          'rename');
			$request->addResult('folder_uuid', $res->{folder_uuid} // $folderUuid);
			$request->addResult('name',        $res->{name} // $name);
			$request->addResult('color',       int($res->{color} // 0));
			$request->setStatusDone();
		}, sub { _fail($request, $_[0]) });
	}

	if ($op eq 'delete') {
		my $folderUuid = _trim($request->getParam('folder_uuid') // '');
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless length $folderUuid;
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_CONFIRM_REQUIRED'))
			unless ($request->getParam('confirm') // '') eq '1';

		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::folder_delete($acc, $folderUuid, sub {
			my $res = shift || {};
			$request->addResult('ok',             1);
			$request->addResult('op',             'delete');
			$request->addResult('folder_uuid',    $res->{folder_uuid} // $folderUuid);
			$request->addResult('moved_podcasts', int($res->{moved_podcasts} // 0));
			$request->setStatusDone();
		}, sub { _fail($request, $_[0]) });
	}

	if ($op eq 'move') {
		my @podUuids;
		my $rawPods   = $request->getParam('podcasts');
		my $singlePod = _trim($request->getParam('podcast') // '');
		if (defined $rawPods && length(_trim($rawPods))) {
			@podUuids = grep { length $_ } map { _trim($_) } split /,/, $rawPods;
		} elsif (length $singlePod) {
			@podUuids = ($singlePod);
		}
		return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID')) unless @podUuids;

		my $folderUuid = _trim($request->getParam('folder_uuid') // '');
		$folderUuid = '' if lc($folderUuid) eq 'none';

		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::folder_move_podcasts($acc, $folderUuid, \@podUuids, sub {
			my $res = shift || {};
			$request->addResult('ok',          1);
			$request->addResult('op',          'move');
			$request->addResult('folder_uuid', $res->{folder_uuid} // $folderUuid);
			$request->addResult('moved',       int($res->{moved_podcasts} // scalar(@podUuids)));
			$request->setStatusDone();
		}, sub { _fail($request, $_[0]) });
	}

	return _fail($request, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_FOLDER_OP'));
}

sub pcPlaylistsQuery {
	my $request = shift;
	my ($authOk, $accOrErr) = _authorizePlayerAccount($request);
	return _fail($request, $accOrErr) unless $authOk;
	my $acc    = $accOrErr;
	my $force  = $request->getParam('force') ? 1 : 0;
	my $plUuid = _trim($request->getParam('uuid') // '');

	if (length $plUuid) {
		my $offset = int($request->getParam('offset') // 0);
		$offset = 0 if $offset < 0;
		my $limit  = int($request->getParam('limit') // 100);
		$limit = 100 if $limit <= 0;
		$limit = 500 if $limit > 500;

		$request->setStatusProcessing();
		return Plugins::TrmPocketCasts::Api::playlist_episodes($acc, $plUuid, {
			force  => $force,
			offset => $offset,
			limit  => $limit,
		}, sub {
			my $res = shift || {};
			$request->addResult('uuid',             $res->{uuid}  // $plUuid);
			$request->addResult('title',            $res->{title} // '');
			$request->addResult('manual',           $res->{manual} ? 1 : 0);
			$request->addResult('download_only',    $res->{download_only} ? 1 : 0);
			$request->addResult('limited',          $res->{limited} ? 1 : 0);
			$request->addResult('scanned_podcasts', int($res->{scanned_podcasts} // 0));
			$request->addResult('total_podcasts',   int($res->{total_podcasts}   // 0));
			$request->addResult('total',            int($res->{total_episodes} // 0));
			$request->addResult('offset',           int($res->{offset} // $offset));
			$request->addResult('limit',            int($res->{limit}  // $limit));
			$request->addResult('has_more',         $res->{has_more} ? 1 : 0);

			my $i = 0;
			for my $it (@{ $res->{episodes} || [] }) {
				for my $k (qw(uuid podcast_uuid podcast_title title author url duration pos status image published)) {
					$request->addResultLoop('items_loop', $i, $k, $it->{$k}) if defined $it->{$k};
				}
				if ($it->{state_known}) {
					$request->addResultLoop('items_loop', $i, 'starred',  $it->{starred}  ? 1 : 0);
					$request->addResultLoop('items_loop', $i, 'archived', $it->{archived} ? 1 : 0);
				} else {
					$request->addResultLoop('items_loop', $i, 'starred',  $it->{starred}  ? 1 : 0) if defined $it->{starred};
					$request->addResultLoop('items_loop', $i, 'archived', $it->{archived} ? 1 : 0) if defined $it->{archived};
				}
				$i++;
			}
			$request->addResult('count', $i);
			$request->setStatusDone();
		}, sub { _fail($request, $_[0]) });
	}

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::fetch_playlists($acc, $force, sub {
		my $list = shift || [];
		my $i = 0;
		for my $pl (@$list) {
			$request->addResultLoop('items_loop', $i, 'uuid',            $pl->{uuid}) if defined $pl->{uuid};
			$request->addResultLoop('items_loop', $i, 'title',           $pl->{title} // '');
			$request->addResultLoop('items_loop', $i, 'manual',          $pl->{manual} ? 1 : 0);
			$request->addResultLoop('items_loop', $i, 'icon_id',         int($pl->{icon_id} // 0));
			$request->addResultLoop('items_loop', $i, 'sort_type',       int($pl->{sort_type} // 0));
			$request->addResultLoop('items_loop', $i, 'all_podcasts',    $pl->{all_podcasts} ? 1 : 0);
			$request->addResultLoop('items_loop', $i, 'starred',         $pl->{starred} ? 1 : 0);
			$request->addResultLoop('items_loop', $i, 'filter_hours',    int($pl->{filter_hours} // 0));
			$request->addResultLoop('items_loop', $i, 'filter_duration', $pl->{filter_duration} ? 1 : 0);
			$request->addResultLoop('items_loop', $i, 'longer_than',     int($pl->{longer_than} // 0));
			$request->addResultLoop('items_loop', $i, 'shorter_than',    int($pl->{shorter_than} // 0));
			$request->addResultLoop('items_loop', $i, 'download_only',   (!$pl->{manual} && $pl->{downloaded} && !$pl->{not_downloaded}) ? 1 : 0);
			$i++;
		}
		$request->addResult('count', $i);
		$request->addResult('total', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

1;
