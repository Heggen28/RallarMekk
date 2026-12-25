package Plugins::TrmPocketCasts::Api;

# Pocket Casts-klient for Lyrion (støtter flere kontoer, Påbegynt / Up Next /
# Nye episoder / Abonnementer, gzippet episodeliste per podkast og toveis synk).

use strict;
use warnings;

use File::Temp qw(tempfile);
use JSON::XS::VersionOneAndTwo;
use Time::Local qw(timegm);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Web::ImageProxy;

my $log   = logger('plugin.trmpocketcasts');
my $prefs = preferences('plugin.trmpocketcasts');
my $UA    = 'TRM-PocketCasts/2.0';

my $POD_CACHE_MAX = 10;
my $POD_CACHE_TTL = 300;
my $DISCOVER_TTL  = 600;
my $DEFAULT_FOLDER_UUID = '973df93c-e4dc-41fb-879e-0c7b532ebb70';

sub _tr {
	my ($tok, @args) = @_;
	my $s = string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my %listCache;            # "$accId:$tab" => { time => epoch, items => [...] }
my %podCache;             # "$accId:$podUuid" => { time => epoch, accessed => seq, meta => {...}, episodes => [...] }
my $podCacheSeq = 0;

my $discoverContentCache; # { time => epoch, data => {...} }
my $discoverCatsCache;    # { time => epoch, data => [...] }
my %discoverSources;      # $sourceId => { url => ..., title => ..., region => ..., authenticated => 0|1, is_category => 0|1 }

sub accounts {
	my $a = $prefs->get('accounts_pocketcasts');
	return ref($a) eq 'HASH' ? $a : {};
}

sub get_account {
	my ($accId) = @_;
	my $all = accounts();
	# Pocket Casts er personlig: bare kontoen profilen peker på, aldri en annens.
	# Andre som vil bruke Pocket Casts, logger inn med egen bruker i kontrollpanelet.
	return $all->{$accId} if $accId && $all->{$accId};
	$log->warn("TRM: Pocket Casts-kontoen '$accId' finnes ikke") if $accId;
	return undef;
}

sub save_account {
	my ($accId, $info) = @_;
	my $all = { %{ accounts() } };
	$all->{$accId} = { %{ $all->{$accId} || {} }, %$info, id => $accId, updated => time() };
	$prefs->set('accounts_pocketcasts', $all);
}

sub clear_account_cache {
	my ($accId) = @_;
	return unless defined $accId && length $accId;
	delete $listCache{$_} for grep { /^\Q$accId\E:/ } keys %listCache;
	delete $podCache{$_}  for grep { /^\Q$accId\E:/ } keys %podCache;
}

sub _is_valid_uuid {
	my ($u) = @_;
	return (defined $u && $u =~ /^[0-9a-f-]+$/i) ? 1 : 0;
}

sub _is_valid_audio_url {
	my ($u) = @_;
	return (defined $u && $u =~ m{^https?://\S+}i) ? 1 : 0;
}

sub _is_allowed_discover_url {
	my ($url) = @_;
	return 0 unless defined $url && length $url;
	return 0 if $url =~ /[\s\x00-\x1f]/ || $url =~ /\.\./;
	return ($url =~ m{^https://(?:lists\.pocketcasts\.com/|static\.pocketcasts\.com/|api\.pocketcasts\.com/recommendations/)}i) ? 1 : 0;
}

sub _strip_html {
	my ($html) = @_;
	return '' unless defined $html && length $html;
	my $s = $html;
	$s =~ s{<(script|style)\b[^>]*>.*?</\1>}{ }gis;
	$s =~ s{<br\s*/?>}{\n}gi;
	$s =~ s{</(?:p|div|li|h[1-6])>}{\n}gi;
	$s =~ s{<[^>]+>}{}g;
	$s =~ s/&nbsp;/ /gi;
	$s =~ s/&amp;/&/gi;
	$s =~ s/&lt;/</gi;
	$s =~ s/&gt;/>/gi;
	$s =~ s/&quot;/"/gi;
	$s =~ s/(?:&#39;|&apos;)/'/gi;
	$s =~ s/&#(\d+);/chr($1)/ge;
	$s =~ s/&#x([0-9a-f]+);/chr(hex($1))/gei;
	$s =~ s/\r\n?/\n/g;
	$s =~ s/[ \t]+/ /g;
	$s =~ s/\n[ \t]+/\n/g;
	$s =~ s/\n{3,}/\n\n/g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _refresh_token_if_possible {
	my ($accId, $cb) = @_;
	my $acc = get_account($accId);
	my $rt = ($acc && $acc->{refresh_token}) || '';
	return $cb->(0) unless length $rt;
	my $body = to_json({
		grantType    => 'refresh_token',
		refreshToken => $rt,
		scope        => 'webplayer',
	});
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = eval { from_json($_[0]->content) };
			$d = {} unless ref($d) eq 'HASH';
			my $tok = $d->{accessToken} || $d->{token} || '';
			if ($tok) {
				save_account($accId, {
					token         => $tok,
					refresh_token => $d->{refreshToken} || $d->{refresh_token} || $rt,
				});
				return $cb->(1);
			}
			$cb->(0);
		},
		sub { $cb->(0) },
		{ timeout => 12 },
	)->post(
		'https://api.pocketcasts.com/user/token',
		'Accept-Encoding' => 'identity',
		'Content-Type'    => 'application/json',
		'User-Agent'      => $UA,
		$body,
	);
}

# Authenticated HTTP helper with single 401 token refresh retry.
sub _auth_request {
	my ($accId, $method, $url, $extraHeaders, $body, $timeout, $ok, $fail, $retried) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid = $acc->{id} || $accId || 'default';

	my @headers = (
		'Authorization'   => "Bearer $acc->{token}",
		'Accept-Encoding' => 'identity',
		'User-Agent'      => $UA,
	);
	if (ref($extraHeaders) eq 'ARRAY') {
		push @headers, @$extraHeaders;
	}

	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub { $ok->($_[0], $acc) },
		sub {
			my $err = $_[1] // '';
			if (!$retried && $err =~ /\b401\b/) {
				return _refresh_token_if_possible($aid, sub {
					return _auth_request($accId, $method, $url, $extraHeaders, $body, $timeout, $ok, $fail, 1) if $_[0];
					$fail->($err);
				});
			}
			$fail->($err);
		},
		{ timeout => ($timeout || 14) },
	);

	if (uc($method) eq 'GET') {
		$http->get($url, @headers);
	} else {
		$http->post($url, @headers, defined $body ? $body : '');
	}
}

sub _pod_jpg {
	my ($podUuid) = @_;
	return undef unless _is_valid_uuid($podUuid);
	return "https://static.pocketcasts.com/discover/images/200/$podUuid.jpg";
}

sub _proxied_jpg {
	my ($podUuid) = @_;
	my $u = _pod_jpg($podUuid) or return undef;
	return Slim::Web::ImageProxy::proxiedImage($u);
}

sub login {
	my ($accId, $label, $email, $password, $ok, $fail) = @_;
	my $body = to_json({
		email    => $email,
		password => $password,
		scope    => 'webplayer',
	});

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = eval { from_json($_[0]->content) };
			$d = {} unless ref($d) eq 'HASH';
			if (!$d->{token}) {
				return $fail->($d->{message} || _tr('PLUGIN_TRMPOCKETCASTS_ERR_LOGIN_FAILED'));
			}
			save_account($accId, {
				label         => $label || $accId,
				email         => $email,
				token         => $d->{token},
				refresh_token => $d->{refreshToken} || $d->{refresh_token} || '',
				uuid          => $d->{uuid} || '',
			});
			$ok->(get_account($accId));
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
		{ timeout => 14 },
	)->post(
		'https://api.pocketcasts.com/user/login',
		'Accept-Encoding' => 'identity',
		'Content-Type'    => 'application/json',
		'User-Agent'      => $UA,
		$body,
	);
}

sub _parse_episode {
	my ($e, $podTitleFallback, $podUuidFallback) = @_;
	return undef unless ref($e) eq 'HASH' && ($e->{uuid} || '');
	my $puuid = $e->{podcastUuid} || $e->{podcast_uuid} || $e->{podcast} || $podUuidFallback || '';
	my $raw_img = _pod_jpg($puuid);
	my $season = (defined $e->{season} && $e->{season} =~ /^\d+$/) ? int($e->{season}) : 0;
	my $numVal = defined $e->{number} ? $e->{number} : $e->{episode_number};
	my $number = (defined $numVal && $numVal =~ /^\d+$/) ? int($numVal) : 0;
	return {
		uuid          => $e->{uuid},
		podcast_uuid  => $puuid,
		podcast_title => $e->{podcastTitle} || $e->{podcast_title} || $podTitleFallback || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
		title         => $e->{title} || 'Episode',
		url           => $e->{url} || '',
		duration      => int($e->{duration} || 0),
		pos           => int($e->{playedUpTo} // $e->{played_up_to} // 0),
		status        => int($e->{playingStatus} // $e->{playing_status} // 0),
		published     => $e->{published} || $e->{published_date} || '',
		season        => $season,
		number        => $number,
		episode_type  => $e->{type} || $e->{episode_type} || 'full',
		starred       => ($e->{starred} ? 1 : 0),
		archived      => (($e->{isDeleted} || $e->{archived}) ? 1 : 0),
		raw_cover     => $raw_img,
		image         => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
	};
}

sub _parse_podcast_summary {
	my ($p, $subsSet) = @_;
	return undef unless ref($p) eq 'HASH' && _is_valid_uuid($p->{uuid});
	my $uuid    = $p->{uuid};
	my $raw_img = _pod_jpg($uuid);
	my $desc    = $p->{description};
	if (!defined $desc || !length $desc) {
		$desc = _strip_html($p->{description_html} || '');
	}
	return {
		uuid        => $uuid,
		title       => $p->{title}  || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
		author      => $p->{author} || '',
		description => $desc || '',
		raw_cover   => $raw_img,
		image       => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
		subscribed  => ($subsSet && $subsSet->{$uuid}) ? 1 : 0,
	};
}

sub _get_subs_set {
	my ($accId, $cb) = @_;
	return $cb->({}) unless defined $accId && length $accId && get_account($accId);
	fetch_tab($accId, 'subs', 0, sub {
		my ($items) = @_;
		my %set = map { $_->{uuid} => 1 } grep { ref($_) eq 'HASH' && $_->{uuid} } @{ $items || [] };
		$cb->(\%set);
	}, sub {
		$cb->({});
	});
}

sub fetch_tab {
	my ($accId, $tab, $force, $ok, $fail, $retried) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid = $acc->{id} || $accId || 'default';
	$tab ||= 'in_progress';

	my $ckey = "$aid:$tab";
	if (!$force && $listCache{$ckey} && (time() - $listCache{$ckey}{time} < 45)) {
		return $ok->($listCache{$ckey}{items}, $acc);
	}

	my ($path, $payload);
	if ($tab eq 'up_next') {
		$path    = '/up_next/list';
		$payload = { version => 2, model => 'webplayer', serverModified => 0, showPlayStatus => JSON::XS::true };
	} elsif ($tab eq 'new_releases') {
		$path    = '/user/new_releases';
		$payload = {};
	} elsif ($tab eq 'subs') {
		$path    = '/user/podcast/list';
		$payload = { v => 1 };
	} else {
		$path    = '/user/in_progress';
		$payload = {};
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = eval { from_json($_[0]->content) };
			$d = {} unless ref($d) eq 'HASH';
			my @items;
			if ($tab eq 'subs') {
				for my $p (@{ $d->{podcasts} || [] }) {
					next unless ref($p) eq 'HASH' && $p->{uuid};
					my $raw_img = _pod_jpg($p->{uuid});
					push @items, {
						uuid      => $p->{uuid},
						title     => $p->{title}  || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
						author    => $p->{author} || '',
						raw_cover => $raw_img,
						image     => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
					};
				}
			} else {
				my %syncMap;
				for my $s (@{ $d->{episodeSync} || [] }) {
					$syncMap{ $s->{uuid} } = $s if ref($s) eq 'HASH' && $s->{uuid};
				}
				for my $e (@{ $d->{episodes} || [] }) {
					my $ep = _parse_episode($e);
					next unless $ep && $ep->{url};
					if (my $sy = $syncMap{ $ep->{uuid} }) {
						$ep->{pos}    = int($sy->{playedUpTo}    || $ep->{pos});
						$ep->{status} = int($sy->{playingStatus} || $ep->{status});
					}
					push @items, $ep;
				}
			}
			$listCache{$ckey} = { time => time(), items => \@items };
			$ok->(\@items, $acc);
		},
		sub {
			my $err = $_[1] // '';
			if (!$retried && $err =~ /\b401\b/) {
				return _refresh_token_if_possible($aid, sub {
					return fetch_tab($accId, $tab, 1, $ok, $fail, 1) if $_[0];
					$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $err));
				});
			}
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $err));
		},
		{ timeout => 14 },
	)->post(
		"https://api.pocketcasts.com$path",
		'Authorization'   => "Bearer $acc->{token}",
		'Accept-Encoding' => 'identity',
		'Content-Type'    => 'application/json',
		'User-Agent'      => $UA,
		to_json($payload),
	);
}

# Smart «Neste episode» for Fortsett-flisa: Up Next først, ellers Påbegynt, ellers Nye utgivelser
# Episoder med status 3 (ferdig spilt) hoppes over.
sub _unplayed { return [ grep { int($_->{status} || 0) != 3 } @{ $_[0] || [] } ] }

sub resume_episode {
	my ($accId, $ok, $fail) = @_;
	fetch_tab($accId, 'up_next', 0, sub {
		my ($un, $acc) = @_;
		$un = _unplayed($un);
		return $ok->($un->[0], $acc) if @$un;
		fetch_tab($accId, 'in_progress', 0, sub {
			my ($ip) = @_;
			$ip = _unplayed($ip);
			return $ok->($ip->[0], $acc) if @$ip;
			fetch_tab($accId, 'new_releases', 0, sub {
				my ($nr) = @_;
				$nr = _unplayed($nr);
				return @$nr ? $ok->($nr->[0], $acc) : $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_EPISODES_FOUND'));
			}, $fail);
		}, $fail);
	}, $fail);
}

sub _gunzip_mem {
	my ($gz) = @_;
	my $out;
	eval {
		require Compress::Raw::Zlib;
		my ($i, $st) = Compress::Raw::Zlib::Inflate->new(-WindowBits => Compress::Raw::Zlib::WANT_GZIP());
		die "inflate init\n" unless $i;
		my $in = $gz;
		$st = $i->inflate($in, $out);
		die "inflate $st\n" unless $st == Compress::Raw::Zlib::Z_STREAM_END() || $st == Compress::Raw::Zlib::Z_OK();
		1;
	} or do {
		$log->info("TRM: gzip i minnet feilet ($@), bruker /bin/gzip");
		return undef;
	};
	return $out;
}

# Decompress gzip payloads without Compress::Zlib (Pi Zlib trap).
sub _gunzip_payload {
	my ($raw) = @_;
	return $raw unless defined $raw && length($raw) >= 2 && substr($raw, 0, 2) eq "\x1f\x8b";
	my $out = _gunzip_mem($raw);
	if (!defined $out) {
		my ($tfh, $tmp) = eval {
			tempfile('trm-pc-uz-XXXXXX', DIR => '/tmp', SUFFIX => '.gz', UNLINK => 0);
		};
		if ($tfh && $tmp) {
			binmode($tfh);
			print $tfh $raw;
			close($tfh);
			if (open(my $gz, '-|', '/bin/gzip', '-dc', $tmp)) {
				local $/;
				$out = <$gz>;
				close($gz);
			}
			unlink($tmp);
		}
	}
	return defined $out ? $out : $raw;
}

sub _decode_json_response {
	my ($raw) = @_;
	my $plain = _gunzip_payload($raw);
	return undef unless defined $plain && length $plain;
	return eval { from_json($plain) };
}

sub _pod_cache_put {
	my ($key, $meta, $episodes) = @_;
	my $now = time();
	# Evict expired entries first.
	for my $k (keys %podCache) {
		delete $podCache{$k} if ($now - ($podCache{$k}{time} || 0)) >= $POD_CACHE_TTL;
	}
	$podCache{$key} = {
		time     => $now,
		accessed => ++$podCacheSeq,
		meta     => $meta,
		episodes => $episodes,
	};
	# Enforce bounded LRU capacity.
	while (scalar(keys %podCache) > $POD_CACHE_MAX) {
		my ($oldestKey) = sort { ($podCache{$a}{accessed} || 0) <=> ($podCache{$b}{accessed} || 0) } keys %podCache;
		delete $podCache{$oldestKey} if defined $oldestKey;
	}
}

sub _pod_cache_get {
	my ($key) = @_;
	my $entry = $podCache{$key} or return undef;
	if ((time() - ($entry->{time} || 0)) >= $POD_CACHE_TTL) {
		delete $podCache{$key};
		return undef;
	}
	$entry->{accessed} = ++$podCacheSeq;
	return $entry;
}

# Fetch per-podcast user sync state (playedUpTo, playingStatus, starred, isDeleted).
sub _fetch_user_podcast_sync {
	my ($accId, $podUuid, $cb) = @_;
	return $cb->({}) unless defined $accId && length $accId && get_account($accId);
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/podcast/episodes',
		[ 'Content-Type' => 'application/json' ],
		to_json({ uuid => $podUuid }),
		12,
		sub {
			my $d = _decode_json_response($_[0]->content);
			my %syncMap;
			if (ref($d) eq 'HASH' && ref($d->{episodes}) eq 'ARRAY') {
				for my $s (@{ $d->{episodes} }) {
					$syncMap{ $s->{uuid} } = $s if ref($s) eq 'HASH' && $s->{uuid};
				}
			}
			$cb->(\%syncMap);
		},
		sub { $cb->({}) },
	);
}

sub _apply_episode_sync {
	my ($ep, $sy) = @_;
	return unless ref($ep) eq 'HASH' && ref($sy) eq 'HASH';
	$ep->{pos}      = int($sy->{playedUpTo})    if defined $sy->{playedUpTo};
	$ep->{status}   = int($sy->{playingStatus}) if defined $sy->{playingStatus};
	$ep->{starred}  = $sy->{starred} ? 1 : 0    if exists $sy->{starred};
	$ep->{archived} = $sy->{isDeleted} ? 1 : 0  if exists $sy->{isDeleted};
}

sub _finish_podcast_episodes {
	my ($entry, $opts, $ok) = @_;
	my $meta   = $entry->{meta};
	my $allEps = $entry->{episodes} || [];

	my $includeArchived = $opts->{include_archived} ? 1 : 0;
	my $sort   = $opts->{sort} || 'newest';
	my $q      = defined $opts->{q} ? $opts->{q} : '';
	$q =~ s/^\s+|\s+$//g;

	my $offset = int($opts->{offset} || 0);
	$offset = 0 if $offset < 0;
	my $limit  = (defined $opts->{limit} && $opts->{limit} =~ /^\d+$/ && $opts->{limit} > 0) ? int($opts->{limit}) : 100;
	$limit = 500 if $limit > 500;

	my $emit = sub {
		my ($remoteMatchMap) = @_;
		my $qlc = lc($q);
		my @filtered;
		for my $ep (@$allEps) {
			next if !$includeArchived && $ep->{archived};
			if (length $q) {
				my $inRemote = ($remoteMatchMap && $remoteMatchMap->{ $ep->{uuid} }) ? 1 : 0;
				my $inTitle  = (index(lc($ep->{title} || ''), $qlc) >= 0) ? 1 : 0;
				next unless $inRemote || $inTitle;
			}
			push @filtered, $ep;
		}

		if ($sort eq 'oldest') {
			@filtered = sort { ($a->{published} || '') cmp ($b->{published} || '') } @filtered;
		} elsif ($sort eq 'shortest') {
			@filtered = sort { ($a->{duration} || 0) <=> ($b->{duration} || 0) } @filtered;
		} elsif ($sort eq 'longest') {
			@filtered = sort { ($b->{duration} || 0) <=> ($a->{duration} || 0) } @filtered;
		} elsif ($sort eq 'title') {
			@filtered = sort { lc($a->{title} || '') cmp lc($b->{title} || '') } @filtered;
		} else {
			$sort = 'newest';
			@filtered = sort { ($b->{published} || '') cmp ($a->{published} || '') } @filtered;
		}

		my $total = scalar(@filtered);
		my @slice;
		if ($offset < $total) {
			my $end = $offset + $limit - 1;
			$end = $total - 1 if $end >= $total;
			@slice = @filtered[$offset .. $end];
		}

		$ok->({
			uuid              => $meta->{uuid},
			title             => $meta->{title},
			author            => $meta->{author},
			description       => $meta->{description},
			category          => $meta->{category},
			episode_frequency => $meta->{episode_frequency},
			show_type         => $meta->{show_type},
			image             => $meta->{image},
			raw_cover         => $meta->{raw_cover},
			subscribed        => $meta->{subscribed} ? 1 : 0,
			default_sort      => $meta->{default_sort},
			total_episodes    => $total,
			unfiltered_total  => scalar(@$allEps),
			offset            => $offset,
			limit             => $limit,
			sort              => $sort,
			has_more          => ($offset + scalar(@slice) < $total) ? 1 : 0,
			episodes          => \@slice,
		});
	};

	if (length $q) {
		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $d = _decode_json_response($_[0]->content);
				my %match;
				if (ref($d) eq 'HASH' && ref($d->{episodes}) eq 'ARRAY') {
					for my $item (@{ $d->{episodes} }) {
						if (ref($item) eq 'HASH' && $item->{uuid}) {
							$match{ $item->{uuid} } = 1;
						} elsif (!ref($item) && defined $item && length $item) {
							$match{$item} = 1;
						}
					}
				}
				$emit->(\%match);
			},
			sub { $emit->({}) },
			{ timeout => 10 },
		)->post(
			'https://podcast-api.pocketcasts.com/mobile/podcast/episode/search',
			'Accept-Encoding' => 'identity',
			'Content-Type'    => 'application/json',
			'User-Agent'      => $UA,
			to_json({ podcastuuid => $meta->{uuid}, searchterm => $q }),
		);
		return;
	}

	$emit->(undef);
}

sub podcast_episodes {
	my ($accId, $podUuid, $ok, $fail, $opts) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID')) unless _is_valid_uuid($podUuid);
	$opts = ref($opts) eq 'HASH' ? $opts : {};

	my $aid  = (defined $accId && length $accId) ? $accId : '_anon';
	my $ckey = "$aid:$podUuid";

	if (!$opts->{force}) {
		if (my $cached = _pod_cache_get($ckey)) {
			return _finish_podcast_episodes($cached, $opts, $ok);
		}
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = _decode_json_response($_[0]->content);
			$d = {} unless ref($d) eq 'HASH';
			my $p = ref($d->{podcast}) eq 'HASH' ? $d->{podcast} : $d;
			my $ptitle = $p->{title} || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST');
			my $desc   = $p->{description};
			if (!defined $desc || !length $desc) {
				$desc = _strip_html($p->{description_html} || '');
			}
			my $showType    = $p->{show_type} || 'episodic';
			my $defaultSort = lc($showType) eq 'serial' ? 'oldest' : 'newest';
			my $rawImg      = _pod_jpg($podUuid);

			my @eps;
			for my $e (@{ $p->{episodes} || [] }) {
				my $ep = _parse_episode($e, $ptitle, $podUuid);
				push @eps, $ep if $ep && $ep->{uuid};
			}

			my $meta = {
				uuid              => $podUuid,
				title             => $ptitle,
				author            => $p->{author} || '',
				description       => $desc || '',
				category          => $p->{category} || '',
				episode_frequency => $p->{episode_frequency} || '',
				show_type         => $showType,
				raw_cover         => $rawImg,
				image             => $rawImg ? Slim::Web::ImageProxy::proxiedImage($rawImg) : undef,
				subscribed        => 0,
				default_sort      => $defaultSort,
			};

			_fetch_user_podcast_sync($accId, $podUuid, sub {
				my ($syncMap) = @_;
				if (ref($syncMap) eq 'HASH' && %$syncMap) {
					for my $ep (@eps) {
						if (my $sy = $syncMap->{ $ep->{uuid} }) {
							_apply_episode_sync($ep, $sy);
						}
					}
				}
				_get_subs_set($accId, sub {
					my ($subsSet) = @_;
					$meta->{subscribed} = ($subsSet && $subsSet->{$podUuid}) ? 1 : 0;
					_pod_cache_put($ckey, $meta, \@eps);
					_finish_podcast_episodes($podCache{$ckey}, $opts, $ok);
				});
			});
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', $_[1])) },
		{ timeout => 20 },
	)->get(
		"https://podcast-api.pocketcasts.com/mobile/podcast/full/$podUuid",
		'Accept-Encoding' => 'identity',
		'User-Agent'      => $UA,
	);
}

sub resolve_episode {
	my ($accId, $podUuid, $epUuid, $hintEp, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless _is_valid_uuid($podUuid) && _is_valid_uuid($epUuid);

	my $aid  = (defined $accId && length $accId) ? $accId : '_anon';
	my $hint = ref($hintEp) eq 'HASH' ? $hintEp : {};

	my $finalize = sub {
		my ($ep) = @_;
		# Lookup failed: use the audio URL from the list the episode was picked from.
		$ep = { %$hint } if !(ref($ep) eq 'HASH' && _is_valid_audio_url($ep->{url})) && _is_valid_audio_url($hint->{url});
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_MISSING_AUDIO_URL'))
			unless ref($ep) eq 'HASH' && _is_valid_audio_url($ep->{url});

		# Always ask for the saved position: a listed one may be old, and playing from it
		# would overwrite newer progress from the phone.
		if (defined $accId && length $accId && get_account($accId)) {
			return _fetch_user_podcast_sync($accId, $podUuid, sub {
				my ($syncMap) = @_;
				if (ref($syncMap) eq 'HASH' && $syncMap->{$epUuid}) {
					_apply_episode_sync($ep, $syncMap->{$epUuid});
				}
				$ok->($ep);
			});
		}
		$ok->($ep);
	};

	# 1. Check fresh podcast cache first.
	if (my $cached = _pod_cache_get("$aid:$podUuid")) {
		for my $e (@{ $cached->{episodes} || [] }) {
			if ($e->{uuid} eq $epUuid && _is_valid_audio_url($e->{url})) {
				return $finalize->({ %$e });
			}
		}
	}

	my $fallback_url_lookup = sub {
		my ($ep) = @_;
		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $plain = _gunzip_payload($_[0]->content);
				$plain = '' unless defined $plain;
				$plain =~ s/^\s+|\s+$//g;
				my $url = $plain;
				if ($plain =~ /^\{/) {
					my $j = eval { from_json($plain) };
					$url = $j->{url} if ref($j) eq 'HASH' && defined $j->{url};
				}
				return $finalize->(undef) unless _is_valid_audio_url($url);
				if (!ref($ep)) {
					$ep = _parse_episode({
						uuid          => $epUuid,
						podcast_uuid  => $podUuid,
						podcast_title => $hint->{podcast_title},
						title         => $hint->{title},
						url           => $url,
						duration      => $hint->{duration},
						playedUpTo    => $hint->{pos},
						playingStatus => $hint->{status},
						published     => $hint->{published},
						season        => $hint->{season},
						number        => $hint->{number},
						type          => $hint->{episode_type},
						starred       => $hint->{starred},
						archived      => $hint->{archived},
					}, $hint->{podcast_title}, $podUuid);
				} else {
					$ep->{url} = $url;
				}
				$finalize->($ep);
			},
			sub { $finalize->(undef) },
			{ timeout => 12 },
		)->get(
			"https://podcast-api.pocketcasts.com/mobile/episode/url/$podUuid/$epUuid",
			'Accept-Encoding' => 'identity',
			'User-Agent'      => $UA,
		);
	};

	# 2. Fetch episode metadata via findbyepisode.
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = _decode_json_response($_[0]->content);
			my $found;
			my $podTitle = $hint->{podcast_title} || '';
			if (ref($d) eq 'HASH') {
				my $p = ref($d->{podcast}) eq 'HASH' ? $d->{podcast} : undef;
				$podTitle = $p->{title} if $p && $p->{title};
				if (ref($d->{episode}) eq 'HASH' && ($d->{episode}{uuid} || '') eq $epUuid) {
					$found = $d->{episode};
				} elsif ($p && ref($p->{episodes}) eq 'ARRAY') {
					for my $cand (@{ $p->{episodes} }) {
						if (ref($cand) eq 'HASH' && ($cand->{uuid} || '') eq $epUuid) {
							$found = $cand;
							last;
						}
					}
				} elsif (ref($d->{episodes}) eq 'ARRAY') {
					for my $cand (@{ $d->{episodes} }) {
						if (ref($cand) eq 'HASH' && ($cand->{uuid} || '') eq $epUuid) {
							$found = $cand;
							last;
						}
					}
				}
			}

			my $ep = $found ? _parse_episode($found, $podTitle, $podUuid) : undef;
			if ($ep && %$hint) {
				$ep->{title}         ||= $hint->{title}         if $hint->{title};
				$ep->{podcast_title} ||= $hint->{podcast_title} if $hint->{podcast_title};
				$ep->{duration}      ||= int($hint->{duration} || 0);
				$ep->{pos}           ||= int($hint->{pos}      || 0);
				$ep->{status}        ||= int($hint->{status}   || 0);
				$ep->{published}     ||= $hint->{published}     if $hint->{published};
			}

			if ($ep && _is_valid_audio_url($ep->{url})) {
				return $finalize->($ep);
			}
			$fallback_url_lookup->($ep);
		},
		sub { $fallback_url_lookup->(undef) },
		{ timeout => 14 },
	)->get(
		"https://podcast-api.pocketcasts.com/mobile/podcast/findbyepisode/$podUuid/$epUuid",
		'Accept-Encoding' => 'identity',
		'User-Agent'      => $UA,
	);
}

sub search_combined {
	my ($accId, $term, $opts, $ok, $fail) = @_;
	$opts = ref($opts) eq 'HASH' ? $opts : {};
	$term = defined $term ? $term : '';
	$term =~ s/^\s+|\s+$//g;

	return $ok->({ query => '', podcasts => [], episodes => [] }) unless length $term;

	my $type   = $opts->{type} || 'all';
	my $offset = int($opts->{offset} || 0);
	$offset = 0 if $offset < 0;
	my $limit  = (defined $opts->{limit} && $opts->{limit} =~ /^\d+$/ && $opts->{limit} > 0) ? int($opts->{limit}) : 30;
	$limit = 100 if $limit > 100;

	my $finish = sub {
		my ($rawPods, $rawEps) = @_;
		_get_subs_set($accId, sub {
			my ($subsSet) = @_;
			my @pods;
			if ($type ne 'episodes') {
				for my $p (@{ $rawPods || [] }) {
					my $item = _parse_podcast_summary($p, $subsSet);
					push @pods, $item if $item;
				}
			}
			my @eps;
			if ($type ne 'podcasts') {
				for my $e (@{ $rawEps || [] }) {
					my $ep = _parse_episode($e);
					push @eps, $ep if $ep && $ep->{uuid};
				}
			}

			my @podSlice;
			if ($offset < scalar(@pods)) {
				my $end = $offset + $limit - 1;
				$end = $#pods if $end > $#pods;
				@podSlice = @pods[$offset .. $end];
			}
			my @epSlice;
			if ($offset < scalar(@eps)) {
				my $end = $offset + $limit - 1;
				$end = $#eps if $end > $#eps;
				@epSlice = @eps[$offset .. $end];
			}

			$ok->({
				query    => $term,
				podcasts => \@podSlice,
				episodes => \@epSlice,
			});
		});
	};

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = _decode_json_response($_[0]->content);
			$d = {} unless ref($d) eq 'HASH';
			# The server answers { results => [ { type => 'podcast' | 'episode' | 'network' | ... } ] }.
			my @results = grep { ref($_) eq 'HASH' } @{ ref($d->{results}) eq 'ARRAY' ? $d->{results} : [] };
			my $rawPods = [ grep { ($_->{type} || '') eq 'podcast' } @results ];
			my $rawEps  = [ grep { ($_->{type} || '') eq 'episode' } @results ];

			if ($type eq 'episodes' && !@$rawEps) {
				return Slim::Networking::SimpleAsyncHTTP->new(
					sub {
						my $ed = _decode_json_response($_[0]->content);
						my $fallbackEps = (ref($ed) eq 'HASH' && ref($ed->{episodes}) eq 'ARRAY') ? $ed->{episodes} : [];
						$finish->($rawPods, $fallbackEps);
					},
					sub { $finish->($rawPods, $rawEps) },
					{ timeout => 12 },
				)->post(
					'https://podcast-api.pocketcasts.com/episode/search',
					'Accept-Encoding' => 'identity',
					'Content-Type'    => 'application/json',
					'User-Agent'      => $UA,
					to_json({ term => $term }),
				);
			}

			$finish->($rawPods, $rawEps);
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
		{ timeout => 14 },
	)->post(
		'https://podcast-api.pocketcasts.com/v2/search/combined',
		'Accept-Encoding' => 'identity',
		'Content-Type'    => 'application/json',
		'User-Agent'      => $UA,
		to_json({ term => $term }),
	);
}

sub _fetch_discover_static {
	my ($ok, $fail) = @_;
	my $now = time();

	my $loadCats = sub {
		my ($contentData) = @_;
		if ($discoverCatsCache && ($now - $discoverCatsCache->{time} < $DISCOVER_TTL)) {
			return $ok->($contentData, $discoverCatsCache->{data});
		}
		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $cats = _decode_json_response($_[0]->content);
				my $list = ref($cats) eq 'ARRAY' ? $cats
					: (ref($cats) eq 'HASH' && ref($cats->{categories}) eq 'ARRAY') ? $cats->{categories}
					: [];
				$discoverCatsCache = { time => time(), data => $list };
				$ok->($contentData, $list);
			},
			sub { $ok->($contentData, []) },
			{ timeout => 14 },
		)->get(
			'https://static.pocketcasts.com/discover/json/categories_v2.json',
			'Accept-Encoding' => 'identity',
			'User-Agent'      => $UA,
		);
	};

	if ($discoverContentCache && ($now - $discoverContentCache->{time} < $DISCOVER_TTL)) {
		return $loadCats->($discoverContentCache->{data});
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = _decode_json_response($_[0]->content);
			return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'Invalid discover index JSON'))
				unless ref($d) eq 'HASH';
			$discoverContentCache = { time => time(), data => $d };
			$loadCats->($d);
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
		{ timeout => 14 },
	)->get(
		'https://static.pocketcasts.com/discover/android/content_v3.json',
		'Accept-Encoding' => 'identity',
		'User-Agent'      => $UA,
	);
}

sub discover_index {
	my ($accId, $opts, $ok, $fail) = @_;
	$opts = ref($opts) eq 'HASH' ? $opts : {};

	_fetch_discover_static(sub {
		my ($content, $catsRaw) = @_;

		# Normalize regions map from content_v3.json.
		my %regionsMap;
		if (ref($content->{regions}) eq 'HASH') {
			for my $code (keys %{ $content->{regions} }) {
				my $r = $content->{regions}{$code};
				my $lc = lc($code);
				next if $lc eq 'global' || $lc !~ /^[a-z]{2,5}$/;
				my $name = ref($r) eq 'HASH' ? ($r->{name} || uc($lc)) : ($r || uc($lc));
				$regionsMap{$lc} = { code => $lc, name => $name };
			}
		} elsif (ref($content->{regions}) eq 'ARRAY') {
			for my $r (@{ $content->{regions} }) {
				next unless ref($r) eq 'HASH' && $r->{code};
				my $lc = lc($r->{code});
				next if $lc eq 'global' || $lc !~ /^[a-z]{2,5}$/;
				$regionsMap{$lc} = { code => $lc, name => ($r->{name} || uc($lc)) };
			}
		}

		my $lang        = uc($opts->{lang} || 'EN');
		my $savedRegion = (defined $accId && length $accId) ? $prefs->get("discover_region_$accId") : undef;
		my $region      = lc($opts->{region} || $savedRegion || ($lang eq 'NO' ? 'no' : 'us'));
		if ($region !~ /^[a-z]{2,5}$/ || (%regionsMap && !$regionsMap{$region})) {
			$region = $regionsMap{us} ? 'us' : ($regionsMap{no} ? 'no' : ((sort keys %regionsMap)[0] || 'us'));
		}

		if ($opts->{save_region} && defined $accId && length $accId && $region =~ /^[a-z]{2,5}$/) {
			$prefs->set("discover_region_$accId", $region);
		}

		my $rname = ($regionsMap{$region} && $regionsMap{$region}{name}) ? $regionsMap{$region}{name} : uc($region);
		my @regions = map { $regionsMap{$_} } sort { lc($regionsMap{$a}{name}) cmp lc($regionsMap{$b}{name}) } keys %regionsMap;

		my @sections;
		my $secIdx = 0;
		for my $row (@{ $content->{layout} || [] }) {
			next unless ref($row) eq 'HASH';
			next if ($row->{type} || '') eq 'categories';
			next if $row->{sponsored};   # paid placements
			my $src = $row->{source};
			next unless defined $src && length $src;

			my $rowRegions = ref($row->{regions}) eq 'ARRAY' ? $row->{regions} : [];
			next unless grep { lc($_) eq $region || lc($_) eq 'global' } @$rowRegions;

			$src =~ s/\[regionCode\]/$region/gi;
			$src =~ s/\[regionName\]/$rname/gi;
			next unless _is_allowed_discover_url($src);

			my $title = $row->{title} || 'Discover';
			$title =~ s/\[regionCode\]/$region/gi;
			$title =~ s/\[regionName\]/$rname/gi;

			$secIdx++;
			my $rawId = defined $row->{id} && length $row->{id} ? $row->{id} : "row$secIdx";
			$rawId =~ s/[^a-zA-Z0-9_-]/_/g;
			my $sourceId = "sec:$rawId:$region";

			$discoverSources{$sourceId} = {
				url           => $src,
				title         => $title,
				region        => $region,
				authenticated => ($row->{authenticated} || $src =~ m{^https://api\.pocketcasts\.com/}i) ? 1 : 0,
				is_category   => 0,
			};

			push @sections, {
				source_id => $sourceId,
				id        => $rawId,
				title     => $title,
				type      => $row->{type} || 'podcast_list',
			};
		}

		my @categories;
		my $catIdx = 0;
		for my $cat (@{ $catsRaw || [] }) {
			next unless ref($cat) eq 'HASH';
			$catIdx++;
			my $catId   = defined $cat->{id} ? $cat->{id} : $catIdx;
			my $catName = $cat->{name} || "Category $catId";

			my $url = $cat->{source};
			if (defined $url && length $url) {
				$url =~ s/\[regionCode\]/$region/gi;
				$url =~ s/\[regionName\]/$rname/gi;
			}
			if (!_is_allowed_discover_url($url)) {
				my $slug = lc($catName);
				$slug =~ s/&/and/g;
				$slug =~ s/[^a-z0-9]+/-/g;
				$slug =~ s/^-+|-+$//g;
				$slug ||= $catId;
				$url = "https://lists.pocketcasts.com/category-$slug-$region.json";
			}
			next unless _is_allowed_discover_url($url);

			my $sourceId = "cat:$catId:$region";
			$discoverSources{$sourceId} = {
				url           => $url,
				title         => $catName,
				region        => $region,
				authenticated => 0,
				is_category   => 1,
			};

			push @categories, {
				source_id => $sourceId,
				id        => $catId,
				name      => $catName,
				icon      => $cat->{icon} || '',
			};
		}

		$ok->({
			region      => $region,
			region_name => $rname,
			regions     => \@regions,
			sections    => \@sections,
			categories  => \@categories,
		});
	}, $fail);
}

sub _fetch_discover_list_entry {
	my ($accId, $entry, $url, $offset, $limit, $ok, $fail, $retriedUs) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless _is_allowed_discover_url($url);

	my $onSuccess = sub {
		my ($httpResp) = @_;
		my $d = _decode_json_response($httpResp->content);
		$d = {} unless ref($d) eq 'HASH';

		my $title = $d->{title} || $entry->{title} || '';
		my $sub   = $d->{subtitle} || '';
		my $desc  = $d->{description} || '';

		_get_subs_set($accId, sub {
			my ($subsSet) = @_;
			my @items;
			for my $p (@{ $d->{podcasts} || [] }) {
				my $item = _parse_podcast_summary($p, $subsSet);
				if ($item) {
					$item->{item_type} = 'podcast';
					push @items, $item;
				}
			}
			for my $e (@{ $d->{episodes} || [] }) {
				my $ep = _parse_episode($e);
				if ($ep && $ep->{uuid}) {
					$ep->{item_type} = 'episode';
					push @items, $ep;
				}
			}

			my $total = scalar(@items);
			my @slice;
			if ($offset < $total) {
				my $end = $offset + $limit - 1;
				$end = $total - 1 if $end >= $total;
				@slice = @items[$offset .. $end];
			}

			$ok->({
				title       => $title,
				subtitle    => $sub,
				description => $desc,
				items       => \@slice,
				total       => $total,
				offset      => $offset,
				has_more    => ($offset + scalar(@slice) < $total) ? 1 : 0,
			});
		});
	};

	my $onError = sub {
		my ($err) = @_;
		$err = '' unless defined $err;
		# Automatic fallback to 'us' on 404 for regional category feeds.
		if (!$retriedUs && $err =~ /\b404\b/ && $url =~ m{([-_])([a-z]{2,5})\.json$}i && lc($2) ne 'us') {
			my $usUrl = $url;
			$usUrl =~ s{([-_])[a-z]{2,5}\.json$}{${1}us.json}i;
			if (_is_allowed_discover_url($usUrl)) {
				return _fetch_discover_list_entry($accId, $entry, $usUrl, $offset, $limit, $ok, $fail, 1);
			}
		}
		$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $err));
	};

	if ($url =~ m{^https://api\.pocketcasts\.com/}i) {
		return _auth_request($accId, 'GET', $url, [], undef, 14, $onSuccess, $onError);
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		$onSuccess,
		sub { $onError->($_[1]) },
		{ timeout => 14 },
	)->get(
		$url,
		'Accept-Encoding' => 'identity',
		'User-Agent'      => $UA,
	);
}

sub discover_list {
	my ($accId, $sourceId, $opts, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless defined $sourceId && length $sourceId;
	$opts = ref($opts) eq 'HASH' ? $opts : {};

	my $offset = int($opts->{offset} || 0);
	$offset = 0 if $offset < 0;
	my $limit  = (defined $opts->{limit} && $opts->{limit} =~ /^\d+$/ && $opts->{limit} > 0) ? int($opts->{limit}) : 30;
	$limit = 100 if $limit > 100;

	if (my $entry = $discoverSources{$sourceId}) {
		return _fetch_discover_list_entry($accId, $entry, $entry->{url}, $offset, $limit, $ok, $fail, 0);
	}

	# Populate %discoverSources if cache is cold, then resolve strictly via allowlist map.
	my $inferredRegion = $opts->{region};
	if (!$inferredRegion && $sourceId =~ /:([a-z]{2,5})$/i) {
		$inferredRegion = lc($1);
	}
	discover_index($accId, { region => $inferredRegion }, sub {
		my $entry = $discoverSources{$sourceId}
			or return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL'));
		_fetch_discover_list_entry($accId, $entry, $entry->{url}, $offset, $limit, $ok, $fail, 0);
	}, $fail);
}

# Pure-Perl Protobuf encoder (safe for 64-bit timestamps on both 32-bit ARM Pi and 64-bit hosts).
sub _pb_varint {
	my ($n) = @_;
	$n = 0 if !defined $n || $n < 0;
	my $out = '';
	while ($n >= 128) {
		my $q = int($n / 128);
		my $r = int($n - ($q * 128));
		$out .= chr($r | 0x80);
		$n = $q;
	}
	$out .= chr(int($n));
	return $out;
}

sub _pb_tag {
	my ($fieldNum, $wireType) = @_;
	return _pb_varint(($fieldNum << 3) | $wireType);
}

sub _pb_field_varint {
	my ($fieldNum, $val) = @_;
	return _pb_tag($fieldNum, 0) . _pb_varint($val);
}

sub _pb_field_bytes {
	my ($fieldNum, $bytes) = @_;
	$bytes = '' unless defined $bytes;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	return _pb_tag($fieldNum, 2) . _pb_varint(length($bytes)) . $bytes;
}

sub _encode_sync_podcast_protobuf {
	my ($nowMs, $lastSyncMs, $deviceId, $podUuid, $subscribe) = @_;
	$deviceId = 'rallarmekk-lyrion' unless defined $deviceId && length $deviceId;
	$subscribe = $subscribe ? 1 : 0;

	my $podMsg = '';
	# field 1: uuid (string)
	$podMsg .= _pb_field_bytes(1, $podUuid);
	# field 2: is_deleted (google.protobuf.BoolValue)
	$podMsg .= _pb_field_bytes(2, $subscribe ? '' : "\x08\x01");
	# field 3: subscribed (google.protobuf.BoolValue)
	$podMsg .= _pb_field_bytes(3, $subscribe ? "\x08\x01" : '');

	if ($subscribe) {
		# field 5: episodes_sort_order (google.protobuf.Int32Value = 3)
		$podMsg .= _pb_field_bytes(5, "\x08\x03");
		# field 7: folder_uuid (google.protobuf.StringValue)
		$podMsg .= _pb_field_bytes(7, _pb_field_bytes(1, $DEFAULT_FOLDER_UUID));
		# field 9: date_added (google.protobuf.Timestamp { seconds = time() })
		my $nowSec = ($nowMs && $nowMs > 0) ? int($nowMs / 1000) : time();
		$podMsg .= _pb_field_bytes(9, _pb_field_varint(1, $nowSec));
	}

	# Record { field 1: podcast (SyncUserPodcast) }
	my $record = _pb_field_bytes(1, $podMsg);

	# SyncUpdateRequest { field 1: device_utc_time_ms, field 2: last_modified, field 4: device_id, field 5: records }
	my $req = '';
	$req .= _pb_field_varint(1, $nowMs);
	$req .= _pb_field_varint(2, $lastSyncMs);
	$req .= _pb_field_bytes(4, $deviceId);
	$req .= _pb_field_bytes(5, $record);
	return $req;
}

sub _parse_sync_timestamp_ms {
	my ($val, $fallbackMs) = @_;
	return $fallbackMs unless defined $val && length $val;
	if ($val =~ /^\d+$/) {
		return $val < 10_000_000_000 ? ($val * 1000) : int($val);
	}
	if ($val =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?Z$/i) {
		my ($y, $mo, $d, $h, $mi, $s, $frac) = ($1, $2, $3, $4, $5, $6, $7 || '');
		my $sec = eval { timegm($s, $mi, $h, $d, $mo - 1, $y) };
		if (defined $sec) {
			my $ms = length($frac) ? int(substr($frac . '000', 0, 3)) : 0;
			return ($sec * 1000) + $ms;
		}
	}
	return $fallbackMs;
}

sub set_podcast_subscription {
	my ($accId, $podUuid, $subscribe, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID')) unless _is_valid_uuid($podUuid);
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid = $acc->{id} || $accId || 'default';
	$subscribe = $subscribe ? 1 : 0;

	my $nowMs = time() * 1000;

	my $sendSyncUpdate = sub {
		my ($lastSyncMs) = @_;
		my $protoBody = _encode_sync_podcast_protobuf($nowMs, $lastSyncMs, 'rallarmekk-lyrion', $podUuid, $subscribe);
		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/user/sync/update',
			[ 'Content-Type' => 'application/octet-stream' ],
			$protoBody,
			14,
			sub {
				delete $listCache{$_} for grep { /^\Q$aid\E:/ } keys %listCache;
				if (my $cached = $podCache{"$aid:$podUuid"}) {
					$cached->{meta}{subscribed} = $subscribe if ref($cached->{meta}) eq 'HASH';
				}
				$ok->({ ok => 1, uuid => $podUuid, subscribed => $subscribe });
			},
			sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0])) },
		);
	};

	# Fetch last_sync_at first; fall back to $nowMs on error.
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/last_sync_at',
		[ 'Content-Type' => 'application/json' ],
		to_json({ v => 1, m => 'Pocket Casts' }),
		10,
		sub {
			my $d = _decode_json_response($_[0]->content);
			my $rawTs = ref($d) eq 'HASH' ? ($d->{lastSyncAt} // $d->{last_sync_at} // $d->{lastModified}) : undef;
			my $lastSyncMs = _parse_sync_timestamp_ms($rawTs, $nowMs);
			$sendSyncUpdate->($lastSyncMs);
		},
		sub { $sendSyncUpdate->($nowMs) },
	);
}

# status: 2 = IN_PROGRESS, 3 = PLAYED
sub update_progress {
	my ($accId, $epUuid, $podUuid, $posSec, $status, $cb, $retried) = @_;
	my $acc = get_account($accId) or return ($cb && $cb->(0));
	my $aid = $acc->{id} || $accId || 'default';
	$posSec = int($posSec || 0);
	$status = int($status || 2);

	# Oppdater hurtigminne lokalt
	for my $t ('in_progress', 'up_next', 'new_releases') {
		my $c = $listCache{"$aid:$t"} or next;
		for my $ep (@{ $c->{items} || [] }) {
			if ($ep->{uuid} eq $epUuid) {
				$ep->{pos}    = $posSec;
				$ep->{status} = $status;
			}
		}
	}
	if ($podUuid && length $podUuid) {
		delete $podCache{"$aid:$podUuid"};
	} else {
		delete $podCache{$_} for grep { /^\Q$aid\E:/ } keys %podCache;
	}

	my $body = to_json({
		uuid     => $epUuid,
		podcast  => $podUuid,
		status   => $status,
		position => "$posSec",
	});

	Slim::Networking::SimpleAsyncHTTP->new(
		sub { $cb->(1) if $cb },
		sub {
			my $err = $_[1] // '';
			if (!$retried && $err =~ /\b401\b/) {
				return _refresh_token_if_possible($aid, sub {
					return update_progress($accId, $epUuid, $podUuid, $posSec, $status, $cb, 1) if $_[0];
					$log->warn("Pocket Casts synk feilet: $err");
					$cb->(0) if $cb;
				});
			}
			$log->warn("Pocket Casts synk feilet: $err");
			$cb->(0) if $cb;
		},
		{ timeout => 10 },
	)->post(
		'https://api.pocketcasts.com/sync/update_episode',
		'Authorization'   => "Bearer $acc->{token}",
		'Accept-Encoding' => 'identity',
		'Content-Type'    => 'application/json',
		'User-Agent'      => $UA,
		$body,
	);
}

1;
