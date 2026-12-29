package Plugins::TrmNrkRadio::Api;

# Komplett NRK Radio-klient mot psapi.nrk.no for Lyrion:
# - Alle direktekanaler (inkl. distriktssendinger) + nåværende program/låt-metadata
# - 3-timers HLS tidsskift («Start programmet fra begynnelsen» via EPG + &start=<epoch>)
# - Kategorier (/radio/pages), podkaster, radioserier/hørespill, innslag (indexPoints) og søk

use strict;
use warnings;
use utf8;

use JSON::XS::VersionOneAndTwo;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Web::ImageProxy;
use URI::Escape qw(uri_escape_utf8);

my $log   = logger('plugin.trmnrkradio');
my $prefs = preferences('plugin.trmnrkradio');
my @HDR   = ('Accept-Encoding' => 'identity', 'User-Agent' => 'TRM-Lyrion/2.0');

my %cache;

my @CHANNELS = (
	{ id => 'p1',                   name => 'NRK P1 Riks',                 tag => 'P1'   },
	{ id => 'p1pluss',              name => 'NRK P1+',                     tag => 'P1+'  },
	{ id => 'p2',                   name => 'NRK P2',                      tag => 'P2'   },
	{ id => 'p3',                   name => 'NRK P3',                      tag => 'P3'   },
	{ id => 'alltid_nyheter',       name => 'NRK Alltid Nyheter',          tag => 'NYH'  },
	{ id => 'radio_super',          name => 'NRK Radio Super',             tag => 'SUP'  },
	{ id => 'klassisk',             name => 'NRK Klassisk',                tag => 'KLAS' },
	{ id => 'jazz',                 name => 'NRK Jazz',                    tag => 'JAZZ' },
	{ id => 'mp3',                  name => 'NRK mP3',                     tag => 'mP3'  },
	{ id => 'sport',                name => 'NRK Sport',                   tag => 'SPRT' },
	{ id => 'sapmi',                name => 'NRK Sápmi',                   tag => 'SAPM' },
	{ id => 'p1_buskerud',          name => 'NRK P1 Buskerud',             tag => 'P1'   },
	{ id => 'p1_finnmark',          name => 'NRK P1 Finnmark',             tag => 'P1'   },
	{ id => 'p1_hordaland',         name => 'NRK P1 Hordaland',            tag => 'P1'   },
	{ id => 'p1_innlandet',         name => 'NRK P1 Innlandet',            tag => 'P1'   },
	{ id => 'p1_nordland',          name => 'NRK P1 Nordland',             tag => 'P1'   },
	{ id => 'p1_oslo_akershus',     name => 'NRK P1 Oslo og Akershus',     tag => 'P1'   },
	{ id => 'p1_ostfold',           name => 'NRK P1 Østfold',              tag => 'P1'   },
	{ id => 'p1_rogaland',          name => 'NRK P1 Rogaland',             tag => 'P1'   },
	{ id => 'p1_sorlandet',         name => 'NRK P1 Sørlandet',            tag => 'P1'   },
	{ id => 'p1_troms',             name => 'NRK P1 Troms',                tag => 'P1'   },
	{ id => 'p1_trondelag',         name => 'NRK P1 Trøndelag',            tag => 'P1'   },
	{ id => 'p1_vestfold_telemark', name => 'NRK P1 Vestfold og Telemark', tag => 'P1'   },
);

# Direkte MP3 (Icecast) fra lyd.nrk.no. Touch spiller dette selv uten PlayHLS,
# så lyden starter straks. HLS brukes bare ved tidsskift / «Start fra begynnelsen».
# Navnene er kontrollert mot NRKs API (301 videre til NRKs Icecast-CDN).
my %ICECAST = (
	p1                   => 'nrk_radio_p1_ostlandssendingen',
	p1pluss              => 'nrk_radio_p1pluss',
	p2                   => 'nrk_radio_p2',
	p3                   => 'nrk_radio_p3',
	alltid_nyheter       => 'nrk_radio_alltid_nyheter',
	radio_super          => 'nrk_radio_super',
	klassisk             => 'nrk_radio_klassisk',
	jazz                 => 'nrk_radio_jazz',
	mp3                  => 'nrk_radio_mp3',
	sport                => 'nrk_radio_sport',
	sapmi                => 'nrk_sapmi',
	p1_buskerud          => 'nrk_radio_p1_buskerud',
	p1_finnmark          => 'nrk_radio_p1_finnmark',
	p1_hordaland         => 'nrk_radio_p1_hordaland',
	p1_innlandet         => 'nrk_radio_p1_innlandet',
	p1_nordland          => 'nrk_radio_p1_nordland',
	p1_oslo_akershus     => 'nrk_radio_p1_ostlandssendingen',
	p1_ostfold           => 'nrk_radio_p1_ostfold',
	p1_rogaland          => 'nrk_radio_p1_rogaland',
	p1_sorlandet         => 'nrk_radio_p1_sorlandet',
	p1_troms             => 'nrk_radio_p1_troms',
	p1_trondelag         => 'nrk_radio_p1_trondelag',
	p1_vestfold_telemark => 'nrk_radio_p1_vestfold',
);

# NRKs tidsskiftvindu er 3 timer (10800 s); hold god margin
my $MAX_LAG = 10590;

sub channels_static { return \@CHANNELS }

sub icecast_url {
	my ($chId) = @_;
	my $n = $ICECAST{ $chId || '' } or return undef;
	return "http://lyd.nrk.no/${n}_mp3_h";
}

# The CDN that lyd.nrk.no redirects to uses other names for some channels, for example
# p1_dk13_mp3_h for nrk_radio_p1_buskerud_mp3_h. Read from the redirects on 27 December 2026.
my %CDN_NAME = (
	p1                   => 'p1',
	alltid_nyheter       => 'nyheter',
	radio_super          => 'radio_super',
	sapmi                => 'sapmi',
	p1_finnmark          => 'p1_dk2',
	p1_troms             => 'p1_dk3',
	p1_nordland          => 'p1_dk4',
	p1_trondelag         => 'p1_dk5',
	p1_more_og_romsdal   => 'p1_dk6',
	p1_sogn_og_fjordane  => 'p1_dk7',
	p1_hordaland         => 'p1_dk8',
	p1_rogaland          => 'p1_dk9',
	p1_sorlandet         => 'p1_dk10',
	p1_telemark          => 'p1_dk11',
	p1_vestfold_telemark => 'p1_dk12',
	p1_buskerud          => 'p1_dk13',
	p1_innlandet         => 'p1_dk14',
	p1_ostfold           => 'p1_dk15',
);

# Extra NRK live channels that may be played from external favourites (HLS or Icecast)
my %EXTRA_CHANNELS = (
	p3musikk           => 'NRK P3 Musikk',
	folkemusikk        => 'NRK Folkemusikk',
	p1_more_og_romsdal => 'NRK P1 Møre og Romsdal',
	p1_sogn_og_fjordane => 'NRK P1 Sogn og Fjordane',
	p1_telemark        => 'NRK P1 Telemark',
	p1_vestfold        => 'NRK P1 Vestfold',
);

my %CHANNEL_OF = map { $ICECAST{$_} => $_ } sort { $b cmp $a } keys %ICECAST;
$CHANNEL_OF{ $_->{id} }              = $_->{id} for @CHANNELS;
$CHANNEL_OF{ $_ }                    = $_       for keys %EXTRA_CHANNELS;
$CHANNEL_OF{ "nrk_radio_$_" }      ||= $_       for keys %EXTRA_CHANNELS;
$CHANNEL_OF{ $CDN_NAME{$_} }         = $_       for keys %CDN_NAME;

# NRK split p1_vestfold_telemark into p1_vestfold and p1_telemark in psapi.nrk.no.
sub _api_channel_id {
	my ($chId) = @_;
	return 'p1_vestfold' if ($chId || '') eq 'p1_vestfold_telemark';
	return $chId;
}

# The channel that a live Icecast or HLS address from NRK belongs to, before or after redirect.
# Returns undef for on-demand podcasts and non-NRK streams.
sub channel_for_url {
	my ($url) = @_;
	return undef unless $url;
	my $name;
	if ($url =~ m{^(?:https?|hlsplays?)://[^/]*(?:nrk\.no|contentdelivery\.net|akamaized\.net|telenorcdn\.net)/(?:.*/)?(\w+)_(?:mp3|aac)_[hml]\b}i) {
		$name = lc($1);
	} elsif ($url =~ m{^(?:https?|hlsplays?)://[^/]*(?:nrk\.no|contentdelivery\.net|akamaized\.net|telenorcdn\.net)/(?:.*/)?([a-z0-9_]+)/(?:muxed\.m3u8|sc-[\w-]+/\w+_index\.m3u8)\b}i) {
		$name = lc($1);
	} else {
		return undef;
	}
	return $CHANNEL_OF{$name} || $CHANNEL_OF{"nrk_radio_$name"};
}

sub channel_name {
	my ($chId) = @_;
	my ($ch) = grep { $_->{id} eq $chId } @CHANNELS;
	return ($ch && $ch->{name}) || $EXTRA_CHANNELS{$chId} || uc($chId);
}

sub _trim_cache {
	return if scalar(keys %cache) < 250;
	my $now = time();
	for my $k (keys %cache) {
		delete $cache{$k} if $now - ($cache{$k}{time} || 0) > 600;
	}
	%cache = () if scalar(keys %cache) >= 250;
}

sub _get {
	my ($path, $ttl, $ok, $fail) = @_;
	if ($ttl && $cache{$path} && (time() - $cache{$path}{time} < $ttl)) {
		return $ok->($cache{$path}{data});
	}
	my $url = $path =~ m{^https?://} ? $path : "https://psapi.nrk.no$path";
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $raw = $_[0]->content // '';
			$raw =~ s/^\xef\xbb\xbf//; # fjern ev. UTF-8 BOM
			my $d = eval { from_json($raw) };
			if (!ref($d) || (ref($d) ne 'HASH' && ref($d) ne 'ARRAY')) {
				return $fail->(string('PLUGIN_TRMNRKRADIO_ERR_INVALID_JSON'));
			}
			if ($ttl) {
				_trim_cache();
				$cache{$path} = { time => time(), data => $d };
			}
			$ok->($d);
		},
		sub {
			$log->warn("NRK-kall feilet: $url -> $_[1]");
			$fail->("NRK: $_[1]");
		},
		{ timeout => 14 },
	)->get($url, @HDR);
}

sub _pick_image {
	my ($arr, $min) = @_;
	$min ||= 300;
	$arr = $arr->{webImages} if ref($arr) eq 'HASH';   # EPG: { webImages => [ { imageUrl, pixelWidth } ] }
	return undef unless ref($arr) eq 'ARRAY' && @$arr;
	my ($best) = grep { (($_->{width} || $_->{pixelWidth} || 0) >= $min) && (($_->{width} || $_->{pixelWidth} || 0) <= 600) } @$arr;
	$best ||= $arr->[0];
	my $u = $best->{url} || $best->{uri} || $best->{imageUrl} or return undef;
	return $u;
}

# ISO8601 varighet som PT1H2M3.5S -> sekunder
sub parse_iso_duration {
	my ($iso) = @_;
	return 0 unless $iso && $iso =~ /^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?$/i;
	return int(($1 || 0) * 3600 + ($2 || 0) * 60 + ($3 || 0));
}

# /Date(1796643166000+0100)/ -> epoch sekunder
sub parse_nrk_date {
	my ($s) = @_;
	return undef unless $s && $s =~ m{/Date\((\d+)};
	return int($1 / 1000);
}

sub live_channels_with_now {
	my ($ok) = @_;
	# Hent liveelements for hovedkanalene raskt, men returner alltid hele kanallisten
	my @out = map { { %$_ } } @CHANNELS;
	$ok->(\@out);
}

sub channel_now_playing {
	my ($chId, $ok) = @_;
	my $apiCh = _api_channel_id($chId);
	_get("/channels/$apiCh/liveelements", 20, sub {
		my $arr = shift;
		my ($prog, $song, $img);
		if (ref($arr) eq 'ARRAY') {
			my ($present) = grep { ($_->{relativeTimeType} || '') eq 'Present' } @$arr;
			$present ||= $arr->[-1];
			if ($present) {
				$prog = $present->{programTitle} || '';
				if (($present->{type} || '') eq 'Music') {
					$song = join(' – ', grep { $_ } ($present->{description}, $present->{title}));
				}
				# The cover of a song is never shown, it may not suit a family room
				$img = $present->{imageUrl} unless ($present->{type} || '') eq 'Music';
			}
		}
		$ok->({ program => $prog, song => $song, raw_cover => $img });
	}, sub { $ok->({}) });
}

# The song on the air at a given time: { title, artist, end }. Empty when nobody plays music,
# undef when NRK does not answer. NRK announces a song up to about 20 seconds after it has started,
# so the last one is kept that long. Otherwise the programme would flash by between two songs.
sub song_at {
	my ($chId, $epoch, $ok) = @_;
	my $apiCh = _api_channel_id($chId);
	_get("/channels/$apiCh/liveelements", 10, sub {
		my $arr = shift;
		my ($hit, $start);
		for my $e (ref($arr) eq 'ARRAY' ? @$arr : ()) {
			next unless ref($e) eq 'HASH' && ($e->{type} || '') eq 'Music' && $e->{title};
			my $st = parse_nrk_date($e->{startTime}) or next;
			my $en = $st + (parse_iso_duration($e->{duration}) || 240) + 20;
			next if $st > $epoch || $en <= $epoch || ($start && $st < $start);
			my ($title, $artist) = ($e->{title}, $e->{description} || '');
			# NRK Klassisk has the performer as title and the work as description
			($title, $artist) = ($artist, $title) if $chId eq 'klassisk' && $artist;
			$artist =~ s/ \+ /, /g;
			$start = $st;
			$hit = { title => $title, artist => $artist, end => $en };
		}
		$ok->($hit || {});
	}, sub { $ok->(undef) });
}

# Programtittel og bilde for et gitt tidspunkt (EPG), med liveelements som reserve.
# Brukes i bakgrunnen ETTER at lyden har startet.
sub program_at {
	my ($chId, $epoch, $ok) = @_;
	$epoch ||= time();
	my $apiCh = _api_channel_id($chId);
	_get("/epg/$apiCh", 60, sub {
		my $epg = shift;
		my $entries = (ref($epg) eq 'ARRAY' && $epg->[0]) ? ($epg->[0]{entries} || []) : [];
		# NRK oppgir ofte ingen sluttid. Da varer et program til neste begynner,
		# så vi tar det siste programmet som har startet (før ble lista hoppet over).
		my $treff;
		for my $e (@$entries) {
			my $st = parse_nrk_date($e->{actualStart} || $e->{plannedStart}) or next;
			my $en = parse_nrk_date($e->{actualEnd}   || $e->{plannedEnd});
			next if $st > $epoch;
			next if $en && $en < $epoch;
			$treff = $e if !$treff || $st >= (parse_nrk_date($treff->{actualStart} || $treff->{plannedStart}) || 0);
		}
		if ($treff) {
			my $img = _pick_image($treff->{image}, 600);   # 300 is too coarse for a large screen
			return $ok->({ program => $treff->{title}, raw_cover => $img });
		}
		channel_now_playing($chId, $ok);
	}, sub { channel_now_playing($chId, $ok) });
}

# Direkte: Icecast-MP3 uten API-kall før lyden starter.
# Tidsskift / «Start fra begynnelsen»: HLS-adresse med &start=<epoch>.
sub resolve_live_channel {
	my ($chId, $opts, $ok, $fail) = @_;
	$opts ||= {};

	my $ch_name = channel_name($chId);

	my $want_lag = int($opts->{offset_back} || 0);
	$want_lag = $MAX_LAG if $want_lag > $MAX_LAG;

	my $use_ice = $prefs->get('use_icecast') ? 1 : 0;   # standard på (init)
	if ($use_ice && !$opts->{from_start} && $want_lag <= 5 && (my $ice = icecast_url($chId))) {
		return $ok->({
			url       => $ice,
			channel   => $chId,
			name      => $ch_name,
			program   => $ch_name,
			lag       => 0,
			meta_at   => time(),
		});
	}

	my $apiCh = _api_channel_id($chId);
	_get("/playback/manifest/channel/$apiCh", 120, sub {
		my $man = shift;
		my $hls = eval { $man->{playable}{assets}[0]{url} };
		return $fail->(sprintf(string('PLUGIN_TRMNRKRADIO_ERR_NO_LIVE_AUDIO'), $chId)) unless $hls;

		my $finish_with_epoch = sub {
			my ($start_epoch, $prog_title, $raw_cov) = @_;
			my $final_url = $hls;
			my $lag = 0;
			if ($start_epoch && $start_epoch < time() - 5) {
				# Clamp til NRKs vindu i stedet for å hoppe til direkte
				$start_epoch = time() - $MAX_LAG if $start_epoch < time() - $MAX_LAG;
				$final_url .= ($final_url =~ /\?/ ? '&' : '?') . "start=$start_epoch";
				$lag = time() - $start_epoch;
			}
			$ok->({
				url       => $final_url,
				channel   => $chId,
				name      => $ch_name,
				program   => $prog_title || $ch_name,
				lag       => $lag,
				raw_cover => $raw_cov,
				image     => $raw_cov ? Slim::Web::ImageProxy::proxiedImage($raw_cov) : undef,
				meta_at   => ($start_epoch || time()),
			});
		};

		if ($want_lag > 0) {
			return $finish_with_epoch->(time() - $want_lag, undef, undef);
		}

		if ($opts->{from_start}) {
			# Finn pågående program i EPG
			return _get("/epg/$apiCh", 60, sub {
				my $epg = shift;
				my $now = time();
				my ($best_start, $best_title, $best_img);
				my $entries = (ref($epg) eq 'ARRAY' && $epg->[0]) ? ($epg->[0]{entries} || []) : [];
				for my $e (@$entries) {
					my $st = parse_nrk_date($e->{actualStart} || $e->{plannedStart});
					my $en = parse_nrk_date($e->{actualEnd}   || $e->{plannedEnd});
					if ($st && $en && $st <= $now && $en >= $now) {
						$best_start = $st;
						$best_title = $e->{title};
						$best_img   = _pick_image($e->{image});
						last;
					}
				}
				# Fallback hvis EPG-feltet har et annet format: spol 30 min tilbake eller sjekk liveelements
				if (!$best_start) {
					return _get("/channels/$apiCh/liveelements", 15, sub {
						my $le = shift;
						if (ref($le) eq 'ARRAY' && @$le) {
							my $st = parse_nrk_date($le->[0]{startTime});
							$best_start = $st || ($now - 1800);
							$best_title = $le->[-1]{programTitle};
							$best_img   = $le->[-1]{imageUrl};
						}
						$finish_with_epoch->($best_start || ($now - 1800), $best_title, $best_img);
					}, sub { $finish_with_epoch->($now - 1800, undef, undef) });
				}
				$finish_with_epoch->($best_start, $best_title, $best_img);
			}, sub { $finish_with_epoch->(time() - 1800, undef, undef) });
		}

		# Kanal uten Icecast-navn: start HLS straks, metadata hentes i bakgrunnen
		$finish_with_epoch->(undef, undef, undef);
	}, $fail);
}

# Kategorisider (/radio/pages og /radio/pages/<id>)
sub pages {
	my ($pageId, $ok, $fail) = @_;
	if (!$pageId) {
		return _get('/radio/pages', 600, sub {
			my $d = shift;
			my @out;
			for my $p (@{ $d->{pages} || [] }) {
				my $raw = _pick_image(($p->{imageSquare} || {})->{webImages} || ($p->{image} || {})->{webImages});
				push @out, {
					id    => $p->{id},
					title => $p->{title} || $p->{id},
					image => $raw ? Slim::Web::ImageProxy::proxiedImage($raw) : undef,
				};
			}
			$ok->(\@out);
		}, $fail);
	}

	_get("/radio/pages/" . uri_escape_utf8($pageId), 300, sub {
		my $d = shift;
		my @items;
		my %seen;
		for my $sec (@{ $d->{sections} || [] }) {
			my $inc = $sec->{included} || next;
			my $sec_title = $inc->{title} || '';
			for my $pl (@{ $inc->{plugs} || [] }) {
				my $t = $pl->{type} || '';
				my ($id, $kind, $title, $raw_img);
				if ($t eq 'podcast' && (my $href = ($pl->{_links} || {})->{podcast})) {
					($id)    = $href =~ m{/([^/]+)$};
					$kind    = 'podcast';
					$title   = (($pl->{podcast} || {})->{titles} || {})->{title}
					        || (($pl->{podcast} || {})->{titles} || {})->{subtitle} || $id;
					$raw_img = ($pl->{podcast} || {})->{imageUrl};
				} elsif ($t eq 'series' && (my $shref = ($pl->{_links} || {})->{series})) {
					($id)    = $shref =~ m{/([^/]+)$};
					$kind    = 'series';
					$title   = (($pl->{series} || {})->{titles} || {})->{title}
					        || (($pl->{series} || {})->{titles} || {})->{subtitle} || $id;
					$raw_img = ($pl->{series} || {})->{imageUrl};
				}
				next unless $id && !$seen{"$kind:$id"}++;
				push @items, {
					id      => $id,
					kind    => $kind,
					title   => $title,
					section => $sec_title,
					image   => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
				};
			}
		}
		$ok->(\@items);
	}, $fail);
}

# Episodeliste for både podkast og radioserie (inkl. hørespill med sesonger!)
sub series_episodes {
	my ($kind_or_id, $ok, $fail) = @_;
	my ($is_series, $id) = $kind_or_id =~ /^serie:(.+)$/ ? (1, $1) : (0, $kind_or_id);
	my $path = $is_series ? "/radio/catalog/series/$id" : "/radio/catalog/podcast/$id";

	_get($path, 180, sub {
		my $d = shift;
		my $s = $d->{series} || {};
		my $stitle = ($s->{titles} || {})->{title} || $id;
		my $simg   = _pick_image($s->{squareImage} || $s->{image});

		my $parse_eps = sub {
			my ($earr) = @_;
			my @out;
			for my $e (@{ $earr || [] }) {
				next unless (($e->{availability} || {})->{status} || 'available') eq 'available';
				my $eid = $e->{episodeId} || $e->{prfId} || $e->{id} or next;
				my $eimg = _pick_image($e->{squareImage} || $e->{image}) || $simg;
				push @out, {
					id        => $eid,
					pod       => $is_series ? "serie:$id" : $id,
					title     => ($e->{titles} || {})->{title} || $eid,
					subtitle  => ($e->{titles} || {})->{subtitle} || '',
					duration  => int($e->{durationInSeconds} || parse_iso_duration($e->{duration})),
					date      => $e->{date} || '',
					raw_cover => $eimg,
					image     => $eimg ? Slim::Web::ImageProxy::proxiedImage($eimg) : undef,
				};
				last if @out >= 40;
			}
			$ok->({
				title    => $stitle,
				id       => $is_series ? "serie:$id" : $id,
				image    => $simg ? Slim::Web::ImageProxy::proxiedImage($simg) : undef,
				episodes => \@out,
			});
		};

		my $emb = $d->{_embedded} || {};
		my $direct_eps = $emb->{episodes} || $emb->{instalments};
		if (ref($direct_eps) eq 'ARRAY' && @$direct_eps) {
			return $parse_eps->($direct_eps);
		}
		if (ref($direct_eps) eq 'HASH') {
			my $inner = ($direct_eps->{_embedded} || {})->{episodes} || ($direct_eps->{_embedded} || {})->{instalments};
			return $parse_eps->($inner) if ref($inner) eq 'ARRAY' && @$inner;
		}
		# Podkaster med månedssesonger (f.eks. Dagsnytt 18) støtter direkte /episodes?pageSize=40&sort=desc
		if (!$is_series) {
			return _get("$path/episodes?pageSize=40&sort=desc", 180, sub {
				my $ed = shift;
				my $eeps = (($ed->{_embedded} || {})->{episodes}) || [];
				$eeps = $eeps->{_embedded}{episodes} if ref($eeps) eq 'HASH';
				$parse_eps->($eeps || []);
			}, sub {
				my $seasons = ($d->{_links} || {})->{seasons} || $emb->{seasons} || [];
				if (ref($seasons) eq 'ARRAY' && @$seasons && $seasons->[0]{href}) {
					return _get($seasons->[0]{href}, 180, sub {
						my $sd = shift;
						my $seps = (($sd->{_embedded} || {})->{episodes}) || (($sd->{_embedded} || {})->{instalments});
						$seps = $seps->{_embedded}{episodes} || $seps->{_embedded}{instalments} if ref($seps) eq 'HASH';
						$parse_eps->($seps || []);
					}, $fail);
				}
				$parse_eps->([]);
			});
		}
		# Radioserie med sesonglenker (f.eks. Dickie Dick Dickens)
		my $seasons = ($d->{_links} || {})->{seasons} || $emb->{seasons} || [];
		if (ref($seasons) eq 'ARRAY' && @$seasons) {
			my $shref = $seasons->[0]{href} || (($seasons->[0]{_links} || {})->{self} || {})->{href};
			if ($shref) {
				return _get($shref, 180, sub {
					my $sd = shift;
					my $seps = (($sd->{_embedded} || {})->{episodes}) || (($sd->{_embedded} || {})->{instalments});
					$seps = $seps->{_embedded}{episodes} || $seps->{_embedded}{instalments} if ref($seps) eq 'HASH';
					$parse_eps->($seps || []);
				}, $fail);
			}
		}
		$parse_eps->([]);
	}, sub {
		# Hvis ukjent om det var podkast eller serie: prøv serie automatisk!
		if (!$is_series) {
			return series_episodes("serie:$id", $ok, $fail);
		}
		$fail->($_[0]);
	});
}

# Hent både lydfil (MP3/HLS) OG innslag (indexPoints) til en episode!
sub resolve_episode {
	my ($podOrSerie, $epId, $ok, $fail) = @_;
	if (!$podOrSerie && ($epId || '') =~ /^([^:]+)::(.+)$/) {
		($podOrSerie, $epId) = ($1, $2);
	}
	my ($is_series, $clean_pod) = ($podOrSerie || '') =~ /^serie:(.+)$/ ? (1, $1) : (0, ($podOrSerie || ''));
	my $man_path  = (!$clean_pod || $is_series)
		? "/playback/manifest/program/$epId"
		: "/playback/manifest/podcast/$clean_pod/$epId";
	my $meta_path = (!$clean_pod || $is_series)
		? "/playback/metadata/program/$epId"
		: "/playback/metadata/podcast/$clean_pod/$epId";

	_get($man_path, 300, sub {
		my $man = shift;
		my $u = eval { $man->{playable}{assets}[0]{url} };
		return $fail->(string('PLUGIN_TRMNRKRADIO_ERR_NO_PLAYABLE_AUDIO')) unless $u;

		_get($meta_path, 300, sub {
			my $md = shift;
			my $pre = $md->{preplay} || {};
			my $title = ($pre->{titles} || {})->{title} || $epId;
			my $sub   = ($pre->{titles} || {})->{subtitle} || 'NRK Radio';
			my $dur   = parse_iso_duration($md->{duration});
			my $raw_c = _pick_image(($pre->{poster} || {})->{images});
			my @segs;
			for my $ip (@{ $pre->{indexPoints} || [] }) {
				push @segs, {
					title => $ip->{title} || string('PLUGIN_TRMNRKRADIO_SEGMENT'),
					start => parse_iso_duration($ip->{startPoint}),
				};
			}
			$ok->({
				url       => $u,
				title     => $title,
				subtitle  => $sub,
				duration  => $dur,
				raw_cover => $raw_c,
				image     => $raw_c ? Slim::Web::ImageProxy::proxiedImage($raw_c) : undef,
				segments  => \@segs,
			});
		}, sub {
			$ok->({ url => $u, title => $epId, subtitle => 'NRK Radio', duration => 0, segments => [] });
		});
	}, sub {
		# Fallback til program-manifest hvis podkast-manifest ga 404
		if ($clean_pod && !$is_series) {
			return resolve_episode("serie:$clean_pod", $epId, $ok, $fail);
		}
		$fail->($_[0]);
	});
}

sub search {
	my ($q, $ok, $fail) = @_;
	return $ok->([]) unless defined $q && $q =~ /\S/;
	_get('/radio/search/search?q=' . uri_escape_utf8($q) . '&take=12', 60, sub {
		my $d = shift;
		my @out;
		my $res = $d->{results} || {};
		my @hits;
		if (ref($res) eq 'ARRAY') {
			@hits = @$res;
		} elsif (ref($res) eq 'HASH') {
			for my $bucket (qw(channels podcasts series episodes)) {
				my $b = $res->{$bucket};
				if (ref($b) eq 'HASH' && ref($b->{results}) eq 'ARRAY') {
					push @hits, @{ $b->{results} };
				} elsif (ref($b) eq 'ARRAY') {
					push @hits, @$b;
				}
			}
			push @hits, @{ $res->{hits} } if !@hits && ref($res->{hits}) eq 'ARRAY';
		}
		for my $h (@hits) {
			my $obj  = $h->{hit}  || $h;
			my $type = $obj->{type} || $h->{type} || '';
			my $kind = ($type =~ /podcastEpisode|episode/i) ? 'episode'
			         : ($type =~ /podcast/i)                ? 'podcast'
			         : ($type =~ /series/i)                 ? 'series'
			         : ($type =~ /channel/i)                ? 'channel'
			         : $type;
			my $id = ($kind eq 'episode') ? ($obj->{episodeId} || $obj->{prfId} || $obj->{id} || '')
			       : ($kind eq 'podcast') ? ($obj->{podcastId} || $obj->{seriesId} || $obj->{id} || '')
			       : ($kind eq 'series')  ? ($obj->{seriesId}  || $obj->{podcastId} || $obj->{id} || '')
			       : ($kind eq 'channel') ? ($obj->{channelId} || $obj->{id} || '')
			       : ($obj->{seriesId} || $obj->{podcastId} || $obj->{episodeId} || $obj->{id} || '');
			my $t = ref($obj->{titles}) eq 'HASH' ? ($obj->{titles}{title} || '') : ($obj->{title} || '');
			next unless $id && $t;
			my $raw_img = $obj->{imageUrl}
			           || _pick_image($obj->{images_1_1} || $obj->{squareImage} || $obj->{images} || $obj->{image});
			my $sub = (ref($obj->{titles}) eq 'HASH' ? $obj->{titles}{subtitle} : undef)
			       || $obj->{seriesTitle}
			       || $obj->{subtitle}
			       || ($kind eq 'series' ? string('PLUGIN_TRMNRKRADIO_RADIO_SERIES') : $kind eq 'podcast' ? string('PLUGIN_TRMNRKRADIO_PODCAST') : $kind);
			push @out, {
				id       => ($kind eq 'episode' && $obj->{seriesId} ? "$obj->{seriesId}::$id" : $id),
				kind     => $kind,
				title    => $t,
				subtitle => $sub,
				image    => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
			};
		}
		$ok->(\@out);
	}, $fail);
}

1;
