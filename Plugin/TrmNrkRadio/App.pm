package Plugins::TrmNrkRadio::App;

# TRM NRK Radio som vanlig Lyrion-app under «Mine tjenester» (TRM 2.2).
# Direktekanaler, favoritter, kategorier med serier og podkaster, og søk, synlig i Orange
# Squeeze, Material Skin, web-grensesnittet og vanlige Squeezebox-er.
# Kanaler og episoder er spor med egen adresse (trmnrk://live/kanal, trmnrk://ep/podkast/id).
# Når et slikt spor skal spilles, slår protokollen opp lydadressen og avspillingen går
# deretter akkurat som fra Touch-appen (samme økt og samme programinfo).

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::OPMLBased);

use Time::HiRes ();
use URI::Escape qw(uri_escape_utf8 uri_unescape);
use Slim::Control::Request;
use Slim::Player::ProtocolHandlers;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;

use Plugins::TrmNrkRadio::Api;

my $log   = logger('plugin.trmnrkradio');
my $prefs = preferences('plugin.trmnrkradio');
my $P     = 'Plugins::TrmNrkRadio::Plugin';
my $SCHEME = 'trmnrk';

my %itemMeta;   # trmnrk://-adresse => { title, artist, cover }

sub getDisplayName { 'PLUGIN_TRMNRKRADIO_APP' }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub _pluginDataFor {
	my ($class, $key) = @_;
	return 'plugins/TrmNrkRadio/html/images/icon.png' if $key eq 'icon';   # plugin-siden har eget ikon
	return $P->_pluginDataFor($key);
}

sub init {
	my ($class) = @_;
	# Protokollklassen ligger i denne fila; si fra til Perl så Lyrion ikke leter etter en egen fil
	$INC{'Plugins/TrmNrkRadio/App/Handler.pm'} ||= __FILE__;
	Slim::Player::ProtocolHandlers->registerHandler($SCHEME, 'Plugins::TrmNrkRadio::App::Handler');
	Slim::Control::Request::subscribe(\&_onPlayPause, [['play', 'pause', 'mode']]);
	$class->initPlugin(
		feed   => \&handleFeed,
		tag    => 'trmnrkradio',
		menu   => 'apps',
		is_app => 1,
		weight => 29,
	);
}

# ---- Felles oppslag ---------------------------------------------------------------------

sub _p {
	my ($name, @args) = @_;
	my $f = $P->can($name) or do { $log->warn("TRM-app: $P\::$name finnes ikke"); return; };
	return $f->(@args);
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

sub condition {
	my ($class, $client) = @_;
	my $r = rights($client);
	return 0 if exists $r->{app_nrkradio} && !$r->{app_nrkradio};
	return 1;
}

sub _url {
	my (@parts) = @_;
	return "$SCHEME://" . join('/', map { uri_escape_utf8($_ // '') } @parts);
}

sub parseUrl {
	my ($url) = @_;
	my ($rest) = ($url || '') =~ m{^$SCHEME://(.+)$} or return;
	return map { uri_unescape($_) } split m{/}, $rest, -1;
}

sub metaFor { return $itemMeta{ $_[0] || '' } }

sub _remember {
	my ($url, $meta) = @_;
	%itemMeta = () if scalar(keys %itemMeta) > 2000;
	$itemMeta{$url} = $meta;
}

sub _fmtTime {
	my ($s, $client) = @_;
	$s = int($s || 0);
	return _tr($client, 'PLUGIN_TRMNRKRADIO_FMT_HOURS_MIN', int($s / 3600), int(($s % 3600) / 60)) if $s >= 3600;
	return _tr($client, 'PLUGIN_TRMNRKRADIO_FMT_MIN', int($s / 60));
}

sub _errItems {
	my ($err, $client) = @_;
	return { items => [ { name => 'NRK: ' . ($err || _tr($client, 'PLUGIN_TRMNRKRADIO_UNKNOWN_ERROR')), type => 'text' } ] };
}

sub _liveItem {
	my ($chId, $name, $client) = @_;
	my $url = _url('live', $chId);
	_remember($url, { title => $name, artist => _tr($client, 'PLUGIN_TRMNRKRADIO_ALBUM_LIVE') });
	return {
		name      => $name,
		type      => 'audio',
		url       => $url,
		play      => $url,
		on_select => 'play',
	};
}

sub _epItem {
	my ($pod, $e, $client) = @_;
	my $url = _url('ep', $e->{pod} || $pod || '', $e->{id});
	_remember($url, { title => $e->{title}, artist => $e->{subtitle} || 'NRK Radio', cover => $e->{image} });
	my @l2 = grep { $_ } ($e->{date}, ($e->{duration} ? _fmtTime($e->{duration}, $client) : undef));
	return {
		name      => $e->{title},
		line1     => $e->{title},
		line2     => join(' · ', @l2) || ($e->{subtitle} // ''),
		type      => 'audio',
		url       => $url,
		play      => $url,
		on_select => 'play',
		image     => $e->{image},
		duration  => $e->{duration},
	};
}

# Podkast eller serie som mappe med episoder. $ref = podkast-id eller «serie:id».
sub _seriesItem {
	my ($ref, $title, $image, $line2) = @_;
	return {
		name  => $title,
		line1 => $title,
		line2 => $line2 // '',
		type  => 'link',
		image => $image,
		url   => sub {
			my ($client, $cb) = @_;
			Plugins::TrmNrkRadio::Api::series_episodes($ref, sub {
				my $d = shift || {};
				my @eps = @{ $d->{episodes} || [] };
				return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMNRKRADIO_NO_EPISODES'), type => 'text' } ] }) unless @eps;
				$cb->({ items => [ map { _epItem($ref, $_, $client) } @eps ] });
			}, sub { $cb->(_errItems($_[0], $client)) });
		},
	};
}

sub _liveFeed {
	my ($client, $cb) = @_;
	my $chs = Plugins::TrmNrkRadio::Api::channels_static() || [];
	$cb->({ items => [ map { _liveItem($_->{id}, $_->{name}, $client) } @$chs ] });
}

sub _favsFeed {
	my ($client, $cb) = @_;
	my @items;
	for my $f (@{ $prefs->get('favorites') || [] }) {
		next unless ref($f) eq 'HASH' && $f->{ref};
		if ($f->{kind} eq 'nrk_live') {
			push @items, _liveItem($f->{ref}, $f->{name} || $f->{ref}, $client);
		} elsif ($f->{kind} eq 'nrk_pod') {
			push @items, _seriesItem($f->{ref}, $f->{name} || $f->{ref}, undef,
				$f->{ref} =~ /^serie:/ ? _tr($client, 'PLUGIN_TRMNRKRADIO_RADIO_SERIES') : _tr($client, 'PLUGIN_TRMNRKRADIO_PODCAST'));
		}
	}
	return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMNRKRADIO_NO_FAVS'), type => 'text' } ] }) unless @items;
	$cb->({ items => \@items });
}

sub _pageItems {
	my ($list, $client) = @_;
	return [ map {
		my $it = $_;
		_seriesItem(($it->{kind} eq 'series' ? "serie:$it->{id}" : $it->{id}), $it->{title}, $it->{image},
			$it->{section} || ($it->{kind} eq 'series' ? _tr($client, 'PLUGIN_TRMNRKRADIO_RADIO_SERIES') : _tr($client, 'PLUGIN_TRMNRKRADIO_PODCAST')))
	} grep { $_->{kind} && ($_->{kind} eq 'series' || $_->{kind} eq 'podcast') } @$list ];
}

sub _pagesFeed {
	my ($client, $cb) = @_;
	Plugins::TrmNrkRadio::Api::pages('', sub {
		my $list = shift || [];
		$cb->({ items => [ map {
			my $pg = $_;
			{
				name  => $pg->{title},
				type  => 'link',
				image => $pg->{image},
				url   => sub {
					my ($client, $cb2) = @_;
					Plugins::TrmNrkRadio::Api::pages($pg->{id}, sub {
						my $items = _pageItems(shift || [], $client);
						return $cb2->({ items => [ { name => _tr($client, 'PLUGIN_TRMNRKRADIO_EMPTY_PAGE'), type => 'text' } ] }) unless @$items;
						$cb2->({ items => $items });
					}, sub { $cb2->(_errItems($_[0], $client)) });
				},
			}
		} @$list ] });
	}, sub { $cb->(_errItems($_[0], $client)) });
}

sub _searchFeed {
	my ($client, $cb, $args) = @_;
	my $q = $args->{search} // '';
	Plugins::TrmNrkRadio::Api::search($q, sub {
		my $hits = shift || [];
		my @items;
		for my $h (@$hits) {
			if ($h->{kind} eq 'channel') {
				push @items, _liveItem($h->{id}, $h->{title}, $client);
			} elsif ($h->{kind} eq 'series' || $h->{kind} eq 'podcast') {
				push @items, _seriesItem(($h->{kind} eq 'series' ? "serie:$h->{id}" : $h->{id}),
					$h->{title}, $h->{image}, $h->{subtitle});
			} elsif ($h->{kind} eq 'episode') {
				# id er «serie::episode» når serien er kjent; Api-et deler den selv
				push @items, _epItem('', { id => $h->{id}, title => $h->{title}, subtitle => $h->{subtitle}, image => $h->{image} }, $client);
			}
		}
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMNRKRADIO_NO_SEARCH_HITS', $q), type => 'text' } ] }) unless @items;
		$cb->({ items => \@items });
	}, sub { $cb->(_errItems($_[0], $client)) });
}

sub handleFeed {
	my ($client, $cb, $args) = @_;
	$cb->({ items => [
		{ name => _tr($client, 'PLUGIN_TRMNRKRADIO_MENU_LIVE'),       type => 'link',   url => \&_liveFeed },
		{ name => _tr($client, 'PLUGIN_TRMNRKRADIO_MENU_FAVS'),       type => 'link',   url => \&_favsFeed },
		{ name => _tr($client, 'PLUGIN_TRMNRKRADIO_MENU_CATEGORIES'), type => 'link',   url => \&_pagesFeed },
		{ name => _tr($client, 'PLUGIN_TRMNRKRADIO_MENU_SEARCH'),     type => 'search', url => \&_searchFeed },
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
	my ($kind, @rest) = parseUrl($url);
	$kind //= '';

	if ($kind eq 'live') {
		my $chId = $rest[0] or return $fail->(_tr($client, 'PLUGIN_TRMNRKRADIO_MISSING_CHANNEL'));
		return Plugins::TrmNrkRadio::Api::resolve_live_channel($chId, {}, sub {
			my $d = shift;
			my $initCover = $d->{raw_cover} || 'plugins/TrmNrkRadio/html/images/icon.png';
			_p('_rememberUrlMeta', $d->{url}, {
				title  => $d->{program} || $d->{name},
				artist => $d->{name},
				album  => _tr($client, 'PLUGIN_TRMNRKRADIO_ALBUM_LIVE'),
				cover  => $initCover,
				icon   => $initCover,
			});
			my $sess = {
				source     => 'nrk_live',
				started_at => time(),
				is_live    => 1,
				channel    => $chId,
				lag        => $d->{lag} || 0,
				url        => $d->{url},
				title      => $d->{name},
				subtitle   => $d->{program} || _tr($client, 'PLUGIN_TRMNRKRADIO_LIVE_BROADCAST'),
				badge      => ($d->{lag} ? _tr($client, 'PLUGIN_TRMNRKRADIO_BADGE_TIMESHIFT') : _tr($client, 'PLUGIN_TRMNRKRADIO_BADGE_LIVE')),
				duration   => 0,
				chapters   => [],
				image      => $d->{image},
			};
			whenSongPlays($client, $song, sub {
				_p('_beginPlay', $client);
				_p('_startSession', $client, $sess);
				# Programme, song and picture, kept up to date (as from the Touch app)
				_p('_oppdaterProgram', $client, $sess, $chId, $d->{url}, time() - $d->{meta_at}) if $d->{meta_at};
			});
			$ok->($d->{url});
		}, $fail);
	}

	if ($kind eq 'ep') {
		my ($pod, $epId) = @rest;
		return $fail->(_tr($client, 'PLUGIN_TRMNRKRADIO_MISSING_EPISODE')) unless $epId;
		return Plugins::TrmNrkRadio::Api::resolve_episode($pod || '', $epId, sub {
			my $d = shift;
			_p('_rememberUrlMeta', $d->{url}, {
				title    => $d->{title},
				artist   => $d->{subtitle} || 'NRK Radio',
				album    => 'NRK Radio',
				duration => $d->{duration},
				($d->{raw_cover} ? (cover => $d->{raw_cover}, icon => $d->{raw_cover}) : ()),
			});
			my $sess = {
				source     => 'nrk_prog',
				started_at => time(),
				url        => $d->{url},
				title      => $d->{title},
				subtitle   => $d->{subtitle} || 'NRK Radio',
				badge      => 'NRK Radio',
				duration   => $d->{duration} || 0,
				chapters   => $d->{segments} || [],
				image      => $d->{image},
			};
			whenSongPlays($client, $song, sub {
				_p('_beginPlay', $client);
				_p('_startSession', $client, $sess);
			});
			$ok->($d->{url});
		}, $fail);
	}

	$fail->(_tr($client, 'PLUGIN_TRMNRKRADIO_INVALID_ADDRESS'));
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
	return if $tries > 15 && !$inQueue;
	return if $tries > 108000;
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.1, sub {
		whenSongPlays($client, $song, $code, $tries + 1);
	});
}

package Plugins::TrmNrkRadio::App::Handler;

use strict;
use warnings;
use base qw(Slim::Player::Protocols::HTTPS);

use Slim::Player::ProtocolHandlers;
use Slim::Utils::Log;


sub isRemote { 1 }
sub shouldCacheImage { 1 }

sub scanUrl {
	my ($class, $url, $args) = @_;
	my $cb = Plugins::TrmNrkRadio::App::_whileFetching($args->{client}, $args->{cb});
	Plugins::TrmNrkRadio::App::resolve($args->{client}, $args->{song}, $url, sub {
		my $real = shift;
		my $h = Slim::Player::ProtocolHandlers->handlerForURL($real);
		if ($h && $h ne $class && $h->can('scanUrl')) {
			return $h->scanUrl($real, { %$args, cb => $cb });
		}
		return Slim::Player::Protocols::HTTPS->scanUrl($real, { %$args, cb => $cb });
	}, sub {
		my $err = shift;
		$log->error("TRM-app: NRK kunne ikke spille $url: $err");
		$cb->(undef, $err);
	});
}

sub currentTrackHandler {
	my ($class, $song, $track) = @_;
	return Slim::Player::ProtocolHandlers->handlerForURL($track->url) || $class;
}

sub getMetadataFor {
	my ($class, $client, $url) = @_;
	my $m = Plugins::TrmNrkRadio::App::metaFor($url) or return {};
	return {
		title  => $m->{title},
		artist => $m->{artist},
		album  => 'NRK Radio',
		($m->{cover} ? (cover => $m->{cover}, icon => $m->{cover}) : ()),
		type   => 'NRK Radio',
	};
}

sub getIcon { 'plugins/TrmNrkRadio/html/images/icon.png' }

1;
