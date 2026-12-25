package Plugins::TrmPocketCasts::App;

# TRM Pocket Casts som vanlig Lyrion-app under «Mine tjenester» (TRM 2.2).
# Vises bare på spillere som har fått en innlogget Pocket Casts-konto (via TrmTouchBoard).
# Episodene er spor med egen adresse (trmpc://konto/ep/podkast/episode). Når et slikt spor
# skal spilles, slår protokollen opp lydfila og posisjonen, og avspillingen går deretter
# akkurat som fra Touch-appen: samme økt, samme spoling og samme synk tilbake.

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::OPMLBased);

use Time::HiRes ();
use URI::Escape qw(uri_escape_utf8 uri_unescape);
use Slim::Control::Request;
use Slim::Player::ProtocolHandlers;
use Slim::Utils::Log;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;

use Plugins::TrmPocketCasts::Api;

my $log = logger('plugin.trmpocketcasts');
my $P   = 'Plugins::TrmPocketCasts::Plugin';
my $SCHEME = 'trmpc';

my %itemMeta;   # trmpc://-adresse => { title, artist, cover }
my %epCache;    # "$acc:$ep_uuid" => episode fra siste liste (lydfil og posisjon)

sub clear_account_cache {
	my ($acc) = @_;
	return unless defined $acc && length $acc;
	delete $epCache{$_} for grep { /^\Q$acc\E:/ } keys %epCache;
}

sub getDisplayName { 'PLUGIN_TRMPOCKETCASTS_APP' }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub _pluginDataFor {
	my ($class, $key) = @_;
	return 'plugins/TrmPocketCasts/html/images/icon.png' if $key eq 'icon';   # plugin-siden har eget ikon
	return $P->_pluginDataFor($key);
}

sub init {
	my ($class) = @_;
	# Protokollklassen ligger i denne fila; si fra til Perl så Lyrion ikke leter etter en egen fil
	$INC{'Plugins/TrmPocketCasts/App/Handler.pm'} ||= __FILE__;
	Slim::Player::ProtocolHandlers->registerHandler($SCHEME, 'Plugins::TrmPocketCasts::App::Handler');
	Slim::Control::Request::subscribe(\&_onPlayPause, [['play', 'pause', 'mode']]);
	$class->initPlugin(
		feed   => \&handleFeed,
		tag    => 'trmpocketcasts',
		menu   => 'apps',
		is_app => 1,
		weight => 31,
	);
}

# ---- Felles oppslag ---------------------------------------------------------------------

sub _p {
	my ($name, @args) = @_;
	my $f = $P->can($name) or do { $log->warn("TRM-app: $P\::$name finnes ikke"); return; };
	return $f->(@args);
}

# Spillerens egne innstillinger: Pocket Casts-kontoen den har fått, '' hvis ingen
sub accFor {
	my ($client) = @_;
	my $acc = _p('_boardAcc', $client, 'pocket') // '';
	return '' unless $acc && Plugins::TrmPocketCasts::Api::get_account($acc);
	return $acc;
}

# Spillerens rettigheter fra TrmRettigheter («trm rights», uten «?»). Uten den pluginen: ingen begrensning.
# En nøkkel som mangler (app_* kommer i TrmRettigheter 1.1.0) betyr tillatt.
sub rights {
	my ($client) = @_;
	return {} unless $client;
	my $can = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'rights', '?']);
	return {} unless $can && $can->getResult('_can');
	my $r = Slim::Control::Request::executeRequest($client, ['trm', 'rights']);
	my $res = $r ? $r->getResults : undef;
	return ref($res) eq 'HASH' ? $res : {};
}

# Bare der det er logget inn (og ikke slått av i rettighetene)
sub condition {
	my ($class, $client) = @_;
	return 0 unless $client && accFor($client);
	my $r = rights($client);
	return 0 if exists $r->{app_pocketcasts} && !$r->{app_pocketcasts};
	return 1;
}

sub _url {
	my ($acc, @parts) = @_;
	return "$SCHEME://" . join('/', map { uri_escape_utf8($_ // '') } $acc, @parts);
}

sub parseUrl {
	my ($url) = @_;
	my ($rest) = ($url || '') =~ m{^$SCHEME://(.+)$} or return;
	return map { uri_unescape($_) } split m{/}, $rest;
}

sub metaFor { return $itemMeta{ $_[0] || '' } }

sub _remember {
	my ($url, $meta) = @_;
	%itemMeta = () if scalar(keys %itemMeta) > 2000;
	$itemMeta{$url} = $meta;
}

sub _fmtTime {
	my ($client, $s) = @_;
	$s = int($s || 0);
	return _tr($client, 'PLUGIN_TRMPOCKETCASTS_FMT_HM', int($s / 3600), int(($s % 3600) / 60)) if $s >= 3600;
	return _tr($client, 'PLUGIN_TRMPOCKETCASTS_FMT_M', int($s / 60));
}

sub _epItem {
	my ($client, $acc, $ep, $withPod) = @_;
	%epCache = () if scalar(keys %epCache) > 3000;
	$epCache{ "$acc:$ep->{uuid}" } = $ep;
	my $url = _url($acc, 'ep', $ep->{podcast_uuid}, $ep->{uuid});
	_remember($url, { title => $ep->{title}, artist => $ep->{podcast_title}, cover => $ep->{image} });
	my @l2;
	push @l2, $ep->{podcast_title} if $withPod && $ep->{podcast_title};
	if (int($ep->{status} || 0) == 3) {
		push @l2, _tr($client, 'PLUGIN_TRMPOCKETCASTS_PLAYED');
	} elsif ($ep->{pos} && $ep->{pos} > 30 && $ep->{duration}) {
		push @l2, _tr($client, 'PLUGIN_TRMPOCKETCASTS_TIME_LEFT', _fmtTime($client, $ep->{duration} - $ep->{pos}));
	} elsif ($ep->{duration}) {
		push @l2, _fmtTime($client, $ep->{duration});
	}
	return {
		name      => $ep->{title},
		line1     => $ep->{title},
		line2     => join(' · ', @l2),
		type      => 'audio',
		url       => $url,
		play      => $url,
		on_select => 'play',
		image     => $ep->{image},
		duration  => $ep->{duration},
	};
}

sub _errItems {
	my ($client, $err) = @_;
	return { items => [ { name => 'Pocket Casts: ' . ($err || _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_UNKNOWN')), type => 'text' } ] };
}

sub _tabFeed {
	my ($acc, $tab) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_tab($acc, $tab, 0, sub {
			my ($items) = @_;
			if ($tab eq 'subs') {
				return $cb->({ items => [ map {
					my $p = $_;
					{
						name  => $p->{title},
						line1 => $p->{title},
						line2 => $p->{author},
						type  => 'link',
						image => $p->{image},
						url   => _podFeed($acc, $p->{uuid}),
					}
				} @$items ] });
			}
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES_HERE'), type => 'text' } ] }) unless @$items;
			$cb->({ items => [ map { _epItem($client, $acc, $_, 1) } @$items ] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _podFeed {
	my ($acc, $uuid) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::podcast_episodes($acc, $uuid, sub {
			my $d = shift || {};
			my @eps = @{ $d->{episodes} || [] };
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES'), type => 'text' } ] }) unless @eps;
			$cb->({ items => [ map { _epItem($client, $acc, $_, 0) } @eps ] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub handleFeed {
	my ($client, $cb, $args) = @_;
	my $acc = accFor($client);
	if (!$acc) {
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_ACCOUNT_FOR_PLAYER'), type => 'text' } ] });
	}
	my $resume = _url($acc, 'resume');
	_remember($resume, { title => _tr($client, 'PLUGIN_TRMPOCKETCASTS_RESUME_PODCAST'), artist => 'Pocket Casts' });
	$cb->({ items => [
		{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_RESUME_WHERE_LEFT_OFF'), type => 'audio', url => $resume, play => $resume, on_select => 'play' },
		{ name => 'Up Next',         type => 'link', url => _tabFeed($acc, 'up_next') },
		{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_TAB_IN_PROGRESS'),   type => 'link', url => _tabFeed($acc, 'in_progress') },
		{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_TAB_NEW_EPISODES'),  type => 'link', url => _tabFeed($acc, 'new_releases') },
		{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_TAB_SUBSCRIPTIONS'), type => 'link', url => _tabFeed($acc, 'subs') },
	] });
}

# ---- Pause mens adressen hentes ---------------------------------------------------------

# Lyrion ser bort fra pause så lenge adressen til neste spor ikke er klar, og spiller derfor
# når svaret kommer. Stopp og av virker som de skal. Her blir en slik pause til stopp.
my %fetching;    # client_id => { nr => 1 hvis play- eller pauseknappen startet avspillingen, ellers 0 }
my $fetchNo = 0;

# Pakker inn svarfunksjonen til Lyrion, så vi vet når adressen er hentet
sub _whileFetching {
	my ($client, $cb) = @_;
	return $cb unless $client;
	my ($cid, $no) = ($client->id, ++$fetchNo);
	# «pause» uten verdi på en stoppet spiller starter musikken. Den skal ikke stoppe seg selv.
	my ($i, $byPause) = (0, 0);
	while (my $sub = (caller($i++))[3]) {
		$byPause = 1 if $sub eq 'Slim::Control::Commands::playcontrolCommand';
	}
	$fetching{$cid}{$no} = $byPause;
	return sub {
		delete $fetching{$cid}{$no};
		$cb->(@_);
	};
}

sub _onPlayPause {
	my $request = shift;
	my $client  = $request->client or return;
	my @fetches = map { $fetching{ $_->id } || () } ($client, $client->syncedWith);
	my $started = grep { $_ } map { values %$_ } @fetches;
	my $waiting = grep { !$_ } map { values %$_ } @fetches;
	for my $f (@fetches) { $_ = 0 for values %$f }

	my $cmd = $request->getRequest(0);
	$cmd = $request->getRequest(1) || '' if $cmd eq 'mode';
	return if $cmd ne 'pause' || $started || !$waiting;
	my $value = $request->getParam('_newvalue');
	return if defined $value && !$value && $request->getRequest(0) eq 'pause';   # «pause 0» betyr spill

	# Spiller forrige spor fortsatt (neste hentes på forhånd), har Lyrion satt det på pause selv
	my $c = $client->controller;
	return if !$c->isPlaying || $c->isPlaying(1) || $c->buffering;
	$client->execute(['stop']);
}

# ---- Avspilling -------------------------------------------------------------------------

sub resolve {
	my ($client, $song, $url, $ok, $fail) = @_;
	my ($acc, $kind, $podUuid, $epUuid) = parseUrl($url);
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless $acc && $kind;
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $acc)) unless Plugins::TrmPocketCasts::Api::get_account($acc);

	my $play_ep = sub {
		my ($ep) = @_;
		return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_AUDIO_URL')) unless $ep && $ep->{url};
		my $pos = int($ep->{pos} || 0);
		my $dur = int($ep->{duration} || 0);
		$pos = 0 if $dur > 60 && $pos >= $dur - 10;

		_p('_rememberUrlMeta', $ep->{url}, {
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
			badge        => 'Pocket Casts · ' . ($accInfo->{label} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST')),
			duration     => $dur,
			last_pos     => $pos,
			seek_pending => ($pos > 2 ? 1 : 0),
			chapters     => [],
			image        => $ep->{image},
		};
		whenSongPlays($client, $song, sub {
			_p('_beginPlay', $client);
			_p('_startSession', $client, $sess);
			_p('_seekWhenPlaying', $client, $sess, $pos, 0) if $pos > 2;
		});
		$ok->($ep->{url});
	};

	if ($kind eq 'resume') {
		return Plugins::TrmPocketCasts::Api::resume_episode($acc, sub { $play_ep->($_[0]) }, $fail);
	}
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless $kind eq 'ep' && $epUuid;

	# Fersk posisjon fra podkasten; reserve: episoden slik den sto i lista
	Plugins::TrmPocketCasts::Api::podcast_episodes($acc, $podUuid, sub {
		my $d = shift || {};
		my ($ep) = grep { $_->{uuid} eq $epUuid } @{ $d->{episodes} || [] };
		$play_ep->($ep || $epCache{"$acc:$epUuid"});
	}, sub {
		return $play_ep->($epCache{"$acc:$epUuid"}) if $epCache{"$acc:$epUuid"};
		$fail->($_[0]);
	});
}

sub whenSongPlays {
	my ($client, $song, $code, $tries) = @_;
	$tries ||= 0;
	return unless $client;
	my $ps = eval { $client->playingSong() };
	if (!$song || ($ps && $ps == $song)) {
		return $code->();
	}
	my $inQueue = eval { grep { $_ == $song } @{ $client->controller()->songqueue() || [] } };
	return if $tries > 3 && !$inQueue;
	return if $tries > 21600;
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.5, sub {
		whenSongPlays($client, $song, $code, $tries + 1);
	});
}

package Plugins::TrmPocketCasts::App::Handler;

use strict;
use warnings;
use base qw(Slim::Player::Protocols::HTTPS);

use Slim::Player::ProtocolHandlers;
use Slim::Utils::Log;


sub isRemote { 1 }
sub shouldCacheImage { 1 }

sub scanUrl {
	my ($class, $url, $args) = @_;
	my $cb = Plugins::TrmPocketCasts::App::_whileFetching($args->{client}, $args->{cb});
	Plugins::TrmPocketCasts::App::resolve($args->{client}, $args->{song}, $url, sub {
		my $real = shift;
		my $h = Slim::Player::ProtocolHandlers->handlerForURL($real);
		if ($h && $h ne $class && $h->can('scanUrl')) {
			return $h->scanUrl($real, { %$args, cb => $cb });
		}
		return Slim::Player::Protocols::HTTPS->scanUrl($real, { %$args, cb => $cb });
	}, sub {
		my $err = shift;
		$log->error("TRM-app: Pocket Casts kunne ikke spille $url: $err");
		$cb->(undef, $err);
	});
}

sub currentTrackHandler {
	my ($class, $song, $track) = @_;
	return Slim::Player::ProtocolHandlers->handlerForURL($track->url) || $class;
}

sub getMetadataFor {
	my ($class, $client, $url) = @_;
	my $m = Plugins::TrmPocketCasts::App::metaFor($url) or return {};
	return {
		title  => $m->{title},
		artist => $m->{artist},
		album  => 'Pocket Casts',
		($m->{cover} ? (cover => $m->{cover}, icon => $m->{cover}) : ()),
		type   => 'Pocket Casts',
	};
}

sub getIcon { 'plugins/TrmPocketCasts/html/images/icon.png' }

1;
