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
use Slim::Utils::Log;
use Slim::Utils::Prefs;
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

my %sessions;   # client_id (MAC) => aktiv økt for denne tjenesten
my %urlMeta;    # strøm-URL => metadata for Lyrions «spilles nå»
my %playSeq;    # client_id => løpenummer mot dobbeltklikk
my %lastBegin;  # client_id => hvilken TRM-plugin som sist startet avspilling (fra «trm playbegin»)
my $ME = 'TrmPocketCasts';

# Lyrion slår opp metadata med Tie::RegexpHash, der første treff vinner. Dette mønsteret
# treffer bare URL-er som denne pluginen selv har startet, så ingen andre plugins skygges.
# (?#TrmPocketCasts) gir mønsteret en egen tekst: Lyrion lagrer leverandørene etter mønsterets tekst,
# så like mønstre i flere plugins overskriver hverandre.
my $META_RE = qr{(?#TrmPocketCasts)\A(?(?{ exists $urlMeta{$_} })|(*FAIL))};

sub _metaProvider {
	my ($client, $url) = @_;
	return undef unless $url && $urlMeta{$url};
	return { %{ $urlMeta{$url} } };
}

sub _rememberUrlMeta {
	my ($url, $meta) = @_;
	return unless $url;
	%urlMeta = () if scalar(keys %urlMeta) > 300;
	$urlMeta{$url} = $meta;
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
	Slim::Control::Request::executeRequest($client, ['trm', 'playbegin', "src:$ME"]);
	return { seq => ++$playSeq{$cid} };
}

sub _isCurrentPlay {
	my ($client, $t) = @_;
	my $cid = $client->id;
	return 0 unless ($playSeq{$cid} || 0) == $t->{seq};
	return (($lastBegin{$cid} || $ME) eq $ME) ? 1 : 0;
}

sub _noop { $_[0]->setStatusDone() }

sub _onPlayBegin {
	my $request = shift;
	my $client  = $request->client or return;
	my $src     = $request->getParam('src') || '';
	return if !$src || $src eq $ME;
	$lastBegin{ $client->id } = $src;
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
	
	# Omdirigering til CDN de første sekundene, men bare hvis ingen annen TRM-plugin har startet noe siden
	if ((time() - ($sess->{started_at} || 0)) <= 12 && $cur_url =~ m{^https?://}
		&& (($lastBegin{ $client->id } || $ME) eq $ME)) {
		$sess->{redirect_url} = $cur_url;
		$urlMeta{$cur_url} = $urlMeta{ $sess->{url} } if $urlMeta{ $sess->{url} };
		return 1;
	}
	return 0;
}

sub _startSession {
	my ($client, $sess) = @_;
	$sessions{ $client->id } = $sess;
}

sub _seekWhenPlaying {
	my ($client, $sess, $targetPos, $attempt) = @_;
	return unless $client && $sess && ($sessions{ $client->id } || {}) == $sess;
	if (!$targetPos || $targetPos <= 2) {
		$sess->{seek_pending} = 0;
		return;
	}
	$sess->{resume_pos} = int($targetPos);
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
	return if $sess->{seek_pending};
	if (!_sessionMatchesCurrentTrack($client, $sess)) {
		delete $sessions{$cid};
		return;
	}
	my $pos = int(eval { Slim::Player::Source::songTime($client) } || 0);
	return if $pos < 3 && ($sess->{last_pos} || 0) > 15;
	return if $sess->{resume_pos} && $pos < $sess->{resume_pos} - 60;
	$pos ||= int($sess->{last_pos} || 0);
	return if !$force && abs($pos - ($sess->{last_synced_pos} || -999)) < 10;
	$sess->{last_pos}        = $pos;
	$sess->{last_synced_pos} = $pos;
	$sess->{last_sync_epoch} = time();
	_pushPosition($sess, $pos);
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
	_syncClientSession($client, 1) if $cmd eq 'pause' || $cmd eq 'stop';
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
	Slim::Control::Request::addDispatch(['trm', 'pc_list'], [0, 1, 1, \&pcListQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_pod'], [0, 1, 1, \&pcPodQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_play'], [1, 0, 1, \&pcPlayCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_done'], [1, 0, 1, \&pcDoneCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_resume_info'], [0, 1, 1, \&resumeInfoQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_accounts'], [0, 1, 0, \&accountsQuery]);
	Slim::Control::Request::addDispatch(['trm', 'pc_admin_login'], [0, 0, 1, \&adminLoginCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_admin_import_tok'], [0, 0, 1, \&adminImportTokCmd]);
	Slim::Control::Request::addDispatch(['trm', 'pc_admin_del_account'], [0, 0, 1, \&adminDelAccountCmd]);

	Slim::Formats::RemoteMetadata->registerProvider(match => $META_RE, func => \&_metaProvider);

	# Felles signal mellom TRM-pluginene: hvem startet sist noe på en spiller
	Slim::Control::Request::addDispatch(['trm', 'playbegin'], [1, 0, 1, \&_noop]);
	Slim::Control::Request::subscribe(\&_onPlayBegin, [['trm'], ['playbegin']]);

	Slim::Control::Request::subscribe(\&_onPlayerEvent, [['pause', 'stop']]);
	Slim::Utils::Timers::setTimer(undef, time() + 30, \&_periodicSync);

	# Vanlig Lyrion-app under «Mine tjenester» for Orange Squeeze, Material osv. (App.pm, TRM 2.2)
	eval { require Plugins::TrmPocketCasts::App; Plugins::TrmPocketCasts::App->init; 1 }
		or $log->error("TRM: kunne ikke starte appen: $@");

	$class->SUPER::initPlugin(@_);
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onPlayBegin);
	Slim::Control::Request::unsubscribe(\&_onPlayerEvent);
	Slim::Utils::Timers::killTimers(undef, \&_periodicSync);
}

# trm pc_session: brukes av TrmTouchBoard (trm session) for å vise «spilles nå»
sub sessionQuery {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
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
	$request->addResult('channel',    $sess->{channel} || '');
	$request->addResult('lag',        int($sess->{lag} || 0));
	$request->addResult('book_id',    $sess->{book_id} || '');
	$request->addResult('ep_uuid',    $sess->{ep_uuid} || '');
	$request->addResult('image',      $sess->{image}) if $sess->{image};
	$request->addResult('synced_at',  $sess->{last_sync_epoch} || 0);
	my $ci = 0;
	for my $ch (@{ $sess->{chapters} || [] }) {
		$request->addResultLoop('chapters_loop', $ci, 'title', $ch->{title} || "Del " . ($ci + 1));
		$request->addResultLoop('chapters_loop', $ci, 'start', int($ch->{start} || 0));
		$ci++;
	}
	$request->addResult('chapters_count', $ci);
	$request->setStatusDone();
}

sub seekCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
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
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
	_syncClientSession($client, 1);
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub _pushPosition {
	my ($sess, $pos) = @_;
	return unless $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid};
	Plugins::TrmPocketCasts::Api::update_progress($sess->{acc}, $sess->{ep_uuid}, $sess->{pod_uuid}, $pos, 2);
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

sub _isLoopbackJsonRpc {
	my ($request) = @_;
	return 0 unless ($request->source // '') eq 'JSONRPC';
	my $conn = $request->connectionID;
	return 1 unless defined $conn;
	my $peer = ref($conn) ? eval { $conn->peerhost } : undef;
	$peer = $Slim::Web::HTTP::peeraddr{$conn} if !defined $peer || !length($peer);
	$peer //= '';
	$peer =~ s/^\s+|\s+$//g;
	$peer =~ s/^::ffff://i;
	$peer = $1 if $peer =~ /^(\d+\.\d+\.\d+\.\d+):\d+$/;
	return (!length($peer) || $peer eq '127.0.0.1' || $peer eq '::1' || $peer =~ /^127\./) ? 1 : 0;
}

sub adminImportTokCmd {
	my $request = shift;
	return _fail($request, 'Kontoendring tillates ikke over SSH-tunnel') if _isLoopbackJsonRpc($request);
	my $id   = lc($request->getParam('id') || 'main');
	my $tok  = $request->getParam('token') || '';
	return _fail($request, 'Mangler Pocket Casts-token') unless $tok;
	Plugins::TrmPocketCasts::Api::save_account($id, { label => $request->getParam('label') || $id, token => $tok, uuid => $request->getParam('uuid') || '' });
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
	return _fail($request, 'Kontoendring tillates ikke over SSH-tunnel') if _isLoopbackJsonRpc($request);
	my $id      = lc($request->getParam('id') || 'main');
	$id =~ s/[^a-z0-9_-]//g;
	my $label   = $request->getParam('label')    || $id;
	my $email   = $request->getParam('email')    || '';
	my $pwd     = $request->getParam('password') || '';
	return _fail($request, 'Mangler e-post eller passord') unless $email && $pwd;
	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::login($id, $label, $email, $pwd, sub {
		$request->addResult('ok', 1);
		$request->addResult('id', $id);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}

sub adminDelAccountCmd {
	my $request = shift;
	return _fail($request, 'Kontoendring tillates ikke over SSH-tunnel') if _isLoopbackJsonRpc($request);
	my $id      = $request->getParam('id') || '';
	my $all = { %{ $prefs->get('accounts_pocketcasts') || {} } };
	delete $all->{$id};
	$prefs->set('accounts_pocketcasts', $all);
	$request->addResult('ok', 1);
	$request->setStatusDone();
}
sub pcListQuery {
	my $request = shift;
	my $client  = $request->client;
	my $acc     = $request->getParam('acc')   || _boardAcc($client, 'pocket');
	my $tab     = $request->getParam('tab')   || 'in_progress';
	my $force   = $request->getParam('force') ? 1 : 0;

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::fetch_tab($acc, $tab, $force, sub {
		my ($items, $accInfo) = @_;
		$request->addResult('account_label', ($accInfo && $accInfo->{label}) || $acc || 'Pocket Casts');
		$request->addResult('tab', $tab);
		my $i = 0;
		for my $it (@$items) {
			for my $k (qw(uuid podcast_uuid podcast_title title author url duration pos status image)) {
				$request->addResultLoop('items_loop', $i, $k, $it->{$k}) if defined $it->{$k};
			}
			$i++;
			last if $i >= 80;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}
sub pcPodQuery {
	my $request = shift;
	my $client  = $request->client;
	my $acc     = $request->getParam('acc')  || _boardAcc($client, 'pocket');
	my $uuid    = $request->getParam('uuid') || '';

	$request->setStatusProcessing();
	Plugins::TrmPocketCasts::Api::podcast_episodes($acc, $uuid, sub {
		my $d = shift;
		$request->addResult('title', $d->{title});
		$request->addResult('uuid',  $d->{uuid});
		my $i = 0;
		for my $ep (@{ $d->{episodes} || [] }) {
			for my $k (qw(uuid podcast_uuid podcast_title title url duration pos status image)) {
				$request->addResultLoop('episodes_loop', $i, $k, $ep->{$k}) if defined $ep->{$k};
			}
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	}, sub { _fail($request, $_[0]) });
}
sub pcPlayCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
	my $acc     = $request->getParam('acc') || _boardAcc($client, 'pocket');
	my $seq     = _beginPlay($client);

	my $play_ep = sub {
		my ($ep) = @_;
		return _superseded($request) unless _isCurrentPlay($client, $seq);
		return _fail($request, 'Mangler lydadresse for episoden') unless $ep && $ep->{url};
		my $pos = int($ep->{pos} || 0);
		my $dur = int($ep->{duration} || 0);
		$pos = 0 if $dur > 60 && $pos >= $dur - 10;

		_rememberUrlMeta($ep->{url}, {
			title    => $ep->{title},
			artist   => $ep->{podcast_title} || 'Pocket Casts',
			album    => 'Pocket Casts',
			duration => $dur,
			($ep->{raw_cover} ? (cover => $ep->{raw_cover}, icon => $ep->{raw_cover}) : ()),
		});

		my $accInfo = Plugins::TrmPocketCasts::Api::get_account($acc) || {};
		my $sess = {
			source       => 'pocket',
			started_at   => time(),
			acc          => $accInfo->{id} || $acc,
			ep_uuid      => $ep->{uuid},
			pod_uuid     => $ep->{podcast_uuid},
			url          => $ep->{url},
			title        => $ep->{title},
			subtitle     => $ep->{podcast_title} || 'Pocket Casts',
			badge        => 'Pocket Casts · ' . ($accInfo->{label} || 'Podkast'),
			duration     => $dur,
			last_pos     => $pos,
			seek_pending => ($pos > 2 ? 1 : 0),
			chapters     => [],
			image        => $ep->{image},
		};
		_startSession($client, $sess);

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

	my $raw_cov = $request->getParam('podcast')
		? "https://static.pocketcasts.com/discover/images/200/" . $request->getParam('podcast') . ".jpg"
		: undef;
	$play_ep->({
		uuid          => $request->getParam('uuid')      || '',
		podcast_uuid  => $request->getParam('podcast')   || '',
		podcast_title => $request->getParam('pod_title') || 'Pocket Casts',
		title         => $request->getParam('title')     || 'Episode',
		url           => $request->getParam('url')       || '',
		pos           => $request->getParam('pos')       || 0,
		duration      => $request->getParam('duration')  || 0,
		raw_cover     => $raw_cov,
		image         => $raw_cov ? Slim::Web::ImageProxy::proxiedImage($raw_cov) : undef,
	});
}
sub pcDoneCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
	my $sess    = $sessions{ $client->id };
	if ($sess && $sess->{source} eq 'pocket' && $sess->{ep_uuid} && $sess->{pod_uuid}) {
		Plugins::TrmPocketCasts::Api::update_progress(
			$sess->{acc}, $sess->{ep_uuid}, $sess->{pod_uuid}, $sess->{duration} || $sess->{last_pos} || 0, 3
		);
		delete $sessions{ $client->id };
		$client->execute(['stop']);
	}
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

1;
