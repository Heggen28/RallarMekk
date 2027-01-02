package Plugins::TrmPocketCasts::Api;

# Pocket Casts-klient for Lyrion (støtter flere kontoer, Påbegynt / Up Next /
# Nye episoder / Abonnementer, gzippet episodeliste per podkast og toveis synk).

use strict;
use warnings;
use utf8;

use File::Temp qw(tempfile);
use HTTP::Request;
use JSON::XS::VersionOneAndTwo;
use Time::HiRes ();
use Time::Local qw(timegm);
use URI;
use Slim::Networking::Async::HTTP;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Utils::Timers;
use Slim::Web::ImageProxy;

my $log   = logger('plugin.trmpocketcasts');
my $prefs = preferences('plugin.trmpocketcasts');
my $UA    = 'TRM-PocketCasts/2.0';

our $NOW_OVERRIDE;
sub _now { return defined($NOW_OVERRIDE) ? $NOW_OVERRIDE : time(); }

my $MAX_CACHE_AGE             = 86_400; # 24 hours
my $LIST_CACHE_MAX            = 24;
my $LIST_CACHE_TTL            = 45;
my $POD_CACHE_MAX             = 20;
my $POD_CACHE_MAX_EPISODES    = 7_500;
my $POD_CACHE_TTL             = 300;
my $POD_NOT_FOUND_MAX         = 64;
my $MAX_FILTER_COLD_FETCHES   = 24;
my $MAX_SMART_FILTER_EPISODES = 500;
my $SWR_FETCH_TIMEOUT         = 13;
my $DISCOVER_TTL              = 600;
my $DISCOVER_STATIC_CACHE_MAX = 16;
my $DISCOVER_INDEX_CACHE_MAX  = 16;
my $DISCOVER_SOURCES_MAX      = 200;
my $DISCOVER_AUTH_FEED_MAX    = 32;
my $DISCOVER_AUTH_FEED_TTL    = 300;
my $SHOW_NOTES_CACHE_MAX      = 4;
my $SHOW_NOTES_CACHE_TTL      = 600;
my $CHAPTERS_CACHE_MAX        = 60;
my $CHAPTERS_CACHE_TTL        = 600;
my $CHAPTERS_MAX_BYTES        = 1_048_576;
my $SUB_STATUS_CACHE_MAX      = 16;
my $SUB_STATUS_TTL            = 300;
my $FOLDER_CACHE_MAX          = 16;
my $FOLDER_CACHE_TTL          = 120;
my $PLAYLIST_CACHE_MAX        = 16;
my $PLAYLIST_CACHE_TTL        = 120;
my $PLAYLIST_EVAL_CACHE_MAX   = 16;
my $PLAYLIST_EVAL_MAX_EPISODES = 2_500;
my $PLAYLIST_EVAL_TTL         = 60;
my $MUTATION_GEN_MAX          = 64;
my $INFLIGHT_MAX              = 128;
my $DEFAULT_FOLDER_UUID       = '973df93c-e4dc-41fb-879e-0c7b532ebb70';

sub _tr {
	my ($tok, @args) = @_;
	my $s = string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my $cacheSeq = 0;

my %listCache;             # "$aid:$tab" => { time => epoch, accessed => seq, value => [...] }
my %podCache;              # "$aid:$podUuid" => { time => epoch, accessed => seq, value => { meta => {...}, episodes => [...] } }
my %podNotFoundCache;      # "$aid:$podUuid" => { time => epoch, accessed => seq }
my %showNotesCache;        # $podUuid => { time => epoch, accessed => seq, episodes => { $epUuid => {...} } }
my %chaptersCache;         # "$podUuid:$epUuid" => { time => epoch, accessed => seq, chapters => [...] }

my %discoverStaticCache;   # "$aid:content" | "$aid:cats" => { time => epoch, accessed => seq, value => ... }
my %discoverIndexCache;    # "$aid:$region:$lang" => { time => epoch, accessed => seq, value => {...} }
my %discoverSources;       # "$aid:$sourceId" => { url => ..., title => ..., accessed => seq, ... }
my %discoverAuthFeedCache; # "$aid:$url" => { time => epoch, accessed => seq, value => {...} }

my %subStatusCache;        # $aid => { time => epoch, accessed => seq, value => {...} }
my %folderCache;           # $aid => { time => epoch, accessed => seq, value => {...} }
my %playlistCache;         # $aid => { time => epoch, accessed => seq, value => [...] }
my %playlistEvalCache;     # "$aid:$plUuid" => { time => epoch, accessed => seq, value => { episodes => [...], ... } }

my $globalMutationSeq     = 0;
my $mutationGenFloor      = 0;
my %mutationGen;               # $aid => int
my %mutationGenSeq;            # $aid => accessed seq
my $globalAccountEpochSeq = 0;
my $accountEpochFloor     = 0;
my %accountEpoch;              # $aid => int
my %accountEpochSeq;           # $aid => accessed seq
my %inflight;                  # $inflightKey => { aid => $aid, gen => $gen, epoch => $epoch, accessed => seq, waiters => [...] }

sub _current_mutation_gen {
	my ($aid) = @_;
	my $v = (defined $aid && length $aid && defined $mutationGen{$aid}) ? $mutationGen{$aid} : 0;
	return $v > $mutationGenFloor ? $v : $mutationGenFloor;
}

sub account_epoch {
	my ($aid) = @_;
	return 0 unless defined $aid && length $aid && $aid ne '_anon';
	my $v = defined $accountEpoch{$aid} ? $accountEpoch{$aid} : 0;
	return $v > $accountEpochFloor ? $v : $accountEpochFloor;
}

sub bump_account_epoch {
	my ($aid) = @_;
	return unless defined $aid && length $aid && $aid ne '_anon';
	$accountEpoch{$aid}    = ++$globalAccountEpochSeq;
	$accountEpochSeq{$aid} = ++$cacheSeq;
	while (scalar(keys %accountEpoch) > $MUTATION_GEN_MAX) {
		my ($oldest) = sort { ($accountEpochSeq{$a} || 0) <=> ($accountEpochSeq{$b} || 0) } keys %accountEpoch;
		last unless defined $oldest;
		my $evicted = delete $accountEpoch{$oldest};
		$accountEpochFloor = $evicted if defined $evicted && $evicted > $accountEpochFloor;
		delete $accountEpochSeq{$oldest};
	}
	return $accountEpoch{$aid};
}

sub _account_epoch_ok {
	my ($accId, $aid, $expectedEpoch) = @_;
	return 1 if !defined($aid) || $aid eq '_anon';
	return (get_account($accId) && account_epoch($aid) == $expectedEpoch) ? 1 : 0;
}

sub _lru_get {
	my ($cacheRef, $key) = @_;
	return undef unless ref($cacheRef) eq 'HASH' && defined $key;
	my $entry = $cacheRef->{$key} or return undef;
	$entry->{accessed} = ++$cacheSeq if ref($entry) eq 'HASH';
	return $entry;
}

sub _lru_put {
	my ($cacheRef, $key, $entry, $max) = @_;
	return undef unless ref($cacheRef) eq 'HASH' && defined $key;
	$entry->{accessed} = ++$cacheSeq if ref($entry) eq 'HASH';
	$cacheRef->{$key} = $entry;
	if (defined $max && $max > 0) {
		while (scalar(keys %$cacheRef) > $max) {
			my ($oldestKey) = sort {
				(ref($cacheRef->{$a}) eq 'HASH' ? ($cacheRef->{$a}{accessed} || 0) : 0)
				<=>
				(ref($cacheRef->{$b}) eq 'HASH' ? ($cacheRef->{$b}{accessed} || 0) : 0)
			} keys %$cacheRef;
			last unless defined $oldestKey;
			delete $cacheRef->{$oldestKey};
		}
	}
	my $maxEpisodes;
	if ($cacheRef == \%podCache) {
		$maxEpisodes = $POD_CACHE_MAX_EPISODES;
	} elsif ($cacheRef == \%playlistEvalCache) {
		$maxEpisodes = $PLAYLIST_EVAL_MAX_EPISODES;
	}
	if (defined $maxEpisodes && $maxEpisodes > 0 && scalar(keys %$cacheRef) > 1) {
		my $totalEps = 0;
		for my $k (keys %$cacheRef) {
			my $e = $cacheRef->{$k};
			if (ref($e) eq 'HASH' && ref($e->{value}) eq 'HASH' && ref($e->{value}{episodes}) eq 'ARRAY') {
				$totalEps += scalar(@{ $e->{value}{episodes} });
			}
		}
		while (scalar(keys %$cacheRef) > 1 && $totalEps > $maxEpisodes) {
			my ($oldestKey) = sort {
				(ref($cacheRef->{$a}) eq 'HASH' ? ($cacheRef->{$a}{accessed} || 0) : 0)
				<=>
				(ref($cacheRef->{$b}) eq 'HASH' ? ($cacheRef->{$b}{accessed} || 0) : 0)
			} keys %$cacheRef;
			last unless defined $oldestKey;
			my $ev = delete $cacheRef->{$oldestKey};
			if (ref($ev) eq 'HASH' && ref($ev->{value}) eq 'HASH' && ref($ev->{value}{episodes}) eq 'ARRAY') {
				$totalEps -= scalar(@{ $ev->{value}{episodes} });
			}
		}
	}
	return $entry;
}

sub _bump_mutation_gen {
	my ($aid) = @_;
	return unless defined $aid && length $aid;
	$mutationGen{$aid}    = ++$globalMutationSeq;
	$mutationGenSeq{$aid} = ++$cacheSeq;
	while (scalar(keys %mutationGen) > $MUTATION_GEN_MAX) {
		my ($oldest) = sort { ($mutationGenSeq{$a} || 0) <=> ($mutationGenSeq{$b} || 0) } keys %mutationGen;
		last unless defined $oldest;
		my $evicted = delete $mutationGen{$oldest};
		$mutationGenFloor = $evicted if defined $evicted && $evicted > $mutationGenFloor;
		delete $mutationGenSeq{$oldest};
	}
	for my $k (keys %inflight) {
		delete $inflight{$k} if ($inflight{$k}{aid} // '') eq $aid;
	}
}

sub _swr_fetch {
	my ($cacheRef, $cacheKey, $maxEntries, $softTtl, $aid, $inflightKey, $force, $startFetchSub, $ok, $fail) = @_;
	$aid = '_anon' unless defined $aid && length $aid;
	my $now        = _now();
	my $entry      = _lru_get($cacheRef, $cacheKey);
	my $age        = ($entry && defined $entry->{time}) ? ($now - $entry->{time}) : undef;
	my $gen        = _current_mutation_gen($aid);
	my $startEpoch = ($aid eq '_anon') ? 0 : account_epoch($aid);

	# 1. Fresh cache hit: serve immediately with 0 HTTP calls.
	if (!$force && $entry && defined($age) && $age < $softTtl) {
		return $ok->($entry->{value});
	}

	my $startFlight = sub {
		my ($waiters, $isBg) = @_;
		if (scalar(keys %inflight) >= $INFLIGHT_MAX && !exists $inflight{$inflightKey}) {
			my ($oldest) = sort { ($inflight{$a}{accessed} || 0) <=> ($inflight{$b}{accessed} || 0) } keys %inflight;
			delete $inflight{$oldest} if defined $oldest;
		}
		my $flight = {
			aid      => $aid,
			gen      => $gen,
			epoch    => $startEpoch,
			accessed => ++$cacheSeq,
			waiters  => $waiters,
		};
		$inflight{$inflightKey} = $flight;

		my $done = 0;
		my $flightTimer;
		my $onFetchOk = sub {
			my ($val, $noCache) = @_;
			return if $done++;
			if ($flightTimer) {
				Slim::Utils::Timers::killSpecific($flightTimer) if Slim::Utils::Timers->can('killSpecific');
				$flightTimer = undef;
			}
			my $cur = $inflight{$inflightKey};
			delete $inflight{$inflightKey} if $cur && $cur == $flight;

			my $accStillExists = ($aid eq '_anon' || (defined(get_account($aid)) && account_epoch($aid) == $startEpoch)) ? 1 : 0;
			my $genMatches     = (_current_mutation_gen($aid) == $gen) ? 1 : 0;
			if (!$noCache && $accStillExists && $genMatches) {
				_lru_put($cacheRef, $cacheKey, { time => _now(), value => $val }, $maxEntries);
			}

			my @w = @{ $flight->{waiters} || [] };
			$flight->{waiters} = [];
			for my $pair (@w) {
				if (!$accStillExists) {
					$pair->[1]->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) if ref($pair->[1]) eq 'CODE';
				} else {
					$pair->[0]->($val) if ref($pair->[0]) eq 'CODE';
				}
			}
		};
		my $onFetchFail = sub {
			my ($err) = @_;
			return if $done++;
			if ($flightTimer) {
				Slim::Utils::Timers::killSpecific($flightTimer) if Slim::Utils::Timers->can('killSpecific');
				$flightTimer = undef;
			}
			my $cur = $inflight{$inflightKey};
			delete $inflight{$inflightKey} if $cur && $cur == $flight;

			my @w = @{ $flight->{waiters} || [] };
			$flight->{waiters} = [];
			for my $pair (@w) {
				$pair->[1]->($err) if ref($pair->[1]) eq 'CODE';
			}
		};

		# Overall wall-clock timeout so a slow-drip server cannot pin $inflight indefinitely.
		$flightTimer = Slim::Utils::Timers::setTimer(
			undef,
			Time::HiRes::time() + $SWR_FETCH_TIMEOUT,
			sub {
				return if $done++;
				$flightTimer = undef;
				my $cur = $inflight{$inflightKey};
				delete $inflight{$inflightKey} if $cur && $cur == $flight;

				my $accStillExists = ($aid eq '_anon' || (defined(get_account($aid)) && account_epoch($aid) == $startEpoch)) ? 1 : 0;
				my @w = @{ $flight->{waiters} || [] };
				$flight->{waiters} = [];
				for my $pair (@w) {
					if (!$accStillExists) {
						$pair->[1]->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) if ref($pair->[1]) eq 'CODE';
					} elsif (!$force && $entry && defined($age) && $age < $MAX_CACHE_AGE) {
						$pair->[0]->($entry->{value}) if ref($pair->[0]) eq 'CODE';
					} else {
						$pair->[1]->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if ref($pair->[1]) eq 'CODE';
					}
				}
			},
		);

		$startFetchSub->($onFetchOk, $onFetchFail, $isBg);
	};

	# 2. Stale within 24h: serve immediately, then revalidate in background (single-flight).
	if (!$force && $entry && defined($age) && $age >= $softTtl && $age < $MAX_CACHE_AGE) {
		$ok->($entry->{value});
		if (_current_mutation_gen($aid) == $gen && ($aid eq '_anon' || account_epoch($aid) == $startEpoch)) {
			my $existing = $inflight{$inflightKey};
			if (!$existing || ($existing->{gen} // -1) != $gen || ($existing->{epoch} // -1) != $startEpoch) {
				$startFlight->([], 1);
			}
		}
		return;
	}

	# 3. Cold, >= 24h, or forced: join existing flight for current gen or start one.
	my $existing = $inflight{$inflightKey};
	if ($existing && ($existing->{gen} // -1) == $gen && ($existing->{epoch} // -1) == $startEpoch) {
		push @{ $existing->{waiters} }, [ $ok, $fail ];
		return;
	}
	$startFlight->([ [ $ok, $fail ] ], 0);
}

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
	_bump_mutation_gen($accId);
	delete $listCache{$_}             for grep { /^\Q$accId\E:/ } keys %listCache;
	delete $podCache{$_}              for grep { /^\Q$accId\E:/ } keys %podCache;
	delete $podNotFoundCache{$_}      for grep { /^\Q$accId\E:/ } keys %podNotFoundCache;
	delete $discoverStaticCache{$_}   for grep { /^\Q$accId\E:/ } keys %discoverStaticCache;
	delete $discoverIndexCache{$_}    for grep { /^\Q$accId\E:/ } keys %discoverIndexCache;
	delete $discoverSources{$_}       for grep { /^\Q$accId\E:/ } keys %discoverSources;
	delete $discoverAuthFeedCache{$_} for grep { /^\Q$accId\E:/ } keys %discoverAuthFeedCache;
	delete $playlistEvalCache{$_}     for grep { /^\Q$accId\E:/ } keys %playlistEvalCache;
	delete $subStatusCache{$accId};
	delete $folderCache{$accId};
	delete $playlistCache{$accId};
}

sub _invalidate_library_caches {
	my ($aid) = @_;
	return unless defined $aid && length $aid;
	delete $listCache{"$aid:$_"} for ('in_progress', 'new_releases', 'up_next', 'starred', 'history');
	delete $folderCache{$aid};
	delete $playlistCache{$aid};
	delete $playlistEvalCache{$_} for grep { /^\Q$aid\E:/ } keys %playlistEvalCache;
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

sub _remaining_budget {
	my ($deadline, $capSec) = @_;
	my $cap = (defined $capSec && $capSec > 0) ? $capSec : 12;
	return $cap unless defined $deadline && $deadline > 0;
	my $rem = $deadline - Time::HiRes::time();
	return 0 if $rem <= 0;
	return $rem < $cap ? $rem : $cap;
}

# Non-blocking HTTP request with strict overall wall-clock timeout and one-shot guard.
sub _timed_simple_http {
	my ($method, $url, $headersRef, $body, $wallTimeoutSec, $onOk, $onErr) = @_;
	my $wallTimeout = (defined $wallTimeoutSec && $wallTimeoutSec > 0) ? $wallTimeoutSec : 12;
	$method = uc($method || 'GET');

	my $done = 0;
	my $timer;
	my $http;

	my $finishOk = sub {
		my ($resp) = @_;
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		undef $http;
		$onOk->($resp) if ref($onOk) eq 'CODE';
	};
	my $finishErr = sub {
		my ($h, $err) = @_;
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		undef $http;
		$onErr->($h, $err) if ref($onErr) eq 'CODE';
	};

	$timer = Slim::Utils::Timers::setTimer(
		undef,
		Time::HiRes::time() + $wallTimeout,
		sub {
			return if $done++;
			undef $timer;
			eval { $http->disconnect if $http && $http->can('disconnect') };
			eval { $http->close      if $http && $http->can('close') };
			undef $http;
			$onErr->(undef, 'timeout') if ref($onErr) eq 'CODE';
		},
	);

	my @hdrs = ref($headersRef) eq 'ARRAY' ? @$headersRef : ();
	$http = Slim::Networking::SimpleAsyncHTTP->new(
		$finishOk,
		$finishErr,
		{ timeout => $wallTimeout },
	);

	if ($method eq 'GET') {
		$http->get($url, @hdrs);
	} else {
		$http->post($url, @hdrs, defined $body ? $body : '');
	}
	return;
}

sub _refresh_token_if_possible {
	my ($accId, $cb, $deadline, $expectedEpoch) = @_;
	my $acc = get_account($accId);
	my $aid = ($acc && $acc->{id}) || $accId || 'default';
	my $startEpoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return $cb->(0) unless $acc && account_epoch($aid) == $startEpoch;
	my $rt = $acc->{refresh_token} || '';
	return $cb->(0) unless length $rt;
	my $timeout = _remaining_budget($deadline, 8);
	return $cb->(0) if defined $deadline && $timeout <= 0;
	my $body = to_json({
		grantType    => 'refresh_token',
		refreshToken => $rt,
		scope        => 'webplayer',
	});
	_timed_simple_http(
		'POST',
		'https://api.pocketcasts.com/user/token',
		[
			'Accept-Encoding' => 'identity',
			'Content-Type'    => 'application/json',
			'User-Agent'      => $UA,
		],
		$body,
		$timeout,
		sub {
			return $cb->(0) unless get_account($accId) && account_epoch($aid) == $startEpoch;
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
	);
}

# Authenticated HTTP helper with single 401 token refresh retry, wall-clock timeout, and account epoch guard.
sub _auth_request {
	my ($accId, $method, $url, $extraHeaders, $body, $timeout, $ok, $fail, $retried, $deadline, $expectedEpoch) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid = $acc->{id} || $accId || 'default';
	my $epoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	if (defined($expectedEpoch) && account_epoch($aid) != $expectedEpoch) {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid));
	}

	my $effTimeout;
	if (defined $deadline && $deadline > 0) {
		my $rem = $deadline - Time::HiRes::time();
		return $fail->('timeout') if $rem <= 0;
		$effTimeout = ($timeout && $timeout > 0 && $timeout < $rem) ? $timeout : $rem;
	} else {
		$effTimeout = ($timeout && $timeout > 0) ? $timeout : 12;
	}

	my @headers = (
		'Authorization'   => "Bearer $acc->{token}",
		'Accept-Encoding' => 'identity',
		'User-Agent'      => $UA,
	);
	if (ref($extraHeaders) eq 'ARRAY') {
		push @headers, @$extraHeaders;
	}

	_timed_simple_http(
		$method,
		$url,
		\@headers,
		$body,
		$effTimeout,
		sub {
			return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
				unless get_account($accId) && account_epoch($aid) == $epoch;
			$ok->($_[0], $acc);
		},
		sub {
			my $err = $_[1] // '';
			return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
				unless get_account($accId) && account_epoch($aid) == $epoch;
			if (!$retried && $err =~ /\b401\b/ && (!defined($deadline) || ($deadline - Time::HiRes::time()) > 1.0)) {
				return _refresh_token_if_possible($aid, sub {
					return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
						unless get_account($accId) && account_epoch($aid) == $epoch;
					return _auth_request($accId, $method, $url, $extraHeaders, $body, $timeout, $ok, $fail, 1, $deadline, $epoch) if $_[0];
					$fail->($err);
				}, $deadline, $epoch);
			}
			$fail->($err);
		},
	);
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

	_timed_simple_http(
		'POST',
		'https://api.pocketcasts.com/user/login',
		[
			'Accept-Encoding' => 'identity',
			'Content-Type'    => 'application/json',
			'User-Agent'      => $UA,
		],
		$body,
		12,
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
			bump_account_epoch($accId);
			clear_account_cache($accId);
			eval { Plugins::TrmPocketCasts::App::clear_account_cache($accId) };
			eval { Plugins::TrmPocketCasts::Plugin::clear_account_sessions($accId) };
			$ok->(get_account($accId));
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
	);
}

sub _parse_episode {
	my ($e, $podTitleFallback, $podUuidFallback, $rawImgPre, $proxiedImgPre) = @_;
	return undef unless ref($e) eq 'HASH' && ($e->{uuid} || '');
	my $puuid = $e->{podcastUuid} || $e->{podcast_uuid} || $e->{podcast} || $podUuidFallback || '';
	my ($raw_img, $proxied_img);
	if (defined $podUuidFallback && $puuid eq $podUuidFallback && (defined $rawImgPre || defined $proxiedImgPre)) {
		$raw_img     = $rawImgPre;
		$proxied_img = $proxiedImgPre;
	} else {
		$raw_img     = _pod_jpg($puuid);
		$proxied_img = $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef;
	}
	my $seasonVal = defined $e->{season} ? $e->{season}
		: (defined $e->{episodeSeason} ? $e->{episodeSeason} : $e->{episode_season});
	my $season = (defined $seasonVal && $seasonVal =~ /^\d+$/) ? int($seasonVal) : 0;
	my $numVal = defined $e->{number} ? $e->{number}
		: (defined $e->{episodeNumber} ? $e->{episodeNumber} : $e->{episode_number});
	my $number = (defined $numVal && $numVal =~ /^\d+$/) ? int($numVal) : 0;
	my $stateKnown = (
		exists $e->{starred}
		|| exists $e->{playingStatus}
		|| exists $e->{playing_status}
		|| exists $e->{isDeleted}
		|| exists $e->{is_deleted}
	) ? 1 : 0;
	return {
		uuid          => $e->{uuid},
		podcast_uuid  => $puuid,
		podcast_title => $e->{podcastTitle} || $e->{podcast_title} || $podTitleFallback || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
		title         => $e->{title} || 'Episode',
		url           => $e->{url} || '',
		file_type     => $e->{fileType} // $e->{file_type} // '',
		duration      => int($e->{duration} || 0),
		pos           => int($e->{playedUpTo} // $e->{played_up_to} // 0),
		status        => int($e->{playingStatus} // $e->{playing_status} // 0),
		published     => $e->{published} || $e->{published_date} || '',
		season        => $season,
		number        => $number,
		episode_type  => $e->{type} || $e->{episode_type} || 'full',
		starred       => ($e->{starred} ? 1 : 0),
		archived      => (($e->{isDeleted} || $e->{is_deleted} || $e->{archived}) ? 1 : 0),
		state_known   => $stateKnown,
		no_title      => (defined $e->{title} && length $e->{title}) ? 0 : 1,
		no_pod_title  => ($e->{podcastTitle} || $e->{podcast_title} || $podTitleFallback) ? 0 : 1,
		no_meta       => ((defined $e->{title} && length $e->{title}) || $e->{url}) ? 0 : 1,
		raw_cover     => $raw_img,
		image         => $proxied_img,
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

# EpisodesResponse: total = 1, episodes = 2 (EpisodeResponse).
sub _decode_episodes_response_pb {
	my ($bytes) = @_;
	my $f = _pb_decode_fields($bytes);
	return undef unless defined $f;
	my @eps;
	for my $rawEp (@{ $f->{2} || [] }) {
		my $ef = _pb_decode_fields($rawEp);
		return undef unless defined $ef;
		my $str = sub { ($ef->{$_[0]} && @{ $ef->{$_[0]} }) ? _pb_utf8($ef->{$_[0]}[-1]) : '' };
		my $int = sub { ($ef->{$_[0]} && @{ $ef->{$_[0]} }) ? int($ef->{$_[0]}[-1])     : 0 };
		my $uuid = $str->(1);
		next unless _is_valid_uuid($uuid);
		my $ep = _parse_episode({
			uuid           => $uuid,
			url            => $str->(2),
			published      => ($ef->{3} && @{ $ef->{3} }) ? (_pb_dec_timestamp_iso($ef->{3}[-1]) // '') : '',
			duration       => $int->(4),
			file_type      => $str->(5),
			title          => $str->(6),
			playing_status => $int->(8),
			played_up_to   => $int->(9),
			starred        => $int->(10) ? 1 : 0,
			podcast_uuid   => $str->(11),
			podcast_title  => $str->(12),
			episode_type   => $str->(13) || 'full',
			episode_season => $int->(14),
			episode_number => $int->(15),
			is_deleted     => $int->(16) ? 1 : 0,
		});
		if ($ep) {
			$ep->{state_known} = 1;
			push @eps, $ep;
		}
	}
	return \@eps;
}

# Batch-fetch authoritative episode metadata & account state via POST /user/episodes.
# Returns hashref { $epUuid => $ep } on success. Never calls the endpoint with empty arrays.
sub _fetch_episodes_by_uuids {
	my ($accId, $pairs, $ok, $fail, $deadline, $expectedEpoch) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
		unless _account_epoch_ok($accId, $aid, $startEpoch);

	my @valid;
	my %seen;
	for my $p (@{ ref($pairs) eq 'ARRAY' ? $pairs : [] }) {
		next unless ref($p) eq 'HASH';
		my $eu = $p->{uuid} // '';
		my $pu = $p->{podcast_uuid} // $p->{podcast} // '';
		next unless _is_valid_uuid($eu) && _is_valid_uuid($pu);
		next if $seen{$eu}++;
		push @valid, { uuid => $eu, podcast_uuid => $pu };
	}
	return $ok->({}) unless @valid;

	my @chunks;
	for (my $i = 0; $i < scalar(@valid); $i += 100) {
		my $end = $i + 99;
		$end = $#valid if $end > $#valid;
		push @chunks, [ @valid[$i .. $end] ];
	}

	my %resultMap;
	my $nextChunk;
	$nextChunk = sub {
		my ($idx) = @_;
		if (!_account_epoch_ok($accId, $aid, $startEpoch)) {
			undef $nextChunk;
			return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid));
		}
		if ($idx >= scalar(@chunks)) {
			undef $nextChunk;
			return $ok->(\%resultMap);
		}
		if (defined $deadline && ($deadline - Time::HiRes::time()) <= 0) {
			undef $nextChunk;
			return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		}
		my $chunk = $chunks[$idx];
		my @epUuids = map { $_->{uuid} } @$chunk;
		# One podcast per episode, repeats included: the service answers 500 when the lists differ in length.
		my @podUuids = map { $_->{podcast_uuid} } @$chunk;
		return $nextChunk->($idx + 1) unless @epUuids && @podUuids;

		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/user/episodes',
			[ 'Content-Type' => 'application/json' ],
			to_json({ podcast_uuids => \@podUuids, episode_uuids => \@epUuids }),
			12,
			sub {
				if (!_account_epoch_ok($accId, $aid, $startEpoch)) {
					undef $nextChunk;
					return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid));
				}
				my $raw   = $_[0]->content;
				my $plain = _gunzip_payload($raw);
				if (!defined $plain) {
					undef $nextChunk;
					return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'user/episodes'));
				}

				my $trim = $plain;
				$trim =~ s/^\s+//;
				if ($trim =~ /^[\{\[]/) {
					my $d = eval { from_json($plain) };
					if (ref($d) ne 'HASH' || ref($d->{episodes}) ne 'ARRAY') {
						undef $nextChunk;
						return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'user/episodes'));
					}
					for my $e (@{ $d->{episodes} }) {
						my $ep = _parse_episode($e);
						next unless $ep && $ep->{uuid};
						$ep->{state_known} = 1;
						$resultMap{ $ep->{uuid} } = $ep;
					}
				} else {
					my $eps = _decode_episodes_response_pb($plain);
					if (!defined $eps) {
						undef $nextChunk;
						return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'user/episodes'));
					}
					for my $ep (@$eps) {
						$resultMap{ $ep->{uuid} } = $ep if $ep && $ep->{uuid};
					}
				}
				$nextChunk->($idx + 1);
			},
			sub {
				undef $nextChunk;
				$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0]));
			},
			0,
			$deadline,
			$startEpoch,
		);
	};

	$nextChunk->(0);
}

sub fetch_tab {
	my ($accId, $tab, $force, $ok, $fail, $retried, $deadline) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);
	$tab ||= 'in_progress';

	my $ckey = "$aid:$tab";
	my $startFetch = sub {
		my ($fOk, $fFail, $isBg) = @_;
		my $epochErr    = sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my $tabDeadline = (defined $deadline && $deadline > 0) ? $deadline : (Time::HiRes::time() + 12.5);

		if ($tab eq 'starred') {
			return _auth_request(
				$accId, 'POST',
				'https://api.pocketcasts.com/starred/list',
				[ 'Content-Type' => 'application/octet-stream' ],
				'',
				12,
				sub {
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my $plain = _gunzip_payload($_[0]->content);
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'unreadable response'))
						unless defined $plain;

					my @entries;
					my $trim = $plain;
					$trim =~ s/^\s+//;
					if ($trim =~ /^[\{\[]/) {
						my $d = eval { from_json($plain) };
						my $arr = ref($d) eq 'HASH'
							? (ref($d->{episodes}) eq 'ARRAY' ? $d->{episodes}
								: (ref($d->{starred}) eq 'ARRAY' ? $d->{starred} : undef))
							: undef;
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid JSON'))
							unless defined $arr;
						for my $e (@$arr) {
							return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'corrupt episode'))
								unless ref($e) eq 'HASH';
							my $eu = $e->{uuid} // '';
							my $pu = $e->{podcastUuid} // $e->{podcast_uuid} // $e->{podcast} // '';
							return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'corrupt episode uuid'))
								unless _is_valid_uuid($eu) && _is_valid_uuid($pu);
							my $smod = _parse_sync_timestamp_ms($e->{starredModified} // $e->{starred_modified}, 0);
							push @entries, { uuid => $eu, podcast_uuid => $pu, starred_modified => $smod };
						}
					} else {
						my $f = _pb_decode_fields($plain);
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid protobuf'))
							unless defined $f;
						for my $rawEp (@{ $f->{1} || [] }) {
							my $ef = _pb_decode_fields($rawEp);
							return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid protobuf episode'))
								unless defined $ef;
							my $eu = ($ef->{1} && @{$ef->{1}}) ? _pb_utf8($ef->{1}[-1]) : '';
							my $pu = ($ef->{2} && @{$ef->{2}}) ? _pb_utf8($ef->{2}[-1]) : '';
							return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid protobuf episode uuid'))
								unless _is_valid_uuid($eu) && _is_valid_uuid($pu);
							my $smod = ($ef->{7} && @{$ef->{7}} && $ef->{7}[-1] =~ /^\d+$/) ? 0 + $ef->{7}[-1] : 0;
							push @entries, { uuid => $eu, podcast_uuid => $pu, starred_modified => $smod };
						}
					}

					@entries = sort { ($b->{starred_modified} || 0) <=> ($a->{starred_modified} || 0) } @entries;
					return $fOk->([]) unless @entries;

					_fetch_episodes_by_uuids($accId, \@entries, sub {
						return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
						my ($map) = @_;
						my @items;
						my $found = 0;
						for my $ent (@entries) {
							my $ep = $map->{ $ent->{uuid} } or next;
							$found++;
							next if $ep->{no_meta};    # withdrawn by the publisher: no title and no audio left
							$ep->{starred}     = 1;
							$ep->{state_known} = 1;
							push @items, $ep;
						}
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'no matched episodes'))
							unless $found;
						$fOk->(\@items);
					}, sub {
						$fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $_[0]));
					}, $tabDeadline, $startEpoch);
				},
				sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $_[0])) },
				0,
				$tabDeadline,
				$startEpoch,
			);
		}

		if ($tab eq 'history') {
			my $histPayload = to_json({
				changes        => [],
				deviceTime     => _now_ms(),
				serverModified => 0,
				version        => 1,    # same as the official app
			});
			return _auth_request(
				$accId, 'POST',
				'https://api.pocketcasts.com/history/sync',
				[ 'Content-Type' => 'application/json' ],
				$histPayload,
				12,
				sub {
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my $d = _decode_json_response($_[0]->content);
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid JSON'))
						unless ref($d) eq 'HASH' && (ref($d->{changes}) eq 'ARRAY' || defined $d->{lastCleared} || defined $d->{serverModified});

					my $clearMs = 0;
					if (defined $d->{lastCleared}) {
						$clearMs = _parse_sync_timestamp_ms($d->{lastCleared}, 0);
					}
					for my $c (@{ $d->{changes} || [] }) {
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'corrupt history entry'))
							unless ref($c) eq 'HASH';
						if (int($c->{action} || 0) == 3) {
							my $mod = _parse_sync_timestamp_ms($c->{modifiedAt} // $c->{modified_at}, 0);
							$clearMs = $mod if $mod > $clearMs;
						}
					}

					my %latest;
					for my $c (@{ $d->{changes} || [] }) {
						my $act = int($c->{action} || 0);
						next if $act == 3;
						my $eu  = $c->{episode} // $c->{uuid} // '';
						my $pu  = $c->{podcast} // $c->{podcastUuid} // $c->{podcast_uuid} // '';
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'corrupt history uuid'))
							unless _is_valid_uuid($eu);
						my $mod = _parse_sync_timestamp_ms($c->{modifiedAt} // $c->{modified_at}, 0);
						if (!$latest{$eu} || $mod >= $latest{$eu}{modified}) {
							$latest{$eu} = {
								uuid         => $eu,
								podcast_uuid => $pu,
								action       => $act,
								modified     => $mod,
								title        => $c->{title},
								url          => $c->{url},
								published    => $c->{published},
							};
						}
					}

					my @kept = sort { ($b->{modified} || 0) <=> ($a->{modified} || 0) }
						grep { $_->{action} == 1 && $_->{modified} > $clearMs }
						values %latest;

					return $fOk->([]) unless @kept;

					my @pairs = grep { _is_valid_uuid($_->{podcast_uuid}) } @kept;
					my $finishHistory = sub {
						return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
						my ($map) = @_;
						$map = ref($map) eq 'HASH' ? $map : {};
						my @items;
						for my $ent (@kept) {
							my $ep;
							if (my $he = $map->{ $ent->{uuid} }) {
								$ep = { %$he };
								$ep->{title}     = $ent->{title}     if $ep->{no_title} && defined $ent->{title} && length $ent->{title};
								$ep->{url}       = $ent->{url}       if (!defined $ep->{url} || !length $ep->{url}) && _is_valid_audio_url($ent->{url});
								$ep->{published} = $ent->{published} if (!defined $ep->{published} || !length $ep->{published}) && defined $ent->{published} && length $ent->{published};
							} elsif ((defined $ent->{title} && length $ent->{title}) || _is_valid_audio_url($ent->{url})) {
								$ep = _parse_episode({
									uuid         => $ent->{uuid},
									podcast_uuid => $ent->{podcast_uuid},
									title        => $ent->{title},
									url          => $ent->{url},
									published    => $ent->{published},
								});
							}
							if ($ep) {
								$ep->{history_modified} = $ent->{modified};
								push @items, $ep;
							}
						}
						# Withdrawn episodes come without a podcast name: take it from the other rows or the subscriptions.
						my %podName = map { $_->{podcast_uuid} => $_->{podcast_title} } grep { !$_->{no_pod_title} } @items;
						my $fill = sub {
							for my $ep (grep { $_->{no_pod_title} } @items) {
								my $name = $podName{ $ep->{podcast_uuid} // '' } or next;
								$ep->{podcast_title} = $name;
								$ep->{no_pod_title}  = 0;
							}
						};
						$fill->();
						if (grep { $_->{no_pod_title} } @items) {
							my $done = sub {
								return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
								for my $p (@{ $_[0] || [] }) {
									$podName{ $p->{uuid} } //= $p->{title} if ref($p) eq 'HASH' && $p->{uuid} && $p->{title};
								}
								$fill->();
								$fOk->(\@items);
							};
							return fetch_tab($accId, 'subs', 0, $done, sub { $done->([]) }, 0, $tabDeadline);
						}
						$fOk->(\@items);
					};

					return $finishHistory->({}) unless @pairs;
					_fetch_episodes_by_uuids(
						$accId, \@pairs, $finishHistory,
						sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $_[0])) },
						$tabDeadline,
						$startEpoch,
					);
				},
				sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $_[0])) },
				0,
				$tabDeadline,
				$startEpoch,
			);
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

		_auth_request(
			$accId, 'POST',
			"https://api.pocketcasts.com$path",
			[ 'Content-Type' => 'application/json' ],
			to_json($payload),
			12,
			sub {
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				my $d = _decode_json_response($_[0]->content);
				if ($tab eq 'subs') {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid JSON'))
						unless ref($d) eq 'HASH' && ref($d->{podcasts}) eq 'ARRAY';
				} elsif ($tab eq 'up_next') {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid JSON'))
						unless ref($d) eq 'HASH' && (ref($d->{episodes}) eq 'ARRAY' || defined $d->{serverModified});
				} else {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'invalid JSON'))
						unless ref($d) eq 'HASH' && ref($d->{episodes}) eq 'ARRAY';
				}

				my @items;
				if ($tab eq 'subs') {
					for my $p (@{ $d->{podcasts} || [] }) {
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'corrupt podcast item'))
							unless ref($p) eq 'HASH' && _is_valid_uuid($p->{uuid});
						my $raw_img = _pod_jpg($p->{uuid});
						push @items, {
							uuid      => $p->{uuid},
							title     => $p->{title}  || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
							author    => $p->{author} || '',
							raw_cover => $raw_img,
							image     => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
							# Place from drag and drop in the Pocket Casts app, left out when missing.
							(defined $p->{sortPosition} && $p->{sortPosition} =~ /^-?\d+$/ ? (sort_position => int($p->{sortPosition})) : ()),
						};
					}
					return $fOk->(\@items);
				}

				my %syncMap;
				for my $s (@{ $d->{episodeSync} || [] }) {
					$syncMap{ $s->{uuid} } = $s if ref($s) eq 'HASH' && $s->{uuid};
				}
				# Enrich Up Next podcast titles from cached subscriptions when /up_next/list omits podcastTitle.
				my %subsTitles;
				if ($tab eq 'up_next' && $listCache{"$aid:subs"} && ref($listCache{"$aid:subs"}{value}) eq 'ARRAY') {
					for my $sp (@{ $listCache{"$aid:subs"}{value} }) {
						$subsTitles{ $sp->{uuid} } = $sp->{title} if ref($sp) eq 'HASH' && $sp->{uuid} && $sp->{title};
					}
				}
				for my $e (@{ $d->{episodes} || [] }) {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, 'corrupt episode item'))
						unless ref($e) eq 'HASH' && _is_valid_uuid($e->{uuid});
					my $puuid = $e->{podcastUuid} || $e->{podcast_uuid} || $e->{podcast} || '';
					my $podTitleFallback = ($tab eq 'up_next' && $puuid && $subsTitles{$puuid}) ? $subsTitles{$puuid} : undef;
					my $ep = _parse_episode($e, $podTitleFallback);
					next unless $ep && $ep->{url};
					if (my $sy = $syncMap{ $ep->{uuid} }) {
						$ep->{pos}         = int($sy->{playedUpTo}    || $ep->{pos});
						$ep->{status}      = int($sy->{playingStatus} || $ep->{status});
						$ep->{starred}     = $sy->{starred} ? 1 : 0   if exists $sy->{starred};
						$ep->{archived}    = $sy->{isDeleted} ? 1 : 0 if exists $sy->{isDeleted};
						$ep->{archived}    = $sy->{archived} ? 1 : 0  if !exists $sy->{isDeleted} && exists $sy->{archived};
						$ep->{state_known} = 1 if exists $sy->{starred} || exists $sy->{playingStatus} || exists $sy->{isDeleted} || exists $sy->{archived};
					}
					$ep->{starred}  = $ep->{starred}  ? 1 : 0;
					$ep->{archived} = $ep->{archived} ? 1 : 0;
					push @items, $ep;
				}

				if ($tab eq 'up_next' && @items) {
					my @pairs = map { { uuid => $_->{uuid}, podcast_uuid => $_->{podcast_uuid} } }
						grep { _is_valid_uuid($_->{uuid}) && _is_valid_uuid($_->{podcast_uuid}) } @items;
					if (@pairs) {
						return _fetch_episodes_by_uuids(
							$accId, \@pairs,
							sub {
								return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
								my ($map) = @_;
								my $genericPod = _tr('PLUGIN_TRMPOCKETCASTS_PODCAST');
								for my $ep (@items) {
									my $he = $map->{ $ep->{uuid} } or next;
									$ep->{podcast_title} = $he->{podcast_title} if defined $he->{podcast_title} && length $he->{podcast_title} && $he->{podcast_title} ne $genericPod;
									$ep->{title}         = $he->{title}         if (!defined $ep->{title} || !length $ep->{title}) && defined $he->{title} && length $he->{title};
									$ep->{published}     = $he->{published}     if (!defined $ep->{published} || !length $ep->{published}) && defined $he->{published} && length $he->{published};
									$ep->{duration}      = $he->{duration}      if ($he->{duration} || 0) > 0;
									$ep->{file_type}     = $he->{file_type}     if defined $he->{file_type} && length $he->{file_type};
									$ep->{season}        = $he->{season}        if $he->{season};
									$ep->{number}        = $he->{number}        if $he->{number};
									$ep->{episode_type}  = $he->{episode_type}  if defined $he->{episode_type} && length $he->{episode_type};
									$ep->{pos}           = $he->{pos};
									$ep->{status}        = $he->{status};
									$ep->{starred}       = $he->{starred}  ? 1 : 0;
									$ep->{archived}      = $he->{archived} ? 1 : 0;
									$ep->{state_known}   = 1;
								}
								$fOk->(\@items);
							},
							sub {
								return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
								my $prior = $listCache{$ckey};
								my $hasPriorHydrated = ($prior && ref($prior->{value}) eq 'ARRAY'
									&& (grep { ref($_) eq 'HASH' && $_->{state_known} } @{ $prior->{value} })) ? 1 : 0;
								if ($isBg || $hasPriorHydrated) {
									return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $_[0]));
								}
								# Graceful fallback to /up_next/list items when /user/episodes fails on cold fetch.
								$fOk->(\@items);
							},
							$tabDeadline,
							$startEpoch,
						);
					}
				}

				$fOk->(\@items);
			},
			sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_API_TAB', $tab, $_[0])) },
			0,
			$tabDeadline,
			$startEpoch,
		);
	};

	_swr_fetch(
		\%listCache, $ckey, $LIST_CACHE_MAX, $LIST_CACHE_TTL,
		$aid, "tab:$ckey", ($force ? 1 : 0),
		$startFetch,
		sub { $ok->($_[0], $acc) },
		$fail,
	);
}

# Smart «Neste episode» for Fortsett-flisa: Up Next først, ellers Påbegynt, ellers Nye utgivelser
# Episoder med status 3 (ferdig spilt) hoppes over.
sub _unplayed { return [ grep { int($_->{status} || 0) != 3 } @{ $_[0] || [] } ] }

sub resume_episode {
	my ($accId, $ok, $fail) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);
	my $deadline   = Time::HiRes::time() + 13.5;
	my $done = 0;
	my $timer;
	my $finishOk = sub {
		my ($ep, $curAcc) = @_;
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		if (ref($ep) eq 'HASH' && !$ep->{state_known}) {
			$ep = { %$ep, pos_unverified => 1 };
		}
		$ok->($ep, $curAcc);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	my $abortIfChanged = sub {
		return 0 if _account_epoch_ok($accId, $aid, $startEpoch);
		$finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid));
		return 1;
	};
	$timer = Slim::Utils::Timers::setTimer(
		undef,
		$deadline,
		sub {
			return if $done++;
			undef $timer;
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		},
	);

	# What was listened to last comes first, then Up Next, then new episodes.
	fetch_tab($accId, 'in_progress', 1, sub {
		return if $done || $abortIfChanged->();
		my ($un, $curAcc) = @_;
		$un = _unplayed($un);
		return $finishOk->($un->[0], $curAcc) if @$un;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'))
			if ($deadline - Time::HiRes::time()) <= 0;
		fetch_tab($accId, 'up_next', 1, sub {
			return if $done || $abortIfChanged->();
			my ($ip) = @_;
			$ip = _unplayed($ip);
			return $finishOk->($ip->[0], $curAcc) if @$ip;
			return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'))
				if ($deadline - Time::HiRes::time()) <= 0;
			fetch_tab($accId, 'new_releases', 1, sub {
				return if $done || $abortIfChanged->();
				my ($nr) = @_;
				$nr = _unplayed($nr);
				return @$nr ? $finishOk->($nr->[0], $curAcc) : $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_EPISODES_FOUND'));
			}, $finishFail, 0, $deadline);
		}, $finishFail, 0, $deadline);
	}, $finishFail, 0, $deadline);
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
	return _lru_put(
		\%podCache, $key,
		{ time => _now(), value => { meta => $meta, episodes => $episodes } },
		$POD_CACHE_MAX,
	);
}

sub _pod_cache_get {
	my ($key) = @_;
	my $entry = _lru_get(\%podCache, $key) or return undef;
	if ((_now() - ($entry->{time} || 0)) >= $POD_CACHE_TTL) {
		return undef;
	}
	return $entry->{value};
}

sub _pod_not_found_is_fresh {
	my ($key) = @_;
	my $entry = _lru_get(\%podNotFoundCache, $key) or return 0;
	if ((_now() - ($entry->{time} || 0)) >= $POD_CACHE_TTL) {
		delete $podNotFoundCache{$key};
		return 0;
	}
	return 1;
}

# Fetch per-podcast user sync state (playedUpTo, playingStatus, starred, isDeleted).
sub _fetch_user_podcast_sync {
	my ($accId, $podUuid, $cb, $deadline, $expectedEpoch) = @_;
	my $acc = (defined $accId && length $accId) ? get_account($accId) : undef;
	return $cb->({}, 0) unless $acc;
	my $aid   = $acc->{id} || $accId || 'default';
	my $epoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return $cb->({}, 0) unless _account_epoch_ok($accId, $aid, $epoch);
	my $timeout = _remaining_budget($deadline, 8);
	return $cb->({}, 0) if defined $deadline && $timeout <= 0;
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/podcast/episodes',
		[ 'Content-Type' => 'application/json' ],
		to_json({ uuid => $podUuid }),
		$timeout,
		sub {
			return $cb->({}, 0) unless _account_epoch_ok($accId, $aid, $epoch);
			my $d = _decode_json_response($_[0]->content);
			my %syncMap;
			my $syncOk = 0;
			if (ref($d) eq 'HASH' && ref($d->{episodes}) eq 'ARRAY') {
				$syncOk = 1;
				for my $s (@{ $d->{episodes} }) {
					$syncMap{ $s->{uuid} } = $s if ref($s) eq 'HASH' && $s->{uuid};
				}
			}
			$cb->(\%syncMap, $syncOk);
		},
		sub { $cb->({}, 0) },
		0,
		$deadline,
		$epoch,
	);
}

sub _apply_episode_sync {
	my ($ep, $sy) = @_;
	return unless ref($ep) eq 'HASH' && ref($sy) eq 'HASH';
	$ep->{pos}         = int($sy->{playedUpTo})    if defined $sy->{playedUpTo};
	$ep->{status}      = int($sy->{playingStatus}) if defined $sy->{playingStatus};
	$ep->{starred}     = $sy->{starred} ? 1 : 0    if exists $sy->{starred};
	$ep->{archived}    = $sy->{isDeleted} ? 1 : 0  if exists $sy->{isDeleted};
	$ep->{state_known} = 1;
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
		_timed_simple_http(
			'POST',
			'https://podcast-api.pocketcasts.com/mobile/podcast/episode/search',
			[
				'Accept-Encoding' => 'identity',
				'Content-Type'    => 'application/json',
				'User-Agent'      => $UA,
			],
			to_json({ podcastuuid => $meta->{uuid}, searchterm => $q }),
			10,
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
		);
		return;
	}

	$emit->(undef);
}

sub podcast_episodes {
	my ($accId, $podUuid, $ok, $fail, $opts) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID')) unless _is_valid_uuid($podUuid);
	$opts = ref($opts) eq 'HASH' ? $opts : {};

	my $aid        = (defined $accId && length $accId) ? $accId : '_anon';
	my $startEpoch = ($aid eq '_anon') ? 0 : account_epoch($aid);
	my $ckey       = "$aid:$podUuid";

	my $startFetch = sub {
		my ($fOk, $fFail, $isBg) = @_;
		my $epochErr    = sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my $podDeadline = Time::HiRes::time() + 12.5;
		_timed_simple_http(
			'GET',
			"https://podcast-api.pocketcasts.com/mobile/podcast/full/$podUuid",
			[
				'Accept-Encoding' => 'identity',
				'User-Agent'      => $UA,
			],
			undef,
			12,
			sub {
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				my $d = _decode_json_response($_[0]->content);
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', 'invalid JSON'))
					unless ref($d) eq 'HASH' && (ref($d->{podcast}) eq 'HASH' || exists $d->{episodes});
				my $p = ref($d->{podcast}) eq 'HASH' ? $d->{podcast} : $d;
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', 'invalid episodes array'))
					unless ref($p->{episodes}) eq 'ARRAY';

				my $ptitle = $p->{title} || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST');
				my $desc   = $p->{description};
				if (!defined $desc || !length $desc) {
					$desc = _strip_html($p->{description_html} || '');
				}
				my $showType    = $p->{show_type} || 'episodic';
				my $defaultSort = lc($showType) eq 'serial' ? 'oldest' : 'newest';
				my $rawImg      = _pod_jpg($podUuid);
				my $proxiedImg  = $rawImg ? Slim::Web::ImageProxy::proxiedImage($rawImg) : undef;

				my $afterParse = sub {
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my ($epsRef) = @_;
					my $meta = {
						uuid              => $podUuid,
						title             => $ptitle,
						author            => $p->{author} || '',
						description       => $desc || '',
						category          => $p->{category} || '',
						episode_frequency => $p->{episode_frequency} || '',
						show_type         => $showType,
						raw_cover         => $rawImg,
						image             => $proxiedImg,
						subscribed        => 0,
						default_sort      => $defaultSort,
					};

					_fetch_user_podcast_sync($accId, $podUuid, sub {
						return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
						my ($syncMap, $syncOk) = @_;
						if ($aid ne '_anon' && get_account($accId) && !$syncOk) {
							my $prior = $podCache{$ckey};
							my $priorKnown = (
								$prior
								&& ref($prior->{value}) eq 'HASH'
								&& ref($prior->{value}{episodes}) eq 'ARRAY'
								&& @{ $prior->{value}{episodes} }
								&& !grep { !$_->{state_known} } @{ $prior->{value}{episodes} }
							) ? 1 : 0;
							if ($isBg || $priorKnown) {
								return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', 'sync failed'));
							}
						}
						if (ref($syncMap) eq 'HASH' && %$syncMap) {
							for my $ep (@$epsRef) {
								if (my $sy = $syncMap->{ $ep->{uuid} }) {
									_apply_episode_sync($ep, $sy);
								}
							}
						}
						if ($syncOk) {
							$_->{state_known} = 1 for @$epsRef;
						}
						_get_subs_set($accId, sub {
							return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
							my ($subsSet) = @_;
							$meta->{subscribed} = ($subsSet && $subsSet->{$podUuid}) ? 1 : 0;
							$fOk->({ meta => $meta, episodes => $epsRef });
						});
					}, $podDeadline, $startEpoch);
				};

				my $rawEps   = $p->{episodes};
				my $totalRaw = scalar(@$rawEps);
				my @eps;
				if ($totalRaw <= 600) {
					for my $e (@$rawEps) {
						return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', 'corrupt episode item'))
							unless ref($e) eq 'HASH' && _is_valid_uuid($e->{uuid});
						my $ep = _parse_episode($e, $ptitle, $podUuid, $rawImg, $proxiedImg);
						push @eps, $ep if $ep && $ep->{uuid};
					}
					return $afterParse->(\@eps);
				}

				# Parse large feeds in chunks of 600 per tick to keep event-loop stalls small.
				my $chunkSize = 600;
				my $idx       = 0;
				my $parseStep;
				$parseStep = sub {
					if (!_account_epoch_ok($accId, $aid, $startEpoch)) {
						undef $parseStep;
						return $epochErr->();
					}
					my $end = $idx + $chunkSize - 1;
					$end = $totalRaw - 1 if $end >= $totalRaw;
					for (my $i = $idx; $i <= $end; $i++) {
						my $e = $rawEps->[$i];
						if (ref($e) ne 'HASH' || !_is_valid_uuid($e->{uuid})) {
							undef $parseStep;
							return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', 'corrupt episode item'));
						}
						my $ep = _parse_episode($e, $ptitle, $podUuid, $rawImg, $proxiedImg);
						push @eps, $ep if $ep && $ep->{uuid};
					}
					$idx = $end + 1;
					if ($idx >= $totalRaw) {
						undef $parseStep;
						return $afterParse->(\@eps);
					}
					Slim::Utils::Timers::setTimer(undef, Time::HiRes::time(), $parseStep);
				};
				$parseStep->();
			},
			sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', $_[1])) },
		);
	};

	_swr_fetch(
		\%podCache, $ckey, $POD_CACHE_MAX, $POD_CACHE_TTL,
		$aid, "pod:$ckey", ($opts->{force} ? 1 : 0),
		$startFetch,
		sub { _finish_podcast_episodes($_[0], $opts, $ok) },
		$fail,
	);
}

sub resolve_episode {
	my ($accId, $podUuid, $epUuid, $hintEp, $ok, $fail, $deadlineArg, $expectedEpoch) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless _is_valid_uuid($podUuid) && _is_valid_uuid($epUuid);

	my $aid        = (defined $accId && length $accId) ? $accId : '_anon';
	my $startEpoch = ($aid eq '_anon') ? 0 : (defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid));
	my $hint       = ref($hintEp) eq 'HASH' ? $hintEp : {};
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
		unless _account_epoch_ok($accId, $aid, $startEpoch);
	my $deadline = (defined $deadlineArg && $deadlineArg > 0) ? $deadlineArg : (Time::HiRes::time() + 12.5);

	my $done = 0;
	my $timer;
	my $pendingEp;
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		undef $pendingEp;
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		undef $pendingEp;
		$fail->(@_);
	};
	my $abortIfChanged = sub {
		return 0 if _account_epoch_ok($accId, $aid, $startEpoch);
		$finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid));
		return 1;
	};
	$timer = Slim::Utils::Timers::setTimer(
		undef,
		$deadline,
		sub {
			return if $done++;
			undef $timer;
			my $ep = $pendingEp;
			undef $pendingEp;
			if (!_account_epoch_ok($accId, $aid, $startEpoch)) {
				return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid));
			}
			if (ref($ep) eq 'HASH' && _is_valid_audio_url($ep->{url})) {
				$ep->{pos_unverified} = 1 unless $hint && $hint->{has_explicit_start};
				return $ok->($ep);
			}
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		},
	);

	my $finalize = sub {
		my ($ep) = @_;
		return if $done || $abortIfChanged->();
		# Lookup failed: use the audio URL from the list the episode was picked from.
		$ep = { %$hint } if !(ref($ep) eq 'HASH' && _is_valid_audio_url($ep->{url})) && _is_valid_audio_url($hint->{url});
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_MISSING_AUDIO_URL'))
			unless ref($ep) eq 'HASH' && _is_valid_audio_url($ep->{url});

		# Explicit chapter or start position override always wins over account sync.
		if ($hint && $hint->{has_explicit_start}) {
			$ep->{pos}            = int($hint->{explicit_pos} || 0);
			$ep->{pos_unverified} = 0;
			return $finishOk->($ep);
		}

		# Always ask for the saved position: a listed one may be old, and playing from it
		# would overwrite newer progress from the phone.
		if (defined $accId && length $accId && get_account($accId)) {
			$pendingEp = $ep;
			my $syncCap = _remaining_budget($deadline, 8);
			if ($syncCap <= 0) {
				$ep->{pos_unverified} = 1;
				return $finishOk->($ep);
			}
			my $syncDeadline = Time::HiRes::time() + $syncCap;
			return _fetch_user_podcast_sync($accId, $podUuid, sub {
				return if $done || $abortIfChanged->();
				my ($syncMap, $syncOk) = @_;
				if ($syncOk) {
					$ep->{pos_unverified} = 0;
					if (ref($syncMap) eq 'HASH' && $syncMap->{$epUuid}) {
						_apply_episode_sync($ep, $syncMap->{$epUuid});
						$ep->{pos} = 0 if int($ep->{status} || 0) == 3;
					} else {
						$ep->{pos} = 0;
					}
				} else {
					# Position lookup failed or timed out: still start playback, marked unverified.
					$ep->{pos_unverified} = 1;
				}
				$finishOk->($ep);
			}, $syncDeadline, $startEpoch);
		}
		$finishOk->($ep);
	};

	# 1. Check fresh podcast cache first.
	if (my $cached = _pod_cache_get("$aid:$podUuid")) {
		for my $e (@{ $cached->{episodes} || [] }) {
			if ($e->{uuid} eq $epUuid && _is_valid_audio_url($e->{url})) {
				return $finalize->({ %$e });
			}
		}
	}

	# 2. If caller already supplied a valid audio URL, skip findbyepisode / episode/url lookups.
	if ($hint && _is_valid_audio_url($hint->{url})) {
		return $finalize->({ %$hint });
	}

	my $fallback_url_lookup = sub {
		my ($ep) = @_;
		return if $done || $abortIfChanged->();
		my $urlTimeout = _remaining_budget($deadline, 4);
		return $finalize->(undef) if $urlTimeout <= 0;
		_timed_simple_http(
			'GET',
			"https://podcast-api.pocketcasts.com/mobile/episode/url/$podUuid/$epUuid",
			[
				'Accept-Encoding' => 'identity',
				'User-Agent'      => $UA,
			],
			undef,
			$urlTimeout,
			sub {
				return if $done || $abortIfChanged->();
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
		);
	};

	# 2. Fetch episode metadata via findbyepisode.
	my $findTimeout = _remaining_budget($deadline, 6);
	return $finalize->(undef) if $findTimeout <= 0;
	_timed_simple_http(
		'GET',
		"https://podcast-api.pocketcasts.com/mobile/podcast/findbyepisode/$podUuid/$epUuid",
		[
			'Accept-Encoding' => 'identity',
			'User-Agent'      => $UA,
		],
		undef,
		$findTimeout,
		sub {
			return if $done || $abortIfChanged->();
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

	my $searchDeadline = Time::HiRes::time() + 12.5;
	_timed_simple_http(
		'POST',
		'https://podcast-api.pocketcasts.com/v2/search/combined',
		[
			'Accept-Encoding' => 'identity',
			'Content-Type'    => 'application/json',
			'User-Agent'      => $UA,
		],
		to_json({ term => $term }),
		10,
		sub {
			my $d = _decode_json_response($_[0]->content);
			$d = {} unless ref($d) eq 'HASH';
			# The server answers { results => [ { type => 'podcast' | 'episode' | 'network' | ... } ] }.
			my @results = grep { ref($_) eq 'HASH' } @{ ref($d->{results}) eq 'ARRAY' ? $d->{results} : [] };
			my $rawPods = [ grep { ($_->{type} || '') eq 'podcast' } @results ];
			my $rawEps  = [ grep { ($_->{type} || '') eq 'episode' } @results ];

			if ($type eq 'episodes' && !@$rawEps) {
				my $fbTimeout = _remaining_budget($searchDeadline, 6);
				return $finish->($rawPods, $rawEps) if $fbTimeout <= 0;
				return _timed_simple_http(
					'POST',
					'https://podcast-api.pocketcasts.com/episode/search',
					[
						'Accept-Encoding' => 'identity',
						'Content-Type'    => 'application/json',
						'User-Agent'      => $UA,
					],
					to_json({ term => $term }),
					$fbTimeout,
					sub {
						my $ed = _decode_json_response($_[0]->content);
						my $fallbackEps = (ref($ed) eq 'HASH' && ref($ed->{episodes}) eq 'ARRAY') ? $ed->{episodes} : [];
						$finish->($rawPods, $fallbackEps);
					},
					sub { $finish->($rawPods, $rawEps) },
				);
			}

			$finish->($rawPods, $rawEps);
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
	);
}

sub _fetch_discover_static {
	my ($aid, $force, $ok, $fail) = @_;
	$aid = '_anon' unless defined $aid && length $aid;
	$force = $force ? 1 : 0;

	my $fetchContent = sub {
		my ($fOk, $fFail) = @_;
		_timed_simple_http(
			'GET',
			'https://static.pocketcasts.com/discover/android/content_v3.json',
			[
				'Accept-Encoding' => 'identity',
				'User-Agent'      => $UA,
			],
			undef,
			12,
			sub {
				my $d = _decode_json_response($_[0]->content);
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'Invalid discover index JSON'))
					unless ref($d) eq 'HASH';
				$fOk->($d);
			},
			sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
		);
	};

	my $fetchCats = sub {
		my ($fOk, $fFail) = @_;
		_timed_simple_http(
			'GET',
			'https://static.pocketcasts.com/discover/json/categories_v2.json',
			[
				'Accept-Encoding' => 'identity',
				'User-Agent'      => $UA,
			],
			undef,
			12,
			sub {
				my $cats = _decode_json_response($_[0]->content);
				my $list = ref($cats) eq 'ARRAY' ? $cats
					: (ref($cats) eq 'HASH' && ref($cats->{categories}) eq 'ARRAY') ? $cats->{categories}
					: undef;
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'Invalid discover categories JSON'))
					unless ref($list) eq 'ARRAY';
				my @valid = grep {
					ref($_) eq 'HASH' && ((defined $_->{name} && length $_->{name}) || defined $_->{id})
				} @$list;
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'Empty discover categories'))
					unless @valid;
				$fOk->(\@valid);
			},
			sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[1])) },
		);
	};

	_swr_fetch(
		\%discoverStaticCache, "$aid:content", $DISCOVER_STATIC_CACHE_MAX, $DISCOVER_TTL,
		$aid, "disc_static:$aid:content", $force,
		$fetchContent,
		sub {
			my ($contentData) = @_;
			_swr_fetch(
				\%discoverStaticCache, "$aid:cats", $DISCOVER_STATIC_CACHE_MAX, $DISCOVER_TTL,
				$aid, "disc_static:$aid:cats", $force,
				$fetchCats,
				sub { $ok->($contentData, $_[0]) },
				$fail,
			);
		},
		$fail,
	);
}

my %DISCOVER_REGIONS_NO = (
	at     => [ 'PLUGIN_TRMPOCKETCASTS_REG_AT',     'Østerrike' ],
	au     => [ 'PLUGIN_TRMPOCKETCASTS_REG_AU',     'Australia' ],
	be     => [ 'PLUGIN_TRMPOCKETCASTS_REG_BE',     'Belgia' ],
	br     => [ 'PLUGIN_TRMPOCKETCASTS_REG_BR',     'Brasil' ],
	ca     => [ 'PLUGIN_TRMPOCKETCASTS_REG_CA',     'Canada' ],
	ch     => [ 'PLUGIN_TRMPOCKETCASTS_REG_CH',     'Sveits' ],
	cn     => [ 'PLUGIN_TRMPOCKETCASTS_REG_CN',     'Kina' ],
	cz     => [ 'PLUGIN_TRMPOCKETCASTS_REG_CZ',     'Tsjekkia' ],
	de     => [ 'PLUGIN_TRMPOCKETCASTS_REG_DE',     'Tyskland' ],
	dk     => [ 'PLUGIN_TRMPOCKETCASTS_REG_DK',     'Danmark' ],
	es     => [ 'PLUGIN_TRMPOCKETCASTS_REG_ES',     'Spania' ],
	fi     => [ 'PLUGIN_TRMPOCKETCASTS_REG_FI',     'Finland' ],
	fr     => [ 'PLUGIN_TRMPOCKETCASTS_REG_FR',     'Frankrike' ],
	gb     => [ 'PLUGIN_TRMPOCKETCASTS_REG_GB',     'Storbritannia' ],
	global => [ 'PLUGIN_TRMPOCKETCASTS_REG_GLOBAL', 'Hele verden' ],
	hk     => [ 'PLUGIN_TRMPOCKETCASTS_REG_HK',     'Hongkong' ],
	ie     => [ 'PLUGIN_TRMPOCKETCASTS_REG_IE',     'Irland' ],
	il     => [ 'PLUGIN_TRMPOCKETCASTS_REG_IL',     'Israel' ],
	in     => [ 'PLUGIN_TRMPOCKETCASTS_REG_IN',     'India' ],
	it     => [ 'PLUGIN_TRMPOCKETCASTS_REG_IT',     'Italia' ],
	jp     => [ 'PLUGIN_TRMPOCKETCASTS_REG_JP',     'Japan' ],
	kr     => [ 'PLUGIN_TRMPOCKETCASTS_REG_KR',     'Sør-Korea' ],
	mx     => [ 'PLUGIN_TRMPOCKETCASTS_REG_MX',     'Mexico' ],
	nl     => [ 'PLUGIN_TRMPOCKETCASTS_REG_NL',     'Nederland' ],
	no     => [ 'PLUGIN_TRMPOCKETCASTS_REG_NO',     'Norge' ],
	nz     => [ 'PLUGIN_TRMPOCKETCASTS_REG_NZ',     'New Zealand' ],
	ph     => [ 'PLUGIN_TRMPOCKETCASTS_REG_PH',     'Filippinene' ],
	pl     => [ 'PLUGIN_TRMPOCKETCASTS_REG_PL',     'Polen' ],
	pt     => [ 'PLUGIN_TRMPOCKETCASTS_REG_PT',     'Portugal' ],
	ru     => [ 'PLUGIN_TRMPOCKETCASTS_REG_RU',     'Russland' ],
	sa     => [ 'PLUGIN_TRMPOCKETCASTS_REG_SA',     'Saudi-Arabia' ],
	se     => [ 'PLUGIN_TRMPOCKETCASTS_REG_SE',     'Sverige' ],
	sg     => [ 'PLUGIN_TRMPOCKETCASTS_REG_SG',     'Singapore' ],
	tr     => [ 'PLUGIN_TRMPOCKETCASTS_REG_TR',     'Tyrkia' ],
	tw     => [ 'PLUGIN_TRMPOCKETCASTS_REG_TW',     'Taiwan' ],
	ua     => [ 'PLUGIN_TRMPOCKETCASTS_REG_UA',     'Ukraina' ],
	us     => [ 'PLUGIN_TRMPOCKETCASTS_REG_US',     'USA' ],
	za     => [ 'PLUGIN_TRMPOCKETCASTS_REG_ZA',     'Sør-Afrika' ],
);

my %DISCOVER_REGION_NAME_TO_CODE = (
	'austria'        => 'at',
	'australia'      => 'au',
	'belgium'        => 'be',
	'brazil'         => 'br',
	'canada'         => 'ca',
	'switzerland'    => 'ch',
	'china'          => 'cn',
	'czechia'        => 'cz',
	'czech republic' => 'cz',
	'germany'        => 'de',
	'denmark'        => 'dk',
	'spain'          => 'es',
	'finland'        => 'fi',
	'france'         => 'fr',
	'united kingdom' => 'gb',
	'uk'             => 'gb',
	'worldwide'      => 'global',
	'global'         => 'global',
	'hong kong'      => 'hk',
	'ireland'        => 'ie',
	'israel'         => 'il',
	'india'          => 'in',
	'italy'          => 'it',
	'japan'          => 'jp',
	'south korea'    => 'kr',
	'mexico'         => 'mx',
	'netherlands'    => 'nl',
	'norway'         => 'no',
	'new zealand'    => 'nz',
	'philippines'    => 'ph',
	'poland'         => 'pl',
	'portugal'       => 'pt',
	'russia'         => 'ru',
	'saudi arabia'   => 'sa',
	'sweden'         => 'se',
	'singapore'      => 'sg',
	'turkey'         => 'tr',
	'türkiye'        => 'tr',
	'taiwan'         => 'tw',
	'ukraine'        => 'ua',
	'united states'  => 'us',
	'usa'            => 'us',
	'south africa'   => 'za',
);

my %DISCOVER_CATEGORIES_NO = (
	'arts'                    => [ 'PLUGIN_TRMPOCKETCASTS_CAT_ARTS',        'Kunst' ],
	'business'                => [ 'PLUGIN_TRMPOCKETCASTS_CAT_BUSINESS',    'Næringsliv' ],
	'comedy'                  => [ 'PLUGIN_TRMPOCKETCASTS_CAT_COMEDY',      'Humor' ],
	'education'               => [ 'PLUGIN_TRMPOCKETCASTS_CAT_EDUCATION',   'Utdanning' ],
	'leisure'                 => [ 'PLUGIN_TRMPOCKETCASTS_CAT_LEISURE',     'Fritid' ],
	'government'              => [ 'PLUGIN_TRMPOCKETCASTS_CAT_GOVERNMENT',  'Myndigheter' ],
	'health & fitness'        => [ 'PLUGIN_TRMPOCKETCASTS_CAT_HEALTH',      'Helse og trening' ],
	'health'                  => [ 'PLUGIN_TRMPOCKETCASTS_CAT_HEALTH',      'Helse og trening' ],
	'kids & family'           => [ 'PLUGIN_TRMPOCKETCASTS_CAT_KIDS_FAMILY', 'Barn og familie' ],
	'family'                  => [ 'PLUGIN_TRMPOCKETCASTS_CAT_KIDS_FAMILY', 'Barn og familie' ],
	'music'                   => [ 'PLUGIN_TRMPOCKETCASTS_CAT_MUSIC',       'Musikk' ],
	'news'                    => [ 'PLUGIN_TRMPOCKETCASTS_CAT_NEWS',        'Nyheter' ],
	'religion & spirituality' => [ 'PLUGIN_TRMPOCKETCASTS_CAT_RELIGION',    'Religion og livssyn' ],
	'spirituality'            => [ 'PLUGIN_TRMPOCKETCASTS_CAT_RELIGION',    'Religion og livssyn' ],
	'science'                 => [ 'PLUGIN_TRMPOCKETCASTS_CAT_SCIENCE',     'Vitenskap' ],
	'society & culture'       => [ 'PLUGIN_TRMPOCKETCASTS_CAT_SOCIETY',     'Samfunn og kultur' ],
	'culture'                 => [ 'PLUGIN_TRMPOCKETCASTS_CAT_SOCIETY',     'Samfunn og kultur' ],
	'sports'                  => [ 'PLUGIN_TRMPOCKETCASTS_CAT_SPORTS',      'Sport' ],
	'technology'              => [ 'PLUGIN_TRMPOCKETCASTS_CAT_TECHNOLOGY',  'Teknologi' ],
	'tv & film'               => [ 'PLUGIN_TRMPOCKETCASTS_CAT_TV_FILM',     'TV og film' ],
	'fiction'                 => [ 'PLUGIN_TRMPOCKETCASTS_CAT_FICTION',     'Fiksjon' ],
	'history'                 => [ 'PLUGIN_TRMPOCKETCASTS_CAT_HISTORY',     'Historie' ],
	'true crime'              => [ 'PLUGIN_TRMPOCKETCASTS_CAT_TRUE_CRIME',  'Krim' ],
);

my %DISCOVER_HEADINGS_NO = (
	'featured'              => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_FEATURED',          'Utvalgte' ],
	'featured podcasts'     => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_FEATURED',          'Utvalgte' ],
	'trending'              => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_TRENDING',          'Trender' ],
	'popular'               => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_POPULAR',           'Populært' ],
	'staff picks'           => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_STAFF_PICKS',       'Redaksjonens utvalgte' ],
	'you might like'        => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_YOU_MIGHT_LIKE',    'Du vil kanskje like' ],
	'browse by category'    => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_CATEGORIES',        'Kategorier' ],
	'categories'            => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_CATEGORIES',        'Kategorier' ],
	'networks'              => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_NETWORKS',          'Podkastnettverk' ],
	'podcast networks'      => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_NETWORKS',          'Podkastnettverk' ],
	'new & noteworthy'      => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_NEW_NOTEWORTHY',    'Nytt og verdt å høre' ],
	'featured episodes'     => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_FEATURED_EPISODES', 'Utvalgte episoder' ],
	'fresh episodes'        => [ 'PLUGIN_TRMPOCKETCASTS_DISCOVER_FEATURED_EPISODES', 'Utvalgte episoder' ],
);

sub _tr_lang {
	my ($lang, $tok, $fallbackNo, @args) = @_;
	my $l = uc($lang // 'EN');
	$l = ($l =~ /^N[OB]/) ? 'NO' : 'EN';
	# Lyrion's string functions follow the server language and take sprintf arguments, not a language.
	my $s = ($l eq 'NO' && defined $fallbackNo) ? $fallbackNo : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub _localize_discover_region {
	my ($lang, $code, $rawName) = @_;
	$rawName = defined $rawName ? $rawName : '';
	my $l = uc($lang // 'EN');
	return $rawName unless $l =~ /^N[OB]/;

	my $lcCode = lc($code // '');
	$lcCode =~ s/^\s+|\s+$//g;
	my $entry = $lcCode ? $DISCOVER_REGIONS_NO{$lcCode} : undef;

	if (!$entry && length $rawName) {
		my $lcName = lc($rawName);
		$lcName =~ s/^\s+|\s+$//g;
		my $mappedCode = $DISCOVER_REGION_NAME_TO_CODE{$lcName};
		$entry = $DISCOVER_REGIONS_NO{$mappedCode} if $mappedCode;
	}

	return $entry ? _tr_lang('NO', $entry->[0], $entry->[1]) : $rawName;
}

sub _localize_discover_category {
	my ($lang, $rawName) = @_;
	$rawName = defined $rawName ? $rawName : '';
	my $l = uc($lang // 'EN');
	return $rawName unless $l =~ /^N[OB]/;

	my $k = lc($rawName);
	$k =~ s/^\s+|\s+$//g;
	my $entry = $DISCOVER_CATEGORIES_NO{$k};
	return $entry ? _tr_lang('NO', $entry->[0], $entry->[1]) : $rawName;
}

sub _localize_discover_title {
	my ($lang, $rawTitle, $regionCode, $regionName) = @_;
	$rawTitle = defined $rawTitle ? $rawTitle : '';
	my $l = uc($lang // 'EN');

	if ($l !~ /^N[OB]/) {
		my $out = $rawTitle;
		$out =~ s/\[regionCode\]/$regionCode/gi if defined $regionCode;
		$out =~ s/\[regionName\]/$regionName/gi if defined $regionName;
		return $out;
	}

	my $t = $rawTitle;
	$t =~ s/^\s+|\s+$//g;
	my $tlc = lc($t);

	if (my $fixed = $DISCOVER_HEADINGS_NO{$tlc}) {
		return _tr_lang('NO', $fixed->[0], $fixed->[1]);
	}

	if ($t =~ /^Popular\s+in\s+\[regionName\]$/i) {
		my $locReg = _localize_discover_region('NO', $regionCode, $regionName);
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_POPULAR_IN', 'Populært i %s', $locReg);
	}
	if ($t =~ /^Popular\s+in\s+(.+)$/i) {
		my $regPart = $1;
		my $matchCode = (defined($regionName) && lc($regPart) eq lc($regionName)) ? $regionCode : '';
		my $locReg = _localize_discover_region('NO', $matchCode, $regPart);
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_POPULAR_IN', 'Populært i %s', $locReg);
	}
	if ($t =~ /^Top\s+(\d+)\s+of\s+(\d{4})$/i) {
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_TOP_OF', 'Topp %s i %s', $1, $2);
	}
	if ($t =~ /^Top\s+(\d+)$/i) {
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_TOP_N', 'Topp %s', $1);
	}
	if ($t =~ /^Best\s+of\s+(\d{4})$/i) {
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_BEST_OF', 'Det beste fra %s', $1);
	}
	if ($t =~ /^Loved\s+by\s+listeners\s+of\s+(.+)$/i) {
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_LOVED_BY_X', 'Likt av lyttere av %s', $1);
	}
	if ($t =~ /^Because\s+you\s+like\s+(.+)$/i) {
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_BECAUSE_YOU_LIKE_X', 'Fordi du liker %s', $1);
	}
	if ($t =~ /^Most\s+Popular\s+in\s+(.+)$/i) {
		my $locCat = _localize_discover_category('NO', $1);
		return _tr_lang('NO', 'PLUGIN_TRMPOCKETCASTS_DISCOVER_MOST_POPULAR_IN', 'Mest populært i %s', $locCat);
	}

	my $fallback = $rawTitle;
	if (defined $regionCode) {
		$fallback =~ s/\[regionCode\]/$regionCode/gi;
	}
	if (defined $regionName) {
		my $locReg = _localize_discover_region('NO', $regionCode, $regionName);
		$fallback =~ s/\[regionName\]/$locReg/gi;
	}
	return $fallback;
}

sub discover_index {
	my ($accId, $opts, $ok, $fail) = @_;
	$opts = ref($opts) eq 'HASH' ? $opts : {};

	my $lang = uc($opts->{lang} || 'EN');
	$lang    = ($lang =~ /^N[OB]/) ? 'NO' : 'EN';
	my $acc        = (defined $accId && length $accId) ? get_account($accId) : undef;
	my $isLoggedIn = $acc ? 1 : 0;
	my $aid        = $acc ? ($acc->{id} || $accId) : '_anon';

	my $savedRegion = (defined $accId && length $accId) ? $prefs->get("discover_region_$accId") : undef;
	my $reqRegion   = lc($opts->{region} || $savedRegion || ($lang eq 'NO' ? 'no' : 'us'));
	$reqRegion = 'us' unless $reqRegion =~ /^[a-z]{2,5}$/;

	if ($opts->{save_region} && defined $accId && length $accId && $reqRegion =~ /^[a-z]{2,5}$/) {
		$prefs->set("discover_region_$accId", $reqRegion);
	}

	my $idxKey = "$aid:$reqRegion:$lang";
	my $force  = $opts->{force} ? 1 : 0;

	my $registerAndEmit = sub {
		my ($idxData) = @_;
		if (ref($idxData->{sources}) eq 'HASH') {
			for my $sid (keys %{ $idxData->{sources} }) {
				my $se = $idxData->{sources}{$sid};
				next unless ref($se) eq 'HASH';
				_lru_put(\%discoverSources, "$aid:$sid", { %$se }, $DISCOVER_SOURCES_MAX);
			}
		}
		$ok->({
			region      => $idxData->{region},
			region_name => $idxData->{region_name},
			regions     => $idxData->{regions},
			sections    => $idxData->{sections},
			categories  => $idxData->{categories},
		});
	};

	my $startFetch = sub {
		my ($fOk, $fFail, $isBg) = @_;
		_fetch_discover_static($aid, ($isBg || $force) ? 1 : 0, sub {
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

			my $region = $reqRegion;
			if ($region !~ /^[a-z]{2,5}$/ || (%regionsMap && !$regionsMap{$region})) {
				$region = $regionsMap{us} ? 'us' : ($regionsMap{no} ? 'no' : ((sort keys %regionsMap)[0] || 'us'));
			}

			if ($opts->{save_region} && defined $accId && length $accId && $region =~ /^[a-z]{2,5}$/) {
				$prefs->set("discover_region_$accId", $region);
			}

			my $rawRname = ($regionsMap{$region} && $regionsMap{$region}{name}) ? $regionsMap{$region}{name} : uc($region);
			my $rname    = _localize_discover_region($lang, $region, $rawRname);
			my @regions  = sort { lc($a->{name}) cmp lc($b->{name}) }
				map { { code => $_->{code}, name => _localize_discover_region($lang, $_->{code}, $_->{name}) } }
				values %regionsMap;

			my %localSources;
			my @sectionSlots;
			my @pendingFetches;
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
				$src =~ s/\[regionName\]/$rawRname/gi;
				next unless _is_allowed_discover_url($src);

				my $isAuth = ($row->{authenticated} || $src =~ m{^https://api\.pocketcasts\.com/}i) ? 1 : 0;
				next if !$isLoggedIn && $isAuth;

				my $rawTitle = $row->{title} || 'Discover';
				my $needsPodName = (
					($row->{summary_style} // '') eq 'large_list_with_podcast'
					|| $rawTitle =~ /^(?:Loved\s+by\s+listeners\s+of|Because\s+you\s+like)\s*$/i
				) ? 1 : 0;
				next if !$isLoggedIn && $needsPodName;

				$secIdx++;
				my $rawId = defined $row->{id} && length $row->{id} ? $row->{id} : "row$secIdx";
				$rawId =~ s/[^a-zA-Z0-9_-]/_/g;
				my $sourceId = "sec:$rawId:$region";

				my $sourceEntry = {
					url           => $src,
					title         => $rawTitle,
					region        => $region,
					region_name   => $rawRname,
					authenticated => $isAuth,
					is_category   => 0,
				};
				$localSources{$sourceId} = $sourceEntry;

				my $slot = {
					source_id     => $sourceId,
					id            => $rawId,
					raw_title     => $rawTitle,
					title         => _localize_discover_title($lang, $rawTitle, $region, $rawRname),
					type          => $row->{type} || 'podcast_list',
					url           => $src,
					authenticated => $isAuth,
					needs_pod     => $needsPodName,
					hidden        => 0,
				};
				push @sectionSlots, $slot;

				if ($isLoggedIn && ($isAuth || $needsPodName)) {
					push @pendingFetches, $slot;
				}
			}

			my @categories;
			my $catIdx = 0;
			for my $cat (@{ $catsRaw || [] }) {
				next unless ref($cat) eq 'HASH';
				$catIdx++;
				my $catId      = defined $cat->{id} ? $cat->{id} : $catIdx;
				my $rawCatName = $cat->{name} || "Category $catId";
				my $catName    = _localize_discover_category($lang, $rawCatName);

				my $url = $cat->{source};
				if (defined $url && length $url) {
					$url =~ s/\[regionCode\]/$region/gi;
					$url =~ s/\[regionName\]/$rawRname/gi;
				}
				if (!_is_allowed_discover_url($url)) {
					my $slug = lc($rawCatName);
					$slug =~ s/&/and/g;
					$slug =~ s/[^a-z0-9]+/-/g;
					$slug =~ s/^-+|-+$//g;
					$slug ||= $catId;
					$url = "https://lists.pocketcasts.com/category-$slug-$region.json";
				}
				next unless _is_allowed_discover_url($url);

				my $sourceId = "cat:$catId:$region";
				$localSources{$sourceId} = {
					url           => $url,
					title         => $rawCatName,
					region        => $region,
					region_name   => $rawRname,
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

			my %priorSecIds;
			if ($isBg && $discoverIndexCache{$idxKey} && ref($discoverIndexCache{$idxKey}{value}) eq 'HASH') {
				for my $ps (@{ $discoverIndexCache{$idxKey}{value}{sections} || [] }) {
					$priorSecIds{ $ps->{id} } = 1 if ref($ps) eq 'HASH' && defined $ps->{id};
				}
			}

			my $bgAuthErr;
			my $emitIndex = sub {
				if ($isBg && defined $bgAuthErr) {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $bgAuthErr));
				}
				my @sections;
				for my $slot (@sectionSlots) {
					next if $slot->{hidden};
					push @sections, {
						source_id => $slot->{source_id},
						id        => $slot->{id},
						title     => $slot->{title},
						type      => $slot->{type},
					};
				}
				$fOk->({
					region      => $region,
					region_name => $rname,
					regions     => \@regions,
					sections    => \@sections,
					categories  => \@categories,
					sources     => \%localSources,
				});
			};

			return $emitIndex->() unless @pendingFetches;

			my $remaining = scalar(@pendingFetches);
			my $applyFeed = sub {
				my ($slot, $feed) = @_;
				if (ref($feed) ne 'HASH' || ref($feed->{podcasts}) ne 'ARRAY' || !@{ $feed->{podcasts} }) {
					$slot->{hidden} = 1;
					return;
				}
				if ($slot->{needs_pod}) {
					my $rawTitle = $slot->{raw_title};
					my $podName  = '';
					if (defined $feed->{title} && length $feed->{title} && lc($feed->{title}) ne lc($rawTitle)) {
						$podName = $feed->{title};
					} elsif (defined $feed->{subtitle} && length $feed->{subtitle} && lc($feed->{subtitle}) ne lc($rawTitle)) {
						$podName = $feed->{subtitle};
					}
					$podName =~ s/^\s+|\s+$//g;
					if (!length $podName) {
						$slot->{hidden} = 1;
						return;
					}
					my $effectiveRawTitle = "$rawTitle $podName";
					if ($localSources{ $slot->{source_id} }) {
						$localSources{ $slot->{source_id} }{resolved_title} = $effectiveRawTitle;
					}
					$slot->{title} = _localize_discover_title($lang, $effectiveRawTitle, $region, $rawRname);
				}
			};

			my $doneOne = sub {
				$remaining--;
				$emitIndex->() if $remaining <= 0;
			};

			my $now = _now();
			for my $slot (@pendingFetches) {
				my $fKey = "$aid:$slot->{url}";
				my $cached = (!$isBg && !$force) ? _lru_get(\%discoverAuthFeedCache, $fKey) : undef;
				if ($cached && ($now - ($cached->{time} || 0)) < $DISCOVER_AUTH_FEED_TTL) {
					$applyFeed->($slot, $cached->{value});
					$doneOne->();
					next;
				}

				my $onFeedHttp = sub {
					my ($resp) = @_;
					my $feed = _decode_json_response($resp->content);
					if (ref($feed) eq 'HASH' && ref($feed->{podcasts}) eq 'ARRAY' && @{ $feed->{podcasts} }) {
						_lru_put(\%discoverAuthFeedCache, $fKey, { time => _now(), value => $feed }, $DISCOVER_AUTH_FEED_MAX);
						$applyFeed->($slot, $feed);
					} else {
						$slot->{hidden} = 1;
					}
					$doneOne->();
				};
				my $onFeedErr = sub {
					my ($err) = @_;
					$err = '' unless defined $err;
					if ($isBg && $slot->{authenticated} && $priorSecIds{ $slot->{id} } && $err !~ /\b404\b/) {
						$bgAuthErr = $err || 'recommendation fetch failed';
					}
					$slot->{hidden} = 1;
					$doneOne->();
				};

				if ($slot->{authenticated}) {
					_auth_request($accId, 'GET', $slot->{url}, [], undef, 6, $onFeedHttp, $onFeedErr);
				} else {
					_timed_simple_http(
						'GET',
						$slot->{url},
						[
							'Accept-Encoding' => 'identity',
							'User-Agent'      => $UA,
						],
						undef,
						6,
						$onFeedHttp,
						sub { $onFeedErr->($_[1]) },
					);
				}
			}
		}, $fFail);
	};

	_swr_fetch(
		\%discoverIndexCache, $idxKey, $DISCOVER_INDEX_CACHE_MAX, $DISCOVER_TTL,
		$aid, "disc_idx:$idxKey", $force,
		$startFetch,
		$registerAndEmit,
		$fail,
	);
}

sub _fetch_discover_list_entry {
	my ($accId, $entry, $url, $offset, $limit, $lang, $ok, $fail, $retriedUs, $force) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless _is_allowed_discover_url($url);

	my $acc = (defined $accId && length $accId) ? get_account($accId) : undef;
	my $aid = $acc ? ($acc->{id} || $accId) : '_anon';

	my $onData = sub {
		my ($d) = @_;
		$d = {} unless ref($d) eq 'HASH';

		my $rawTitle;
		if (
			defined $d->{subtitle}
			&& $d->{subtitle} =~ /^(?:Loved\s+by\s+listeners\s+of|Because\s+you\s+like)\s*$/i
			&& defined $d->{title}
			&& length $d->{title}
		) {
			$rawTitle = "$d->{subtitle} $d->{title}";
		} elsif (defined $entry->{resolved_title} && length $entry->{resolved_title}) {
			$rawTitle = $entry->{resolved_title};
		} else {
			$rawTitle = $d->{title} || $entry->{title} || '';
		}

		my $title;
		if ($entry->{is_category}) {
			$title = _localize_discover_category($lang, $rawTitle);
			if ($title eq $rawTitle) {
				$title = _localize_discover_title($lang, $rawTitle, $entry->{region}, $entry->{region_name});
			}
		} else {
			$title = _localize_discover_title($lang, $rawTitle, $entry->{region}, $entry->{region_name});
		}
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

	my $isAuth  = ($entry->{authenticated} || $url =~ m{^https://api\.pocketcasts\.com/}i) ? 1 : 0;
	my $softTtl = $isAuth ? $DISCOVER_AUTH_FEED_TTL : $DISCOVER_TTL;
	my $fKey    = "$aid:$url";

	my $startFetch = sub {
		my ($fOk, $fFail) = @_;
		my $onSuccess = sub {
			my ($httpResp) = @_;
			my $d = _decode_json_response($httpResp->content);
			return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'invalid discover feed'))
				unless ref($d) eq 'HASH' && (ref($d->{podcasts}) eq 'ARRAY' || ref($d->{episodes}) eq 'ARRAY');
			if (ref($d->{podcasts}) eq 'ARRAY') {
				for my $p (@{ $d->{podcasts} }) {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'corrupt discover podcast'))
						unless ref($p) eq 'HASH' && _is_valid_uuid($p->{uuid});
				}
			}
			if (ref($d->{episodes}) eq 'ARRAY') {
				for my $e (@{ $d->{episodes} }) {
					return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'corrupt discover episode'))
						unless ref($e) eq 'HASH' && _is_valid_uuid($e->{uuid});
				}
			}
			$fOk->($d);
		};

		my $onError = sub {
			my ($err) = @_;
			$err = '' unless defined $err;
			$fFail->($err);
		};

		if ($url =~ m{^https://api\.pocketcasts\.com/}i) {
			return _auth_request($accId, 'GET', $url, [], undef, 12, $onSuccess, $onError);
		}

		_timed_simple_http(
			'GET',
			$url,
			[
				'Accept-Encoding' => 'identity',
				'User-Agent'      => $UA,
			],
			undef,
			12,
			$onSuccess,
			sub { $onError->($_[1]) },
		);
	};

	my $onFail = sub {
		my ($err) = @_;
		$err = '' unless defined $err;
		# Automatic fallback to 'us' on 404 for regional category feeds.
		if (!$retriedUs && $err =~ /\b404\b/ && $url =~ m{([-_])([a-z]{2,5})\.json$}i && lc($2) ne 'us') {
			my $usUrl = $url;
			$usUrl =~ s{([-_])[a-z]{2,5}\.json$}{${1}us.json}i;
			if (_is_allowed_discover_url($usUrl)) {
				return _fetch_discover_list_entry($accId, $entry, $usUrl, $offset, $limit, $lang, $ok, $fail, 1, $force);
			}
		}
		$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $err));
	};

	_swr_fetch(
		\%discoverAuthFeedCache, $fKey, $DISCOVER_AUTH_FEED_MAX, $softTtl,
		$aid, "disc_feed:$fKey", ($force ? 1 : 0),
		$startFetch,
		$onData,
		$onFail,
	);
}

sub discover_list {
	my ($accId, $sourceId, $opts, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless defined $sourceId && length $sourceId;
	$opts = ref($opts) eq 'HASH' ? $opts : {};

	my $lang = uc($opts->{lang} || 'EN');
	$lang    = ($lang =~ /^N[OB]/) ? 'NO' : 'EN';
	my $acc  = (defined $accId && length $accId) ? get_account($accId) : undef;
	my $aid  = $acc ? ($acc->{id} || $accId) : '_anon';

	my $offset = int($opts->{offset} || 0);
	$offset = 0 if $offset < 0;
	my $limit  = (defined $opts->{limit} && $opts->{limit} =~ /^\d+$/ && $opts->{limit} > 0) ? int($opts->{limit}) : 30;
	$limit = 100 if $limit > 100;
	my $force  = $opts->{force} ? 1 : 0;

	my $entry = _lru_get(\%discoverSources, "$aid:$sourceId") || _lru_get(\%discoverSources, $sourceId);
	if ($entry) {
		return _fetch_discover_list_entry($accId, $entry, $entry->{url}, $offset, $limit, $lang, $ok, $fail, 0, $force);
	}

	# Populate %discoverSources if cache is cold, then resolve strictly via allowlist map.
	my $inferredRegion = $opts->{region};
	if (!$inferredRegion && $sourceId =~ /:([a-z]{2,5})$/i) {
		$inferredRegion = lc($1);
	}
	discover_index($accId, { region => $inferredRegion, lang => $lang }, sub {
		my $resolved = _lru_get(\%discoverSources, "$aid:$sourceId") || _lru_get(\%discoverSources, $sourceId)
			or return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL'));
		_fetch_discover_list_entry($accId, $resolved, $resolved->{url}, $offset, $limit, $lang, $ok, $fail, 0, $force);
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

sub _pb_bool_value {
	my ($val) = @_;
	return $val ? "\x08\x01" : '';
}

sub _pb_int_value {
	my ($val) = @_;
	return '' unless defined $val && $val > 0;
	return _pb_field_varint(1, $val);
}

sub _pb_string_value {
	my ($str) = @_;
	return '' unless defined $str && length $str;
	return _pb_field_bytes(1, $str);
}

sub _pb_enc_timestamp {
	my ($val) = @_;
	return '' unless defined $val && length $val;
	my $sec = 0;
	if ($val =~ /^\d+$/) {
		$sec = $val >= 10_000_000_000 ? int($val / 1000) : int($val);
	} elsif ($val =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z$/i) {
		my $t = eval { timegm($6, $5, $4, $3, $2 - 1, $1) };
		$sec = int($t) if defined $t;
	}
	return '' unless $sec > 0;
	return _pb_field_varint(1, $sec);
}

# Strict bounds-checked pure-Perl Protobuf decoder (wire types 0, 1, 2, 5 only).
sub _pb_decode_varint {
	my ($bytes, $posRef, $len) = @_;
	my $val   = 0;
	my $mult  = 1;
	my $count = 0;
	while ($$posRef < $len) {
		my $b = ord(substr($bytes, $$posRef, 1));
		$$posRef++;
		$count++;
		return undef if $count > 10;
		return undef if $count == 10 && ($b & 0x80);
		$val += ($b & 0x7f) * $mult;
		return $val unless ($b & 0x80);
		$mult *= 128;
	}
	return undef;
}

sub _pb_decode_fields {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my $raw = $bytes;
	utf8::encode($raw) if utf8::is_utf8($raw);
	my $len = length($raw);
	return {} if $len == 0;

	my %fields;
	my $pos = 0;
	while ($pos < $len) {
		my $tag = _pb_decode_varint($raw, \$pos, $len);
		return undef unless defined $tag;
		my $fieldNum = int($tag / 8);
		my $wireType = int($tag - ($fieldNum * 8));
		return undef if $fieldNum <= 0;

		my $val;
		if ($wireType == 0) {
			$val = _pb_decode_varint($raw, \$pos, $len);
			return undef unless defined $val;
		} elsif ($wireType == 1) {
			return undef if $pos + 8 > $len;
			$val = substr($raw, $pos, 8);
			$pos += 8;
		} elsif ($wireType == 2) {
			my $blen = _pb_decode_varint($raw, \$pos, $len);
			return undef unless defined $blen && $blen >= 0 && ($pos + $blen) <= $len;
			$val = substr($raw, $pos, $blen);
			$pos += $blen;
		} elsif ($wireType == 5) {
			return undef if $pos + 4 > $len;
			$val = substr($raw, $pos, 4);
			$pos += 4;
		} else {
			return undef;
		}
		push @{ $fields{$fieldNum} }, $val;
	}
	return \%fields;
}

sub _pb_utf8 {
	my ($raw) = @_;
	return '' unless defined $raw;
	my $s = $raw;
	utf8::decode($s);
	return $s;
}

sub _pb_dec_bool {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my $f = _pb_decode_fields($bytes);
	return undef unless defined $f;
	return ($f->{1} && @{$f->{1}} && $f->{1}[-1]) ? 1 : 0;
}

sub _pb_dec_int {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my $f = _pb_decode_fields($bytes);
	return undef unless defined $f;
	return ($f->{1} && @{$f->{1}}) ? $f->{1}[-1] : 0;
}

sub _pb_dec_str {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my $f = _pb_decode_fields($bytes);
	return undef unless defined $f;
	my $s = ($f->{1} && @{$f->{1}}) ? $f->{1}[-1] : '';
	utf8::decode($s);
	return $s;
}

sub _pb_dec_timestamp_iso {
	my ($bytes) = @_;
	return '' unless defined $bytes && length $bytes;
	my $f = _pb_decode_fields($bytes);
	return undef unless defined $f;
	my $sec = ($f->{1} && @{$f->{1}}) ? int($f->{1}[-1]) : 0;
	return '' unless $sec > 0;
	my ($s, $mi, $h, $d, $mo, $y) = gmtime($sec);
	return sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $y + 1900, $mo + 1, $d, $h, $mi, $s);
}

sub _now_ms {
	# 32/64-bit-safe millisecond timestamp (IEEE-754 NV holds exact integer ms).
	return 0 + sprintf('%.0f', Time::HiRes::time() * 1000);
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

# Encode SyncUpdateRequest for a SyncUserEpisode record (matching sync_api.proto).
sub _encode_sync_episode_protobuf {
	my ($nowMs, $lastSyncMs, $deviceId, $podUuid, $epUuid, $changes) = @_;
	$deviceId = 'rallarmekk-lyrion' unless defined $deviceId && length $deviceId;
	$changes  = ref($changes) eq 'HASH' ? $changes : {};

	my $epMsg = '';
	# field 1: string uuid
	$epMsg .= _pb_field_bytes(1, $epUuid);
	# field 2: string podcast_uuid
	$epMsg .= _pb_field_bytes(2, $podUuid);

	# field 3: BoolValue is_deleted + field 4: Int64Value is_deleted_modified
	# Set when archived is explicitly defined, or when unplaying (unplaying unarchives).
	if (defined $changes->{archived}) {
		my $isDeleted = $changes->{archived} ? 1 : 0;
		$epMsg .= _pb_field_bytes(3, _pb_bool_value($isDeleted));
		$epMsg .= _pb_field_bytes(4, _pb_int_value($nowMs));
	} elsif (defined $changes->{played} && !$changes->{played}) {
		$epMsg .= _pb_field_bytes(3, _pb_bool_value(0));
		$epMsg .= _pb_field_bytes(4, _pb_int_value($nowMs));
	}

	# field 5: Int64Value duration + field 6: Int64Value duration_modified
	if (defined $changes->{played} && defined $changes->{duration} && $changes->{duration} > 0) {
		$epMsg .= _pb_field_bytes(5, _pb_int_value(int($changes->{duration})));
		$epMsg .= _pb_field_bytes(6, _pb_int_value($nowMs));
	}

	# field 7: Int32Value playing_status + field 8: Int64Value playing_status_modified
	if (defined $changes->{played}) {
		my $playingStatus = $changes->{played} ? 3 : 1;
		$epMsg .= _pb_field_bytes(7, _pb_int_value($playingStatus));
		$epMsg .= _pb_field_bytes(8, _pb_int_value($nowMs));
	}

	# field 9: Int64Value played_up_to (0) + field 10: Int64Value played_up_to_modified
	if (defined $changes->{played} && !$changes->{played}) {
		$epMsg .= _pb_field_bytes(9,  _pb_int_value(0));
		$epMsg .= _pb_field_bytes(10, _pb_int_value($nowMs));
	}

	# field 11: BoolValue starred + field 12: Int64Value starred_modified
	if (defined $changes->{starred}) {
		my $starred = $changes->{starred} ? 1 : 0;
		$epMsg .= _pb_field_bytes(11, _pb_bool_value($starred));
		$epMsg .= _pb_field_bytes(12, _pb_int_value($nowMs));
	}

	# Record { field 2: episode (SyncUserEpisode, tag 0x12) }
	my $record = _pb_field_bytes(2, $epMsg);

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
		return $val < 10_000_000_000 ? ($val * 1000) : (0 + $val);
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
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);
	$subscribe     = $subscribe ? 1 : 0;

	my $deadline = Time::HiRes::time() + 13.0;
	my $done = 0;
	my $timer;
	my $mutationSent = 0;
	my $invalidateOnWrite = sub {
		_bump_mutation_gen($aid);
		delete $listCache{$_} for grep { /^\Q$aid\E:/ } keys %listCache;
		_invalidate_library_caches($aid);
		delete $podCache{"$aid:$podUuid"};
	};
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	$timer = Slim::Utils::Timers::setTimer(
		undef,
		$deadline,
		sub {
			return if $done++;
			undef $timer;
			$invalidateOnWrite->() if $mutationSent && _account_epoch_ok($accId, $aid, $startEpoch);
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		},
	);

	my $nowMs = _now_ms();

	my $sendSyncUpdate = sub {
		my ($lastSyncMs) = @_;
		return if $done;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
			unless _account_epoch_ok($accId, $aid, $startEpoch);
		my $syncTimeout = _remaining_budget($deadline, 8);
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if $syncTimeout <= 0;
		my $protoBody = _encode_sync_podcast_protobuf($nowMs, $lastSyncMs, 'rallarmekk-lyrion', $podUuid, $subscribe);
		$mutationSent = 1;
		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/user/sync/update',
			[ 'Content-Type' => 'application/octet-stream' ],
			$protoBody,
			$syncTimeout,
			sub {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
					unless _account_epoch_ok($accId, $aid, $startEpoch);
				_bump_mutation_gen($aid);
				delete $listCache{$_} for grep { /^\Q$aid\E:/ } keys %listCache;
				_invalidate_library_caches($aid);
				if (my $cached = $podCache{"$aid:$podUuid"}) {
					$cached->{value}{meta}{subscribed} = $subscribe
						if ref($cached->{value}) eq 'HASH' && ref($cached->{value}{meta}) eq 'HASH';
				}
				$finishOk->({ ok => 1, uuid => $podUuid, subscribed => $subscribe });
			},
			sub {
				$invalidateOnWrite->() if _account_epoch_ok($accId, $aid, $startEpoch);
				$finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0]));
			},
			0,
			$deadline,
			$startEpoch,
		);
	};

	# Fetch last_sync_at first; fall back to $nowMs on error.
	my $lsaTimeout = _remaining_budget($deadline, 4);
	return $sendSyncUpdate->($nowMs) if $lsaTimeout <= 0;
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/last_sync_at',
		[ 'Content-Type' => 'application/json' ],
		to_json({ v => 1, m => 'Pocket Casts' }),
		$lsaTimeout,
		sub {
			my $d = _decode_json_response($_[0]->content);
			my $rawTs = ref($d) eq 'HASH' ? ($d->{lastSyncAt} // $d->{last_sync_at} // $d->{lastModified}) : undef;
			my $lastSyncMs = _parse_sync_timestamp_ms($rawTs, $nowMs);
			$sendSyncUpdate->($lastSyncMs);
		},
		sub { $sendSyncUpdate->($nowMs) },
		0,
		$deadline,
		$startEpoch,
	);
}

# Up Next episode fields. Empty values are left out, since the service parses "published" as a date.
sub _up_next_fields {
	my ($e) = @_;
	my %f = map { $_ => $e->{$_} } grep { defined $e->{$_} && length $e->{$_} } qw(uuid title url podcast published);
	delete $f{published} unless ($f{published} // '') =~ /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d/;
	return \%f;
}

# Mutate Up Next queue (play_next, play_last, remove, move, reorder, clear).
sub up_next_mutate {
	my ($accId, $op, $params, $ok, $fail, $deadlineArg, $expectedEpoch) = @_;
	$op     = defined $op ? lc($op) : '';
	$params = ref($params) eq 'HASH' ? $params : {};

	my %validOps = map { $_ => 1 } qw(play_next play_last remove move reorder clear);
	return $fail->("Invalid Up Next operation: $op") unless $validOps{$op};

	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
		unless _account_epoch_ok($accId, $aid, $startEpoch);

	my $epUuid  = $params->{uuid} // '';
	my $podUuid = $params->{podcast} // $params->{podcast_uuid} // '';

	if ($op eq 'play_next' || $op eq 'play_last') {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
			unless _is_valid_uuid($epUuid) && _is_valid_uuid($podUuid);
	} elsif ($op eq 'remove' || $op eq 'move') {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
			unless _is_valid_uuid($epUuid);
	} elsif ($op eq 'reorder') {
		return $fail->('Missing uuids list for reorder')
			unless ref($params->{uuids}) eq 'ARRAY';
	}

	my $deadline = (defined $deadlineArg && $deadlineArg > 0) ? $deadlineArg : (Time::HiRes::time() + 13.0);
	my $done = 0;
	my $timer;
	my $mutationSent = 0;
	my $invalidateUpNext = sub {
		_bump_mutation_gen($aid);
		delete $listCache{"$aid:up_next"};
	};
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	my $epochErr = sub { $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
	$timer = Slim::Utils::Timers::setTimer(
		undef,
		$deadline,
		sub {
			return if $done++;
			undef $timer;
			$invalidateUpNext->() if $mutationSent && _account_epoch_ok($accId, $aid, $startEpoch);
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		},
	);

	my $postSync = sub {
		my ($serverMod, $change, $newCount, $onSynced) = @_;
		return if $done;
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my $syncTimeout = _remaining_budget($deadline, 8);
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if $syncTimeout <= 0;
		my $nowMs = _now_ms();
		$change->{modified} = $nowMs;
		my $payload = {
			deviceTime => $nowMs,
			version    => '2',
			upNext     => {
				serverModified => $serverMod,
				changes        => [ $change ],
			},
		};
		my $onDone = sub {
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
			$invalidateUpNext->();
			return $onSynced->() if ref($onSynced) eq 'CODE';
			$finishOk->({ ok => 1, op => $op, count => $newCount });
		};
		$mutationSent = 1;
		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/up_next/sync',
			[ 'Content-Type' => 'application/json' ],
			to_json($payload),
			$syncTimeout,
			sub { $onDone->() },
			sub {
				my $err = $_[0] // '';
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				# Pocket Casts returns HTTP 304 Not Modified on no-op Up Next syncs; treat as success.
				return $onDone->() if $err =~ /\b304\b/;
				$invalidateUpNext->();
				$finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $err));
			},
			0,
			$deadline,
			$startEpoch,
		);
	};

	# Fetch current Up Next list to get serverModified and current episodes.
	my $listTimeout = _remaining_budget($deadline, 8);
	return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if $listTimeout <= 0;
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/up_next/list',
		[ 'Content-Type' => 'application/json' ],
		to_json({ version => 2, model => 'webplayer', serverModified => 0, showPlayStatus => JSON::XS::true }),
		$listTimeout,
		sub {
			return if $done;
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
			my $d = _decode_json_response($_[0]->content);
			# Without a readable queue a "replace" change could wipe it, so stop here.
			return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'up_next/list'))
				unless ref($d) eq 'HASH' && (ref($d->{episodes}) eq 'ARRAY' || defined $d->{serverModified});
			my $rawSm     = $d->{serverModified};
			my $serverMod = (defined $rawSm && $rawSm =~ /^\d+$/) ? (0 + $rawSm) : 0;

			my @curEps;
			for my $e (@{ $d->{episodes} || [] }) {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'up_next/list corrupt episode'))
					unless ref($e) eq 'HASH' && defined $e->{uuid} && length $e->{uuid};
				push @curEps, _up_next_fields({
					uuid      => $e->{uuid},
					title     => $e->{title},
					url       => $e->{url},
					podcast   => $e->{podcast} // $e->{podcastUuid} // $e->{podcast_uuid},
					published => $e->{published} // $e->{published_date},
				});
			}

			# Nothing to clear or remove: do not touch the account.
			return $finishOk->({ ok => 1, op => $op, count => 0 })
				if !@curEps && $op =~ /^(?:clear|remove)$/;
			return $finishFail->('Cannot reorder empty Up Next queue')
				if !@curEps && $op eq 'reorder';
			return $finishOk->({ ok => 1, op => $op, count => scalar(@curEps) })
				if $params->{only_if_present} && !grep { $_->{uuid} eq $epUuid } @curEps;

			my $nowMs = _now_ms();

			if ($op eq 'play_next' || $op eq 'play_last') {
				my $title     = defined $params->{title}     ? $params->{title}     : '';
				my $url       = _is_valid_audio_url($params->{url}) ? $params->{url} : '';
				my $published = defined $params->{published} ? $params->{published} : '';

				# Fill only missing static metadata from caches; never trust cached account state.
				if (my $cached = _pod_cache_get("$aid:$podUuid")) {
					for my $ce (@{ $cached->{episodes} || [] }) {
						if ($ce->{uuid} eq $epUuid) {
							$title     = $ce->{title}     if !length($title)     && defined $ce->{title};
							$url       = $ce->{url}       if !length($url)       && defined $ce->{url};
							$published = $ce->{published} if !length($published) && defined $ce->{published};
							last;
						}
					}
				}

				if (!length($url) || !length($title) || !length($published)) {
					for my $t ('in_progress', 'new_releases', 'starred', 'history', 'up_next') {
						my $lc = $listCache{"$aid:$t"} or next;
						for my $ce (@{ $lc->{value} || [] }) {
							next unless ref($ce) eq 'HASH' && ($ce->{uuid} || '') eq $epUuid;
							$title     = $ce->{title}     if !length($title)     && defined $ce->{title};
							$url       = $ce->{url}       if !length($url)       && defined $ce->{url};
							$published = $ce->{published} if !length($published) && defined $ce->{published};
							last;
						}
					}
				}

				my $alreadyIn = grep { $_->{uuid} eq $epUuid } @curEps;
				my $newCount  = $alreadyIn ? scalar(@curEps) : (scalar(@curEps) + 1);
				my $action    = ($op eq 'play_next') ? 2 : 3;

				my $sendAdd = sub {
					my ($t, $u, $pub, $liveOk, $liveSt, $liveArch) = @_;
					return if $done;
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my $change = _up_next_fields({
						uuid      => $epUuid,
						podcast   => $podUuid,
						title     => $t,
						url       => $u,
						published => $pub,
					});
					$change->{action}   = $action;
					$change->{modified} = $nowMs;
					$postSync->($serverMod, $change, $newCount, sub {
						return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
						my $noReset = sub { $finishOk->({ ok => 1, op => $op, count => $newCount, unplayed_reset => 0 }) };
						return $noReset->() unless $liveOk;
						my $needUnplay = (defined $liveSt && int($liveSt) == 3) ? 1 : 0;
						my %stChanges;
						$stChanges{played}   = 0 if $needUnplay;
						$stChanges{archived} = 0 if $liveArch;
						return $noReset->() unless %stChanges;
						my $stCap = _remaining_budget($deadline, 4);
						return $noReset->() if $stCap <= 0.2;
						set_episode_state(
							$accId, $podUuid, $epUuid, \%stChanges,
							sub { $finishOk->({ ok => 1, op => $op, count => $newCount, unplayed_reset => $needUnplay }) },
							$noReset,
							Time::HiRes::time() + $stCap,
							$startEpoch,
						);
					});
				};

				my $maybeResolveAndSend = sub {
					my ($t, $u, $pub, $liveOk, $liveSt, $liveArch) = @_;
					return if $done;
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					if (!length($u) || !length($t)) {
						my $resCap = _remaining_budget($deadline, 4);
						return $sendAdd->($t, $u, $pub, $liveOk, $liveSt, $liveArch) if $resCap <= 0.2;
						return resolve_episode(
							$accId, $podUuid, $epUuid,
							{ title => $t, url => $u, published => $pub },
							sub {
								return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
								my ($ep) = @_;
								$t   = $ep->{title}     if !length($t)   && $ep && defined $ep->{title};
								$u   = $ep->{url}       if !length($u)   && $ep && defined $ep->{url};
								$pub = $ep->{published} if !length($pub) && $ep && defined $ep->{published};
								$sendAdd->($t, $u, $pub, $liveOk, $liveSt, $liveArch);
							},
							sub {
								return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
								$sendAdd->($t, $u, $pub, $liveOk, $liveSt, $liveArch);
							},
							Time::HiRes::time() + $resCap,
							$startEpoch,
						);
					}
					return $sendAdd->($t, $u, $pub, $liveOk, $liveSt, $liveArch);
				};

				# Always fetch authoritative live status and archived state once before deciding whether to reset.
				my $epCap = _remaining_budget($deadline, 5);
				return $maybeResolveAndSend->($title, $url, $published, 0, undef, 0) if $epCap <= 0.2;
				return _fetch_episodes_by_uuids(
					$accId,
					[ { uuid => $epUuid, podcast_uuid => $podUuid } ],
					sub {
						return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
						my ($map) = @_;
						my ($liveOk, $liveSt, $liveArch) = (0, undef, 0);
						if (ref($map) eq 'HASH' && (my $he = $map->{$epUuid})) {
							$title     = $he->{title}     if !length($title)     && defined $he->{title};
							$url       = $he->{url}       if !length($url)       && defined $he->{url};
							$published = $he->{published} if !length($published) && defined $he->{published};
							$liveOk    = 1;
							$liveSt    = int($he->{status} || 0);
							$liveArch  = $he->{archived} ? 1 : 0;
						}
						$maybeResolveAndSend->($title, $url, $published, $liveOk, $liveSt, $liveArch);
					},
					sub {
						return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
						$maybeResolveAndSend->($title, $url, $published, 0, undef, 0);
					},
					Time::HiRes::time() + $epCap,
					$startEpoch,
				);
			}

			if ($op eq 'remove') {
				my $wasIn    = grep { $_->{uuid} eq $epUuid } @curEps;
				my $newCount = $wasIn ? (scalar(@curEps) - 1) : scalar(@curEps);
				$newCount = 0 if $newCount < 0;
				my $change = {
					action   => 4,
					modified => $nowMs,
					uuid     => $epUuid,
				};
				return $postSync->($serverMod, $change, $newCount);
			}

			if ($op eq 'move') {
				my $idx = -1;
				for (my $i = 0; $i < scalar(@curEps); $i++) {
					if ($curEps[$i]{uuid} eq $epUuid) {
						$idx = $i;
						last;
					}
				}
				return $finishFail->('Episode not found in Up Next') if $idx < 0;

				my $targetIdx;
				if (defined $params->{to_index} && $params->{to_index} =~ /^-?\d+$/) {
					$targetIdx = int($params->{to_index});
				} elsif (defined $params->{dir} && length $params->{dir}) {
					my $dir = lc($params->{dir});
					if ($dir eq 'up') {
						$targetIdx = $idx - 1;
					} elsif ($dir eq 'down') {
						$targetIdx = $idx + 1;
					} elsif ($dir eq 'top') {
						$targetIdx = 0;
					} elsif ($dir eq 'bottom') {
						$targetIdx = $#curEps;
					} else {
						return $finishFail->("Invalid move direction: $dir");
					}
				} else {
					return $finishFail->('Missing to_index or dir for move');
				}

				$targetIdx = 0        if $targetIdx < 0;
				$targetIdx = $#curEps if $targetIdx > $#curEps;

				my @reordered = @curEps;
				my ($moved) = splice(@reordered, $idx, 1);
				splice(@reordered, $targetIdx, 0, $moved);

				my $change = {
					action   => 5,
					modified => $nowMs,
					episodes => \@reordered,
				};
				return $postSync->($serverMod, $change, scalar(@reordered));
			}

			if ($op eq 'reorder') {
				my %byUuid = map { $_->{uuid} => $_ } @curEps;
				my %seen;
				my @reordered;
				my $matchedCount = 0;
				for my $u (@{ $params->{uuids} }) {
					next unless defined $u && length $u && $byUuid{$u} && !$seen{$u};
					push @reordered, $byUuid{$u};
					$seen{$u} = 1;
					$matchedCount++;
				}
				return $finishFail->('No matching episodes in Up Next for reorder')
					unless $matchedCount > 0;
				# Append any remaining current episodes not listed so nothing is dropped.
				for my $ep (@curEps) {
					next if $seen{ $ep->{uuid} };
					push @reordered, $ep;
					$seen{ $ep->{uuid} } = 1;
				}
				my $change = {
					action   => 5,
					modified => $nowMs,
					episodes => \@reordered,
				};
				return $postSync->($serverMod, $change, scalar(@reordered));
			}

			# clear: like the official app, keep the first episode (the one that is loaded in the player).
			my $change = {
				action   => 5,
				modified => $nowMs,
				episodes => [ $curEps[0] ],
			};
			return $postSync->($serverMod, $change, 1);
		},
		sub { $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0])) },
		0,
		$deadline,
		$startEpoch,
	);
}

# Update episode state (played, starred, archived) via Protobuf SyncUpdateRequest.
sub set_episode_state {
	my ($accId, $podUuid, $epUuid, $changes, $ok, $fail, $deadlineArg, $expectedEpoch) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless _is_valid_uuid($podUuid) && _is_valid_uuid($epUuid);

	$changes = ref($changes) eq 'HASH' ? $changes : {};
	return $fail->('No episode state changes specified')
		unless defined($changes->{played}) || defined($changes->{starred}) || defined($changes->{archived});

	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
		unless _account_epoch_ok($accId, $aid, $startEpoch);

	my $deadline = (defined $deadlineArg && $deadlineArg > 0) ? $deadlineArg : (Time::HiRes::time() + 13.0);
	my $done = 0;
	my $timer;
	my $mutationSent = 0;
	my $invalidateOnWrite = sub {
		_bump_mutation_gen($aid);
		_invalidate_library_caches($aid);
		delete $podCache{"$aid:$podUuid"};
	};
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	$timer = Slim::Utils::Timers::setTimer(
		undef,
		$deadline,
		sub {
			return if $done++;
			undef $timer;
			$invalidateOnWrite->() if $mutationSent && _account_epoch_ok($accId, $aid, $startEpoch);
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		},
	);

	my $nowMs = _now_ms();

	my $sendSyncUpdate = sub {
		my ($lastSyncMs) = @_;
		return if $done;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
			unless _account_epoch_ok($accId, $aid, $startEpoch);
		my $syncTimeout = _remaining_budget($deadline, 8);
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if $syncTimeout <= 0;
		my $protoBody = _encode_sync_episode_protobuf($nowMs, $lastSyncMs, 'rallarmekk-lyrion', $podUuid, $epUuid, $changes);
		$mutationSent = 1;
		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/user/sync/update',
			[ 'Content-Type' => 'application/octet-stream' ],
			$protoBody,
			$syncTimeout,
			sub {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
					unless _account_epoch_ok($accId, $aid, $startEpoch);
				_bump_mutation_gen($aid);
				my ($resStatus, $resPos, $resStarred, $resArchived);
				if (my $cached = $podCache{"$aid:$podUuid"}) {
					my $epsList = ref($cached->{value}) eq 'HASH' ? ($cached->{value}{episodes} || []) : [];
					for my $ep (@$epsList) {
						if ($ep->{uuid} eq $epUuid) {
							if (defined $changes->{played}) {
								$ep->{status} = $changes->{played} ? 3 : 1;
								if (!$changes->{played}) {
									$ep->{pos}      = 0;
									$ep->{archived} = 0 unless defined $changes->{archived};
								}
							}
							if (defined $changes->{starred}) {
								$ep->{starred} = $changes->{starred} ? 1 : 0;
							}
							if (defined $changes->{archived}) {
								$ep->{archived} = $changes->{archived} ? 1 : 0;
							}
							$ep->{state_known} = 1;
							$resStatus   = $ep->{status};
							$resPos      = $ep->{pos};
							$resStarred  = $ep->{starred};
							$resArchived = $ep->{archived};
							last;
						}
					}
				}

				if (!defined $resStatus && defined $changes->{played}) {
					$resStatus = $changes->{played} ? 3 : 1;
				}
				if (!defined $resPos && defined $changes->{played} && !$changes->{played}) {
					$resPos = 0;
				}
				if (!defined $resStarred && defined $changes->{starred}) {
					$resStarred = $changes->{starred} ? 1 : 0;
				}
				if (!defined $resArchived) {
					if (defined $changes->{archived}) {
						$resArchived = $changes->{archived} ? 1 : 0;
					} elsif (defined $changes->{played} && !$changes->{played}) {
						$resArchived = 0;
					}
				}

				_invalidate_library_caches($aid);

				my $doneCb = sub {
					$finishOk->({
						ok           => 1,
						uuid         => $epUuid,
						podcast_uuid => $podUuid,
						status       => $resStatus,
						pos          => $resPos,
						starred      => $resStarred,
						archived     => $resArchived,
					});
				};
				# Like the official app, a played or archived episode also leaves Up Next.
				if ($changes->{played} || $changes->{archived}) {
					my $rmCap = _remaining_budget($deadline, 4);
					return $doneCb->() if $rmCap <= 0.2;
					return up_next_mutate($accId, 'remove', { uuid => $epUuid, only_if_present => 1 }, $doneCb, $doneCb, Time::HiRes::time() + $rmCap, $startEpoch);
				}
				$doneCb->();
			},
			sub {
				$invalidateOnWrite->() if _account_epoch_ok($accId, $aid, $startEpoch);
				$finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0]));
			},
			0,
			$deadline,
			$startEpoch,
		);
	};

	# Fetch last_sync_at first; fall back to $nowMs on error.
	my $lsaTimeout = _remaining_budget($deadline, 4);
	return $sendSyncUpdate->($nowMs) if $lsaTimeout <= 0;
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/last_sync_at',
		[ 'Content-Type' => 'application/json' ],
		to_json({ v => 1, m => 'Pocket Casts' }),
		$lsaTimeout,
		sub {
			my $d = _decode_json_response($_[0]->content);
			my $rawTs = ref($d) eq 'HASH' ? ($d->{lastSyncAt} // $d->{last_sync_at} // $d->{lastModified}) : undef;
			my $lastSyncMs = _parse_sync_timestamp_ms($rawTs, $nowMs);
			$sendSyncUpdate->($lastSyncMs);
		},
		sub { $sendSyncUpdate->($nowMs) },
		0,
		$deadline,
		$startEpoch,
	);
}

# Character for a numeric entity; control characters, surrogates, and values outside Unicode are dropped.
sub _safe_chr {
	my ($n) = @_;
	return '' if $n > 0x10FFFF || ($n >= 0xD800 && $n <= 0xDFFF) || ($n < 32 && $n != 9 && $n != 10);
	return chr($n);
}

# Convert episode show_notes HTML into clean readable plain text.
sub _html_to_readable_text {
	my ($html) = @_;
	return '' unless defined $html && length $html;
	my $s = $html;
	$s =~ s{<(script|style)\b[^>]*>.*?</\1>}{ }gis;
	$s =~ s{<br\s*/?>}{\n}gi;
	$s =~ s{<li\b[^>]*>}{\n\x{2022} }gi;
	$s =~ s{</(?:p|div|li|h[1-6]|tr|blockquote)>}{\n}gi;
	$s =~ s{<[^>]+>}{}g;
	$s =~ s/&nbsp;/ /gi;
	$s =~ s/&ndash;/\x{2013}/gi;
	$s =~ s/&mdash;/\x{2014}/gi;
	$s =~ s/&quot;/"/gi;
	$s =~ s/(?:&#39;|&apos;)/'/gi;
	$s =~ s/&lt;/</gi;
	$s =~ s/&gt;/>/gi;
	$s =~ s/&#(\d+);/_safe_chr($1)/ge;
	$s =~ s/&#x([0-9a-fA-F]{1,8});/_safe_chr(hex($1))/ge;
	$s =~ s/&amp;/&/gi;
	$s =~ s/\r\n?/\n/g;
	$s =~ s/[ \t]+/ /g;
	$s =~ s/[ \t]*\n[ \t]*/\n/g;
	$s =~ s/\n{3,}/\n\n/g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# Strict SSRF guard for external Podcasting 2.0 chapters URLs.
sub _is_safe_public_https_url {
	my ($url) = @_;
	return 0 unless defined $url && length $url;
	return 0 if $url =~ /[\s\x00-\x1f]/;
	return 0 unless $url =~ m{^https://([^/\?#]+)(?:[/\?#]|$)}i;

	my $authority = $1;
	return 0 if $authority =~ /\@/;       # reject userinfo
	return 0 if $authority =~ /[\[\]]/;   # reject IPv6 literals

	my $host;
	if ($authority =~ /^([^:]+):(\d+)$/) {
		$host = lc($1);
		my $port = $2;
		return 0 if $port < 1 || $port > 65535;
	} elsif ($authority =~ /:/) {
		return 0;
	} else {
		$host = lc($authority);
	}

	$host =~ s/\.$//;
	return 0 unless length $host;
	return 0 if $host eq 'localhost' || $host =~ /\.(?:localhost|local|lan|internal)$/;

	# Validate IPv4 literals and reject private/loopback/link-local/CGNAT/reserved ranges.
	if ($host =~ /^[0-9.]+$/) {
		return 0 unless $host =~ /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/;
		my ($a, $b, $c, $d) = ($1, $2, $3, $4);
		return 0 if $a =~ /^0\d/ || $b =~ /^0\d/ || $c =~ /^0\d/ || $d =~ /^0\d/;
		return 0 if $a > 255 || $b > 255 || $c > 255 || $d > 255;
		return 0 if $a == 0;                            # 0.0.0.0/8
		return 0 if $a == 10;                           # 10.0.0.0/8
		return 0 if $a == 127;                          # 127.0.0.0/8
		return 0 if $a == 169 && $b == 254;             # 169.254.0.0/16
		return 0 if $a == 172 && $b >= 16 && $b <= 31;  # 172.16.0.0/12
		return 0 if $a == 192 && $b == 168;             # private range
		return 0 if $a == 100 && $b >= 64 && $b <= 127; # 100.64.0.0/10 (CGNAT)
		return 0 if $a >= 224;                          # multicast/reserved
		return 1;
	}

	# Require a valid public FQDN with at least one dot.
	return 0 unless $host =~ /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+$/;
	return 1;
}

# GET a public HTTPS address from a podcast feed: every redirect is checked, max 1 MB and 12 seconds in total.
sub _get_public_https {
	my ($url, $hops, $ok, $fail, $deadline) = @_;
	return $fail->('address not allowed') unless _is_safe_public_https_url($url);
	$deadline ||= Time::HiRes::time() + 12;
	my $left = $deadline - Time::HiRes::time();
	return $fail->('timeout') if $left <= 0;

	my $http = Slim::Networking::Async::HTTP->new;
	my $finished = 0;
	my $timer;
	my $end = sub {
		my ($cb, @args) = @_;
		return if $finished++;
		Slim::Utils::Timers::killSpecific($timer) if $timer && Slim::Utils::Timers->can('killSpecific');
		undef $timer;
		$cb->(@args);
	};
	$timer = Slim::Utils::Timers::setTimer(undef, $deadline, sub {
		return if $finished;
		undef $timer;
		$http->disconnect;
		$end->($fail, 'timeout');
	});
	$http->send_request({
		request     => HTTP::Request->new(GET => $url, [ 'Accept-Encoding' => 'identity', 'User-Agent' => $UA ]),
		maxRedirect => 0,
		Timeout     => $left > 8 ? 8 : $left,
		readLimit   => $CHAPTERS_MAX_BYTES,
		onBody      => sub { $end->($ok, $_[0]->response->content) },
		onError     => sub {
			my ($h, $err) = @_;
			my $res = $h->response;
			my $loc = ($res && ($res->code || 0) =~ /^30[1237]$/) ? $res->header('Location') : undef;
			return $end->($fail, $err) unless defined $loc && length $loc && $hops > 0;
			my $next = URI->new_abs($loc, $url)->as_string;
			$end->(sub { _get_public_https($next, $hops - 1, $ok, $fail, $deadline) });
		},
	});
}

sub _show_notes_cache_get {
	my ($podUuid) = @_;
	my $entry = _lru_get(\%showNotesCache, $podUuid) or return undef;
	if ((_now() - ($entry->{time} || 0)) >= $SHOW_NOTES_CACHE_TTL) {
		delete $showNotesCache{$podUuid};
		return undef;
	}
	return $entry->{episodes};
}

sub _show_notes_cache_put {
	my ($podUuid, $epMap) = @_;
	_lru_put(\%showNotesCache, $podUuid, { time => _now(), episodes => $epMap }, $SHOW_NOTES_CACHE_MAX);
}

sub _chapters_cache_get {
	my ($key) = @_;
	my $entry = _lru_get(\%chaptersCache, $key) or return undef;
	if ((_now() - ($entry->{time} || 0)) >= $CHAPTERS_CACHE_TTL) {
		delete $chaptersCache{$key};
		return undef;
	}
	return $entry->{chapters};
}

sub _chapters_cache_put {
	my ($key, $chapters) = @_;
	_lru_put(\%chaptersCache, $key, { time => _now(), chapters => $chapters }, $CHAPTERS_CACHE_MAX);
}

sub _parse_chapters {
	my ($rawList) = @_;
	return [] unless ref($rawList) eq 'ARRAY';
	my @valid;
	for my $c (@$rawList) {
		next unless ref($c) eq 'HASH';
		next if defined($c->{toc}) && !$c->{toc};
		my $start = (defined $c->{startTime} && $c->{startTime} =~ /^-?\d+(?:\.\d+)?$/) ? int($c->{startTime}) : 0;
		$start = 0 if $start < 0;
		push @valid, { raw => $c, start => $start };
	}
	@valid = sort { $a->{start} <=> $b->{start} } @valid;
	my @out;
	my $idx = 0;
	for my $item (@valid) {
		my $c = $item->{raw};
		my $title = defined $c->{title} ? $c->{title} : '';
		$title =~ s/^\s+|\s+$//g;
		my %ch = (
			index => $idx++,
			title => length($title) ? $title : ("Chapter " . $idx),
			start => $item->{start},
		);
		if (defined $c->{endTime} && $c->{endTime} =~ /^-?\d+(?:\.\d+)?$/) {
			$ch{end} = int($c->{endTime});
		}
		if (defined $c->{url} && length $c->{url}) {
			$ch{url} = $c->{url};
		}
		push @out, \%ch;
	}
	return \@out;
}

# Fetch episode show notes and chapters (with bounded LRU caches and SSRF-safe external chapters fetch).
sub episode_details {
	my ($accId, $podUuid, $epUuid, $ok, $fail, $hints) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless _is_valid_uuid($podUuid) && _is_valid_uuid($epUuid);

	$hints = ref($hints) eq 'HASH' ? $hints : {};
	my $acc = (defined $accId && length $accId) ? get_account($accId) : undef;
	my $aid = $acc ? ($acc->{id} || $accId) : '_anon';
	my $genericPod = _tr('PLUGIN_TRMPOCKETCASTS_PODCAST');

	my $emit = sub {
		my ($snEntry, $chapters) = @_;
		$snEntry  = ref($snEntry) eq 'HASH' ? $snEntry : {};
		$chapters = ref($chapters) eq 'ARRAY' ? $chapters : [];

		my %meta = (
			title         => undef,
			podcast_title => undef,
			published     => undef,
			duration      => undef,
			pos           => undef,
			status        => undef,
			starred       => undef,
			archived      => undef,
			image         => undef,
		);

		my $adopt = sub {
			my ($src, $allowState) = @_;
			return unless ref($src) eq 'HASH';
			if ((!defined $meta{title} || !length $meta{title}) && defined $src->{title} && length $src->{title}) {
				$meta{title} = $src->{title};
			}
			if ((!defined $meta{podcast_title} || !length $meta{podcast_title} || $meta{podcast_title} eq $genericPod)
				&& defined $src->{podcast_title} && length $src->{podcast_title})
			{
				$meta{podcast_title} = $src->{podcast_title};
			}
			if ((!defined $meta{published} || !length $meta{published}) && defined $src->{published} && length $src->{published}) {
				$meta{published} = $src->{published};
			}
			if (!defined $meta{duration} && defined $src->{duration} && $src->{duration} =~ /^\d+$/ && int($src->{duration}) > 0) {
				$meta{duration} = int($src->{duration});
			}
			if (!$meta{image} && $src->{image}) {
				$meta{image} = $src->{image};
			}
			if ($allowState) {
				$meta{pos}      = int($src->{pos})          if !defined $meta{pos}      && defined $src->{pos} && $src->{pos} =~ /^\d+$/;
				$meta{status}   = int($src->{status})       if !defined $meta{status}   && defined $src->{status} && $src->{status} =~ /^\d+$/;
				$meta{starred}  = ($src->{starred}  ? 1 : 0) if !defined $meta{starred}  && defined $src->{starred};
				$meta{archived} = ($src->{archived} ? 1 : 0) if !defined $meta{archived} && defined $src->{archived};
			}
		};

		# (1) Podcast cache (authoritative when state_known == 1).
		if (my $cached = _pod_cache_get("$aid:$podUuid")) {
			my $podMeta = $cached->{meta};
			if (ref($podMeta) eq 'HASH' && defined $podMeta->{title} && length $podMeta->{title}) {
				$meta{podcast_title} = $podMeta->{title};
			}
			for my $e (@{ $cached->{episodes} || [] }) {
				if ($e->{uuid} eq $epUuid) {
					$adopt->($e, $e->{state_known} ? 1 : 0);
					last;
				}
			}
		}

		# (2) List caches (adopt state ONLY when state_known == 1).
		for my $t ('in_progress', 'new_releases', 'starred', 'history', 'up_next') {
			my $lc = $listCache{"$aid:$t"} or next;
			for my $e (@{ $lc->{value} || [] }) {
				next unless ref($e) eq 'HASH' && ($e->{uuid} || '') eq $epUuid;
				$adopt->($e, $e->{state_known} ? 1 : 0);
				last;
			}
		}
		if (!defined $meta{podcast_title} || !length $meta{podcast_title} || $meta{podcast_title} eq $genericPod) {
			if (my $subs = $listCache{"$aid:subs"}) {
				for my $sp (@{ $subs->{value} || [] }) {
					if (ref($sp) eq 'HASH' && ($sp->{uuid} || '') eq $podUuid && defined $sp->{title} && length $sp->{title}) {
						$meta{podcast_title} = $sp->{title};
						last;
					}
				}
			}
		}

		# (3) Optional caller hints.
		if (%$hints) {
			$adopt->($hints, $hints->{state_known} ? 1 : 0);
		}

		my $finalize = sub {
			my $cleanText = _html_to_readable_text($snEntry->{show_notes} || '');
			my $image;
			if ($snEntry->{image} && $snEntry->{image} =~ m{^https?://\S+}i) {
				$image = Slim::Web::ImageProxy::proxiedImage($snEntry->{image});
			} elsif ($meta{image}) {
				$image = $meta{image};
			} else {
				$image = _proxied_jpg($podUuid);
			}

			$ok->({
				uuid           => $epUuid,
				podcast_uuid   => $podUuid,
				title          => $meta{title},
				podcast_title  => $meta{podcast_title},
				published      => $meta{published},
				duration       => $meta{duration},
				pos            => $meta{pos},
				status         => $meta{status},
				starred        => $meta{starred},
				archived       => $meta{archived},
				image          => $image,
				show_notes     => $cleanText,
				has_show_notes => (length($cleanText) ? 1 : 0),
				chapters       => $chapters,
			});
		};

		my $needsRemote = (
			!defined($meta{title})         || !length($meta{title})
			|| !defined($meta{podcast_title}) || !length($meta{podcast_title}) || $meta{podcast_title} eq $genericPod
			|| !defined($meta{published})  || !length($meta{published})
			|| !defined($meta{duration})
			|| !defined($meta{pos})
			|| !defined($meta{status})
			|| !defined($meta{starred})
			|| !defined($meta{archived})
		) ? 1 : 0;

		if ($acc && $needsRemote) {
			return _fetch_episodes_by_uuids(
				$accId,
				[ { uuid => $epUuid, podcast_uuid => $podUuid } ],
				sub {
					my ($map) = @_;
					if (my $he = $map->{$epUuid}) {
						$adopt->($he, 1);
					}
					$finalize->();
				},
				sub { $finalize->() },
			);
		}

		$finalize->();
	};

	my $resolveChaptersAndEmit = sub {
		my ($epMap) = @_;
		my $snEntry = (ref($epMap) eq 'HASH' && ref($epMap->{$epUuid}) eq 'HASH') ? $epMap->{$epUuid} : {};
		my $chKey   = "$podUuid:$epUuid";

		# 1. Check chapters cache first.
		if (my $cachedCh = _chapters_cache_get($chKey)) {
			return $emit->($snEntry, $cachedCh);
		}

		# 2. Prefer inline chapters array if non-empty.
		if (ref($snEntry->{chapters}) eq 'ARRAY' && @{ $snEntry->{chapters} }) {
			my $parsed = _parse_chapters($snEntry->{chapters});
			_chapters_cache_put($chKey, $parsed);
			return $emit->($snEntry, $parsed);
		}

		# 3. Fetch external chapters_url if present and safe public HTTPS.
		my $chUrl = $snEntry->{chapters_url} || '';
		if (length($chUrl) && _is_safe_public_https_url($chUrl)) {
			return _get_public_https($chUrl, 3,
				sub {
					my $d = _decode_json_response($_[0]);
					my $raw = (ref($d) eq 'HASH' && ref($d->{chapters}) eq 'ARRAY') ? $d->{chapters}
						: (ref($d) eq 'ARRAY' ? $d : []);
					my $parsed = _parse_chapters($raw);
					_chapters_cache_put($chKey, $parsed);
					$emit->($snEntry, $parsed);
				},
				sub { $emit->($snEntry, []) },
			);
		}

		$emit->($snEntry, []);
	};

	my $extractShowNotesMap = sub {
		my ($snData) = @_;
		my %epMap;
		my $eps = (ref($snData) eq 'HASH' && ref($snData->{podcast}) eq 'HASH' && ref($snData->{podcast}{episodes}) eq 'ARRAY')
			? $snData->{podcast}{episodes}
			: (ref($snData) eq 'HASH' && ref($snData->{episodes}) eq 'ARRAY' ? $snData->{episodes} : []);
		for my $e (@$eps) {
			next unless ref($e) eq 'HASH' && $e->{uuid};
			$epMap{ $e->{uuid} } = {
				show_notes   => defined $e->{show_notes} ? $e->{show_notes} : '',
				image        => $e->{image} || '',
				chapters     => (ref($e->{chapters}) eq 'ARRAY' ? $e->{chapters} : undef),
				chapters_url => $e->{chapters_url} || '',
			};
		}
		_show_notes_cache_put($podUuid, \%epMap);
		$resolveChaptersAndEmit->(\%epMap);
	};

	# Check show notes LRU cache first.
	if (my $cachedMap = _show_notes_cache_get($podUuid)) {
		return $resolveChaptersAndEmit->($cachedMap);
	}

	my $detailsDeadline = Time::HiRes::time() + 12.5;
	_timed_simple_http(
		'GET',
		"https://podcast-api.pocketcasts.com/mobile/show_notes/full/$podUuid?disableredirect=true",
		[
			'Accept-Encoding' => 'identity',
			'User-Agent'      => $UA,
		],
		undef,
		8,
		sub {
			my $d = _decode_json_response($_[0]->content);
			$d = {} unless ref($d) eq 'HASH';
			my $snUrl = $d->{url} || '';
			if (length($snUrl)) {
				# Validate returned show notes URL is strictly on *.pocketcasts.com over HTTPS.
				if ($snUrl =~ /[\s\x00-\x1f]/ || $snUrl !~ m{^https://[a-z0-9.-]+\.pocketcasts\.com/}i || $snUrl =~ m{^https://[^/]*\.\.}) {
					return $resolveChaptersAndEmit->({});
				}
				my $snTimeout = _remaining_budget($detailsDeadline, 8);
				return $resolveChaptersAndEmit->({}) if $snTimeout <= 0;
				return _timed_simple_http(
					'GET',
					$snUrl,
					[
						'Accept-Encoding' => 'identity',
						'User-Agent'      => $UA,
					],
					undef,
					$snTimeout,
					sub {
						my $snData = _decode_json_response($_[0]->content);
						$extractShowNotesMap->($snData);
					},
					sub { $resolveChaptersAndEmit->({}) },
				);
			}
			$extractShowNotesMap->($d);
		},
		sub { $resolveChaptersAndEmit->({}) },
	);
}

# status: 2 = IN_PROGRESS, 3 = PLAYED
sub update_progress {
	my ($accId, $epUuid, $podUuid, $posSec, $status, $cb, $retried, $expectedEpoch) = @_;
	my $acc = get_account($accId) or return ($cb && $cb->(0));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return ($cb && $cb->(0)) unless _account_epoch_ok($accId, $aid, $startEpoch);
	$posSec = int($posSec || 0);
	$status = int($status || 2);

	_bump_mutation_gen($aid);

	# Oppdater hurtigminne lokalt
	for my $t ('in_progress', 'up_next', 'new_releases', 'starred') {
		my $c = $listCache{"$aid:$t"} or next;
		my $items = $c->{value};
		next unless ref($items) eq 'ARRAY';
		if ($t eq 'in_progress' && $status == 3) {
			$c->{value} = [ grep { ($_->{uuid} // '') ne $epUuid } @$items ];
		} else {
			for my $ep (@$items) {
				if (($ep->{uuid} // '') eq $epUuid) {
					$ep->{pos}    = $posSec;
					$ep->{status} = $status;
				}
			}
		}
	}
	delete $listCache{"$aid:history"};
	delete $playlistEvalCache{$_} for grep { /^\Q$aid\E:/ } keys %playlistEvalCache;
	if ($podUuid && length $podUuid) {
		if (my $pc = $podCache{"$aid:$podUuid"}) {
			if (ref($pc->{value}) eq 'HASH' && ref($pc->{value}{episodes}) eq 'ARRAY') {
				for my $ep (@{ $pc->{value}{episodes} }) {
					if (($ep->{uuid} // '') eq $epUuid) {
						$ep->{pos}         = $posSec;
						$ep->{status}      = $status;
						$ep->{state_known} = 1;
						last;
					}
				}
			}
		}
	} else {
		for my $k (grep { /^\Q$aid\E:/ } keys %podCache) {
			my $pc = $podCache{$k} or next;
			next unless ref($pc->{value}) eq 'HASH' && ref($pc->{value}{episodes}) eq 'ARRAY';
			for my $ep (@{ $pc->{value}{episodes} }) {
				if (($ep->{uuid} // '') eq $epUuid) {
					$ep->{pos}         = $posSec;
					$ep->{status}      = $status;
					$ep->{state_known} = 1;
				}
			}
		}
	}

	my $body = to_json({
		uuid     => $epUuid,
		podcast  => $podUuid,
		status   => $status,
		position => "$posSec",
	});

	_timed_simple_http(
		'POST',
		'https://api.pocketcasts.com/sync/update_episode',
		[
			'Authorization'   => "Bearer $acc->{token}",
			'Accept-Encoding' => 'identity',
			'Content-Type'    => 'application/json',
			'User-Agent'      => $UA,
		],
		$body,
		10,
		sub {
			return ($cb && $cb->(0)) unless _account_epoch_ok($accId, $aid, $startEpoch);
			$cb->(1) if $cb;
		},
		sub {
			my $err = $_[1] // '';
			return ($cb && $cb->(0)) unless _account_epoch_ok($accId, $aid, $startEpoch);
			if (!$retried && $err =~ /\b401\b/) {
				return _refresh_token_if_possible($aid, sub {
					return ($cb && $cb->(0)) unless _account_epoch_ok($accId, $aid, $startEpoch);
					return update_progress($accId, $epUuid, $podUuid, $posSec, $status, $cb, 1, $startEpoch) if $_[0];
					_bump_mutation_gen($aid);
					_invalidate_library_caches($aid);
					delete $podCache{"$aid:$podUuid"} if $podUuid && length $podUuid;
					$log->warn("Pocket Casts synk feilet: $err");
					$cb->(0) if $cb;
				}, undef, $startEpoch);
			}
			# Mutation was already dispatched on the wire: invalidate caches so next read fetches fresh state.
			_bump_mutation_gen($aid);
			_invalidate_library_caches($aid);
			delete $podCache{"$aid:$podUuid"} if $podUuid && length $podUuid;
			$log->warn("Pocket Casts synk feilet: $err");
			$cb->(0) if $cb;
		},
	);
}

# =============================================================================
# Del 3: Subscription status, Folders (Plus-only), and Filters / Playlists
# =============================================================================

sub subscription_status {
	my ($accId, $force, $ok, $fail, $deadline) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid = $acc->{id} || $accId || 'default';

	my $startFetch = sub {
		my ($fOk, $fFail) = @_;
		_auth_request(
			$accId, 'GET',
			'https://api.pocketcasts.com/subscription/status',
			[], undef, 10,
			sub {
				my $d = _decode_json_response($_[0]->content);
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'subscription/status'))
					unless ref($d) eq 'HASH' && exists $d->{paid};

				my $paid    = int($d->{paid} || 0);
				my $tier    = 'free';
				my $hasPlus = 0;
				if ($paid != 0) {
					my $rawTier = '';
					if (ref($d->{subscriptions}) eq 'ARRAY' && @{ $d->{subscriptions} }) {
						my $idx = (defined $d->{index} && $d->{index} =~ /^\d+$/) ? int($d->{index}) : 0;
						my $sub = ($idx < @{ $d->{subscriptions} } && ref($d->{subscriptions}[$idx]) eq 'HASH')
							? $d->{subscriptions}[$idx]
							: (ref($d->{subscriptions}[0]) eq 'HASH' ? $d->{subscriptions}[0] : undef);
						$rawTier = $sub->{tier} if $sub && defined $sub->{tier};
					}
					$rawTier = $d->{tier} if !length($rawTier) && defined $d->{tier};
					my $lcTier = lc($rawTier // '');
					if ($lcTier eq 'plus' || $lcTier eq 'patron') {
						$tier    = $lcTier;
						$hasPlus = 1;
					} elsif (length $lcTier) {
						$tier = $lcTier;
					}
				}

				my $res = {
					paid     => $paid ? 1 : 0,
					has_plus => $hasPlus,
					tier     => $tier,
					platform => int($d->{platform} || 0),
					expiry   => $d->{expiryDate} // $d->{expiry_date} // '',
				};
				$fOk->($res);
			},
			sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0])) },
			0,
			$deadline,
		);
	};

	_swr_fetch(
		\%subStatusCache, $aid, $SUB_STATUS_CACHE_MAX, $SUB_STATUS_TTL,
		$aid, "sub_status:$aid", ($force ? 1 : 0),
		$startFetch, $ok, $fail,
	);
}

sub _generate_uuid_v4 {
	my @b = map { int(rand(256)) } (1 .. 16);
	$b[6] = ($b[6] & 0x0f) | 0x40;
	$b[8] = ($b[8] & 0x3f) | 0x80;
	return sprintf(
		'%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x',
		@b
	);
}

sub _normalize_folder_uuid {
	my ($u) = @_;
	return '' unless defined $u && length $u;
	return '' if lc($u) eq lc($DEFAULT_FOLDER_UUID);
	return _is_valid_uuid($u) ? $u : '';
}

# Server sort types: 0 = date added (newest first), 1 = name, 2 = release date, 3 = drag and drop, 4 = recently played.
sub _sort_folder_podcasts {
	my ($list, $sortType) = @_;
	my @arr = @{ $list || [] };
	my $st  = int($sortType || 0);
	my $name = sub { my $t = lc($_[0]{title} || ''); $t =~ s/^the //; $t };
	if ($st == 1 || $st == 4) {
		# 4 = recently played: the list has no play dates, so sort by name.
		@arr = sort { $name->($a) cmp $name->($b) } @arr;
	} elsif ($st == 2) {
		@arr = sort { ($b->{last_published} || '') cmp ($a->{last_published} || '') || $name->($a) cmp $name->($b) } @arr;
	} elsif ($st == 3) {
		@arr = sort { ($a->{sort_position} || 0) <=> ($b->{sort_position} || 0) || $name->($a) cmp $name->($b) } @arr;
	} else {
		@arr = sort { ($b->{date_added} || '') cmp ($a->{date_added} || '') || $name->($a) cmp $name->($b) } @arr;
	}
	return \@arr;
}

sub _parse_podcast_list_response {
	my ($raw) = @_;
	my $plain = _gunzip_payload($raw);
	# An empty or partial reply must not look like an account without podcasts.
	return undef unless defined $plain && length $plain;

	my (@folders, @podcasts);
	my $trim = $plain;
	$trim =~ s/^\s+//;

	if ($trim =~ /^[\{\[]/) {
		my $d = eval { from_json($plain) };
		return undef unless ref($d) eq 'HASH' && ref($d->{podcasts}) eq 'ARRAY';

		for my $fl (@{ $d->{folders} || [] }) {
			next unless ref($fl) eq 'HASH';
			next if $fl->{isDeleted} || $fl->{is_deleted};
			my $fuuid = _normalize_folder_uuid($fl->{folderUuid} // $fl->{folder_uuid} // $fl->{uuid} // '');
			next unless length $fuuid;
			push @folders, {
				folder_uuid        => $fuuid,
				name               => $fl->{name} // '',
				color              => int($fl->{color} // 0),
				sort_position      => int($fl->{sortPosition} // $fl->{sort_position} // 0),
				podcasts_sort_type => int($fl->{podcastsSortType} // $fl->{podcasts_sort_type} // 0),
				date_added         => $fl->{dateAdded} // $fl->{date_added} // '',
			};
		}

		for my $p (@{ $d->{podcasts} || [] }) {
			return undef unless ref($p) eq 'HASH' && _is_valid_uuid($p->{uuid});
			my $rawImg = _pod_jpg($p->{uuid});
			push @podcasts, {
				uuid                => $p->{uuid},
				title               => $p->{title}  || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
				author              => $p->{author} || '',
				raw_cover           => $rawImg,
				image               => $rawImg ? Slim::Web::ImageProxy::proxiedImage($rawImg) : undef,
				folder_uuid         => _normalize_folder_uuid($p->{folderUuid} // $p->{folder_uuid} // ''),
				# Left undefined when missing, so that a move never overwrites them.
				auto_start_from     => $p->{autoStartFrom}     // $p->{auto_start_from},
				auto_skip_last      => $p->{autoSkipLast}      // $p->{auto_skip_last},
				episodes_sort_order => $p->{episodesSortOrder} // $p->{episodes_sort_order},
				sort_position       => $p->{sortPosition}      // $p->{sort_position},
				date_added          => $p->{dateAdded}         // $p->{date_added} // '',
				last_published      => $p->{lastEpisodePublished} // $p->{last_episode_published} // '',
			};
		}
	} else {
		my $f = _pb_decode_fields($plain);
		return undef unless defined $f;
		for my $rawPod (@{ $f->{1} || [] }) {
			my $pf = _pb_decode_fields($rawPod);
			return undef unless defined $pf;
			my $pu = ($pf->{1} && @{$pf->{1}}) ? _pb_utf8($pf->{1}[-1]) : '';
			return undef unless _is_valid_uuid($pu);
			my $rawImg = _pod_jpg($pu);
			my $fUuid  = ($pf->{14} && @{$pf->{14}}) ? _normalize_folder_uuid(_pb_dec_str($pf->{14}[-1])) : '';
			my $dAdd   = ($pf->{16} && @{$pf->{16}}) ? (_pb_dec_timestamp_iso($pf->{16}[-1]) // '') : '';
			push @podcasts, {
				uuid                => $pu,
				title               => (($pf->{4} && @{$pf->{4}}) ? _pb_utf8($pf->{4}[-1]) : '') || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
				author              => ($pf->{5} && @{$pf->{5}}) ? _pb_utf8($pf->{5}[-1]) : '',
				raw_cover           => $rawImg,
				image               => $rawImg ? Slim::Web::ImageProxy::proxiedImage($rawImg) : undef,
				folder_uuid         => $fUuid,
				episodes_sort_order => ($pf->{2} && @{$pf->{2}}) ? int($pf->{2}[-1]) : 0,
				auto_start_from     => ($pf->{3} && @{$pf->{3}}) ? int($pf->{3}[-1]) : 0,
				sort_position       => ($pf->{15} && @{$pf->{15}}) ? _pb_dec_int($pf->{15}[-1]) : undef,
				date_added          => $dAdd,
				last_published      => ($pf->{8} && @{$pf->{8}}) ? (_pb_dec_timestamp_iso($pf->{8}[-1]) // '') : '',
				auto_skip_last      => ($pf->{13} && @{$pf->{13}}) ? int($pf->{13}[-1]) : 0,
			};
		}
		for my $rawFl (@{ $f->{2} || [] }) {
			my $ff = _pb_decode_fields($rawFl);
			return undef unless defined $ff;
			my $fu = ($ff->{1} && @{$ff->{1}}) ? _normalize_folder_uuid(_pb_utf8($ff->{1}[-1])) : '';
			next unless length $fu;
			my $dAdd = ($ff->{6} && @{$ff->{6}}) ? (_pb_dec_timestamp_iso($ff->{6}[-1]) // '') : '';
			push @folders, {
				folder_uuid        => $fu,
				name               => ($ff->{2} && @{$ff->{2}}) ? _pb_utf8($ff->{2}[-1]) : '',
				color              => ($ff->{3} && @{$ff->{3}}) ? int($ff->{3}[-1])      : 0,
				sort_position      => ($ff->{4} && @{$ff->{4}}) ? int($ff->{4}[-1])      : 0,
				podcasts_sort_type => ($ff->{5} && @{$ff->{5}}) ? int($ff->{5}[-1])      : 0,
				date_added         => $dAdd,
			};
		}
	}

	@folders = sort {
		($a->{sort_position} || 0) <=> ($b->{sort_position} || 0)
		|| lc($a->{name} || '') cmp lc($b->{name} || '')
	} @folders;

	my %byFolder;
	my @unfiled;
	for my $p (@podcasts) {
		if (length $p->{folder_uuid}) {
			push @{ $byFolder{ $p->{folder_uuid} } }, $p;
		} else {
			push @unfiled, $p;
		}
	}

	for my $fl (@folders) {
		my $sorted = _sort_folder_podcasts($byFolder{ $fl->{folder_uuid} } || [], $fl->{podcasts_sort_type});
		$fl->{podcasts}      = $sorted;
		$fl->{podcast_count} = scalar(@$sorted);
	}
	my $sortedUnfiled = _sort_folder_podcasts(\@unfiled, 1);

	return {
		folders          => \@folders,
		podcasts         => \@podcasts,
		unfiled_podcasts => $sortedUnfiled,
	};
}

sub _fetch_fresh_podcast_list {
	my ($accId, $ok, $fail, $deadline, $expectedEpoch) = @_;
	my $timeout = _remaining_budget($deadline, defined($deadline) ? 6 : 12);
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if defined($deadline) && $timeout <= 0;
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/podcast/list',
		[ 'Content-Type' => 'application/json' ],
		to_json({ v => 1 }),
		$timeout,
		sub {
			my $parsed = _parse_podcast_list_response($_[0]->content);
			return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'user/podcast/list'))
				unless ref($parsed) eq 'HASH';
			$ok->($parsed);
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0])) },
		0,
		$deadline,
		$expectedEpoch,
	);
}

# SyncUserFolder (Record field 5): plain proto3 primitives.
sub _encode_sync_folder_record {
	my ($fl) = @_;
	my $msg = '';
	$msg .= _pb_field_bytes(1,  $fl->{folder_uuid});
	$msg .= _pb_field_varint(2, $fl->{is_deleted} ? 1 : 0) if $fl->{is_deleted};
	$msg .= _pb_field_bytes(3,  $fl->{name} // '');
	$msg .= _pb_field_varint(4, int($fl->{color} // 0));
	$msg .= _pb_field_varint(5, int($fl->{sort_position} // 0));
	$msg .= _pb_field_varint(6, int($fl->{podcasts_sort_type} // 0));
	my $ts = _pb_enc_timestamp($fl->{date_added});
	$msg .= _pb_field_bytes(7, $ts) if length $ts;
	return _pb_field_bytes(5, $msg);
}

# SyncUserPodcast (Record field 1): google.protobuf wrapper fields.
sub _encode_sync_podcast_record {
	my ($p, $folderUuidOverride) = @_;
	my $targetFolder = defined $folderUuidOverride ? $folderUuidOverride : ($p->{folder_uuid} // '');
	$targetFolder = $DEFAULT_FOLDER_UUID unless length $targetFolder;

	my $msg = '';
	$msg .= _pb_field_bytes(1, $p->{uuid});
	$msg .= _pb_field_bytes(2, _pb_bool_value(0));
	$msg .= _pb_field_bytes(3, _pb_bool_value(1));
	$msg .= _pb_field_bytes(4, _pb_int_value(int($p->{auto_start_from})))     if defined $p->{auto_start_from};
	$msg .= _pb_field_bytes(5, _pb_int_value(int($p->{episodes_sort_order}))) if defined $p->{episodes_sort_order};
	$msg .= _pb_field_bytes(6, _pb_int_value(int($p->{auto_skip_last})))      if defined $p->{auto_skip_last};
	$msg .= _pb_field_bytes(7, _pb_string_value($targetFolder));
	$msg .= _pb_field_bytes(8, _pb_int_value(int($p->{sort_position})))       if defined $p->{sort_position};
	my $ts = _pb_enc_timestamp($p->{date_added});
	$msg .= _pb_field_bytes(9, $ts) if length $ts;
	return _pb_field_bytes(1, $msg);
}

sub _send_sync_records {
	my ($accId, $records, $ok, $fail, $deadlineArg, $expectedEpoch) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = defined($expectedEpoch) ? $expectedEpoch : account_epoch($aid);
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
		unless _account_epoch_ok($accId, $aid, $startEpoch);
	my $nowMs = _now_ms();

	my $deadline = (defined $deadlineArg && $deadlineArg > 0) ? $deadlineArg : (Time::HiRes::time() + 13.0);
	my $done = 0;
	my $timer;
	my $mutationSent = 0;
	my $invalidateOnWrite = sub {
		_bump_mutation_gen($aid);
		delete $listCache{"$aid:subs"};
		_invalidate_library_caches($aid);
	};
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	$timer = Slim::Utils::Timers::setTimer(
		undef,
		$deadline,
		sub {
			return if $done++;
			undef $timer;
			$invalidateOnWrite->() if $mutationSent && _account_epoch_ok($accId, $aid, $startEpoch);
			$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
		},
	);

	my $postUpdate = sub {
		my ($lastSyncMs) = @_;
		return if $done;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
			unless _account_epoch_ok($accId, $aid, $startEpoch);
		my $syncTimeout = _remaining_budget($deadline, 8);
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout')) if $syncTimeout <= 0;
		my $req = '';
		$req .= _pb_field_varint(1, $nowMs);
		$req .= _pb_field_varint(2, $lastSyncMs);
		$req .= _pb_field_bytes(4, 'rallarmekk-lyrion');
		for my $rec (@{ $records || [] }) {
			$req .= _pb_field_bytes(5, $rec);
		}
		$mutationSent = 1;
		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/user/sync/update',
			[ 'Content-Type' => 'application/octet-stream' ],
			$req,
			$syncTimeout,
			sub {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
					unless _account_epoch_ok($accId, $aid, $startEpoch);
				$invalidateOnWrite->();
				$finishOk->();
			},
			sub {
				$invalidateOnWrite->() if _account_epoch_ok($accId, $aid, $startEpoch);
				$finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0]));
			},
			0,
			$deadline,
			$startEpoch,
		);
	};

	my $lsaTimeout = _remaining_budget($deadline, 4);
	return $postUpdate->($nowMs) if $lsaTimeout <= 0;
	_auth_request(
		$accId, 'POST',
		'https://api.pocketcasts.com/user/last_sync_at',
		[ 'Content-Type' => 'application/json' ],
		to_json({ v => 1, m => 'Pocket Casts' }),
		$lsaTimeout,
		sub {
			my $d = _decode_json_response($_[0]->content);
			my $rawTs = ref($d) eq 'HASH' ? ($d->{lastSyncAt} // $d->{last_sync_at} // $d->{lastModified}) : undef;
			$postUpdate->(_parse_sync_timestamp_ms($rawTs, $nowMs));
		},
		sub { $postUpdate->($nowMs) },
		0,
		$deadline,
		$startEpoch,
	);
}

sub fetch_folders_and_podcasts {
	my ($accId, $force, $ok, $fail) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);

	subscription_status($accId, $force ? 1 : 0, sub {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
			unless _account_epoch_ok($accId, $aid, $startEpoch);
		my ($sub) = @_;
		if (!$sub->{has_plus}) {
			return $ok->({
				has_plus         => 0,
				tier             => $sub->{tier} || 'free',
				folders          => [],
				podcasts         => [],
				unfiled_podcasts => [],
			});
		}
		my $startFetch = sub {
			my ($fOk, $fFail) = @_;
			return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
				unless _account_epoch_ok($accId, $aid, $startEpoch);
			_fetch_fresh_podcast_list($accId, sub {
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
					unless _account_epoch_ok($accId, $aid, $startEpoch);
				my ($parsed) = @_;
				my $data = {
					has_plus         => 1,
					tier             => $sub->{tier} || 'plus',
					folders          => $parsed->{folders},
					podcasts         => $parsed->{podcasts},
					unfiled_podcasts => $parsed->{unfiled_podcasts},
				};
				$fOk->($data);
			}, $fFail, undef, $startEpoch);
		};
		_swr_fetch(
			\%folderCache, $aid, $FOLDER_CACHE_MAX, $FOLDER_CACHE_TTL,
			$aid, "folders:$aid", ($force ? 1 : 0),
			$startFetch, $ok, $fail,
		);
	}, $fail);
}

sub folder_create {
	my ($accId, $name, $opts, $ok, $fail) = @_;
	$opts = ref($opts) eq 'HASH' ? $opts : {};
	$name = defined $name ? $name : '';
	$name =~ s/^\s+|\s+$//g;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_MISSING_FOLDER_NAME')) unless length $name;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);

	my $deadline = Time::HiRes::time() + 13.0;
	my $done = 0;
	my $timer;
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	my $epochErr = sub { $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
	$timer = Slim::Utils::Timers::setTimer(undef, $deadline, sub {
		return if $done++;
		undef $timer;
		$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
	});

	subscription_status($accId, 0, sub {
		return if $done;
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my ($sub) = @_;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED')) unless $sub->{has_plus};

		_fetch_fresh_podcast_list($accId, sub {
			return if $done;
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
			my ($parsed) = @_;
			my $maxPos = -1;
			for my $fl (@{ $parsed->{folders} || [] }) {
				$maxPos = $fl->{sort_position} if ($fl->{sort_position} || 0) > $maxPos;
			}
			my $folderUuid = _generate_uuid_v4();
			my $folder = {
				folder_uuid        => $folderUuid,
				is_deleted         => 0,
				name               => $name,
				color              => int($opts->{color} // 0),
				sort_position      => $maxPos + 1,
				podcasts_sort_type => int($opts->{podcasts_sort_type} // 0),
				date_added         => time(),
			};

			my @records = (_encode_sync_folder_record($folder));
			if (ref($opts->{podcast_uuids}) eq 'ARRAY' && @{ $opts->{podcast_uuids} }) {
				my %podByUuid = map { $_->{uuid} => $_ } @{ $parsed->{podcasts} || [] };
				my %seen;
				for my $pu (@{ $opts->{podcast_uuids} }) {
					next unless _is_valid_uuid($pu) && $podByUuid{$pu} && !$seen{$pu}++;
					push @records, _encode_sync_podcast_record($podByUuid{$pu}, $folderUuid);
				}
			}

			_send_sync_records($accId, \@records, sub {
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				$finishOk->({
					ok                 => 1,
					folder_uuid        => $folderUuid,
					name               => $name,
					color              => $folder->{color},
					sort_position      => $folder->{sort_position},
					podcasts_sort_type => $folder->{podcasts_sort_type},
				});
			}, $finishFail, $deadline, $startEpoch);
		}, $finishFail, $deadline, $startEpoch);
	}, $finishFail, $deadline);
}

sub folder_rename {
	my ($accId, $folderUuid, $newName, $opts, $ok, $fail) = @_;
	$opts = ref($opts) eq 'HASH' ? $opts : {};
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless _is_valid_uuid($folderUuid);
	$newName = defined $newName ? $newName : '';
	$newName =~ s/^\s+|\s+$//g;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_MISSING_FOLDER_NAME')) unless length $newName;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);

	my $deadline = Time::HiRes::time() + 13.0;
	my $done = 0;
	my $timer;
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	my $epochErr = sub { $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
	$timer = Slim::Utils::Timers::setTimer(undef, $deadline, sub {
		return if $done++;
		undef $timer;
		$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
	});

	subscription_status($accId, 0, sub {
		return if $done;
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my ($sub) = @_;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED')) unless $sub->{has_plus};

		_fetch_fresh_podcast_list($accId, sub {
			return if $done;
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
			my ($parsed) = @_;
			my ($existing) = grep { lc($_->{folder_uuid}) eq lc($folderUuid) } @{ $parsed->{folders} || [] };
			return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless $existing;

			my $updated = {
				%$existing,
				is_deleted         => 0,
				name               => $newName,
				color              => defined($opts->{color}) ? int($opts->{color}) : $existing->{color},
				podcasts_sort_type => defined($opts->{podcasts_sort_type}) ? int($opts->{podcasts_sort_type}) : $existing->{podcasts_sort_type},
			};

			_send_sync_records($accId, [ _encode_sync_folder_record($updated) ], sub {
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				$finishOk->({
					ok                 => 1,
					folder_uuid        => $updated->{folder_uuid},
					name               => $newName,
					color              => $updated->{color},
					podcasts_sort_type => $updated->{podcasts_sort_type},
				});
			}, $finishFail, $deadline, $startEpoch);
		}, $finishFail, $deadline, $startEpoch);
	}, $finishFail, $deadline);
}

sub folder_delete {
	my ($accId, $folderUuid, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless _is_valid_uuid($folderUuid);
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);

	my $deadline = Time::HiRes::time() + 13.0;
	my $done = 0;
	my $timer;
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	my $epochErr = sub { $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
	$timer = Slim::Utils::Timers::setTimer(undef, $deadline, sub {
		return if $done++;
		undef $timer;
		$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
	});

	subscription_status($accId, 0, sub {
		return if $done;
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my ($sub) = @_;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED')) unless $sub->{has_plus};

		_fetch_fresh_podcast_list($accId, sub {
			return if $done;
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
			my ($parsed) = @_;
			my $pods = ref($parsed->{podcasts}) eq 'ARRAY' ? $parsed->{podcasts} : [];
			for my $p (@$pods) {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'corrupt podcast list'))
					unless ref($p) eq 'HASH' && defined $p->{uuid} && length $p->{uuid};
			}

			my ($existing) = grep { lc($_->{folder_uuid}) eq lc($folderUuid) } @{ $parsed->{folders} || [] };
			return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless $existing;

			my $deletedFolder = { %$existing, is_deleted => 1 };
			my @records = (_encode_sync_folder_record($deletedFolder));

			my $movedCount = 0;
			for my $p (@$pods) {
				if (lc($p->{folder_uuid} // '') eq lc($existing->{folder_uuid})) {
					push @records, _encode_sync_podcast_record($p, $DEFAULT_FOLDER_UUID);
					$movedCount++;
				}
			}

			_send_sync_records($accId, \@records, sub {
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				$finishOk->({
					ok             => 1,
					folder_uuid    => $existing->{folder_uuid},
					moved_podcasts => $movedCount,
				});
			}, $finishFail, $deadline, $startEpoch);
		}, $finishFail, $deadline, $startEpoch);
	}, $finishFail, $deadline);
}

sub folder_move_podcasts {
	my ($accId, $folderUuid, $podcastUuids, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
		unless ref($podcastUuids) eq 'ARRAY' && @$podcastUuids;

	my @cleanPods;
	my %reqSeen;
	for my $pu (@$podcastUuids) {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID'))
			unless _is_valid_uuid($pu);
		push @cleanPods, $pu unless $reqSeen{ lc($pu) }++;
	}
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID')) unless @cleanPods;

	my $targetFolder = _normalize_folder_uuid($folderUuid);
	if (defined $folderUuid && length $folderUuid && lc($folderUuid) ne lc($DEFAULT_FOLDER_UUID) && !length($targetFolder)) {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND'));
	}
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);

	my $deadline = Time::HiRes::time() + 13.0;
	my $done = 0;
	my $timer;
	my $finishOk = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$ok->(@_);
	};
	my $finishFail = sub {
		return if $done++;
		if ($timer) {
			Slim::Utils::Timers::killSpecific($timer) if Slim::Utils::Timers->can('killSpecific');
			undef $timer;
		}
		$fail->(@_);
	};
	my $epochErr = sub { $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
	$timer = Slim::Utils::Timers::setTimer(undef, $deadline, sub {
		return if $done++;
		undef $timer;
		$fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'timeout'));
	});

	subscription_status($accId, 0, sub {
		return if $done;
		return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
		my ($sub) = @_;
		return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED')) unless $sub->{has_plus};

		_fetch_fresh_podcast_list($accId, sub {
			return if $done;
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
			my ($parsed) = @_;
			my $pods = ref($parsed->{podcasts}) eq 'ARRAY' ? $parsed->{podcasts} : [];
			return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'empty podcast list'))
				unless @$pods > 0;
			my %podByUuid;
			for my $p (@$pods) {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'corrupt podcast list'))
					unless ref($p) eq 'HASH' && defined $p->{uuid} && length $p->{uuid};
				$podByUuid{ lc($p->{uuid}) } = $p;
			}

			if (length $targetFolder) {
				my ($exists) = grep { lc($_->{folder_uuid}) eq lc($targetFolder) } @{ $parsed->{folders} || [] };
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND')) unless $exists;
				$targetFolder = $exists->{folder_uuid};
			}

			# Abort if any requested podcast is missing from the fetched list (partial-list guard).
			for my $pu (@cleanPods) {
				return $finishFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'incomplete podcast list'))
					unless $podByUuid{ lc($pu) };
			}

			my @records;
			my $wireFolder = length($targetFolder) ? $targetFolder : $DEFAULT_FOLDER_UUID;
			for my $pu (@cleanPods) {
				push @records, _encode_sync_podcast_record($podByUuid{ lc($pu) }, $wireFolder);
			}

			_send_sync_records($accId, \@records, sub {
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				$finishOk->({
					ok             => 1,
					folder_uuid    => $targetFolder,
					moved_podcasts => scalar(@records),
				});
			}, $finishFail, $deadline, $startEpoch);
		}, $finishFail, $deadline, $startEpoch);
	}, $finishFail, $deadline);
}

# =============================================================================
# Filters / Playlists
# =============================================================================

# PlaylistSyncResponse: uuid, title, and podcast_uuids are plain strings, the numbers and
# booleans are google.protobuf wrappers. A missing wrapper means the default of the official app.
sub _decode_sync_user_playlist {
	my ($bytes) = @_;
	my $f = _pb_decode_fields($bytes);
	return undef unless defined $f;

	my $varint = sub {
		my ($num, $def) = @_;
		my $val = ($f->{$num} && @{$f->{$num}}) ? _pb_dec_int($f->{$num}[-1]) : undef;
		return int($val // $def // 0);
	};
	my $str = sub {
		my ($num) = @_;
		return ($f->{$num} && @{$f->{$num}}) ? _pb_utf8($f->{$num}[-1]) : '';
	};

	my @podUuids;
	my %podSeen;
	for my $raw (@{ $f->{18} || [] }) {
		my $s = _pb_utf8($raw);
		for my $part (split /,/, $s) {
			$part =~ s/^\s+|\s+$//g;
			push @podUuids, $part if _is_valid_uuid($part) && !$podSeen{$part}++;
		}
	}

	my @epOrder;
	my %ordSeen;
	for my $raw (@{ $f->{24} || [] }) {
		my $s = _pb_utf8($raw);
		for my $part (split /,/, $s) {
			$part =~ s/^\s+|\s+$//g;
			push @epOrder, $part if _is_valid_uuid($part) && !$ordSeen{$part}++;
		}
	}

	my @episodes;
	for my $rawEp (@{ $f->{25} || [] }) {
		my $ef = _pb_decode_fields($rawEp);
		return undef unless defined $ef;
		my $eu = ($ef->{1} && @{$ef->{1}}) ? _pb_utf8($ef->{1}[-1]) : '';
		my $pu = ($ef->{2} && @{$ef->{2}}) ? _pb_utf8($ef->{2}[-1]) : '';
		next unless _is_valid_uuid($eu);
		my $added = ($ef->{3} && @{$ef->{3}}) ? _pb_dec_int($ef->{3}[-1]) : undef;
		my $pub   = ($ef->{4} && @{$ef->{4}}) ? (_pb_dec_timestamp_iso($ef->{4}[-1]) // '') : '';
		my $title = ($ef->{5} && @{$ef->{5}}) ? (_pb_dec_str($ef->{5}[-1]) // '') : '';
		my $url   = ($ef->{6} && @{$ef->{6}}) ? (_pb_dec_str($ef->{6}[-1]) // '') : '';
		push @episodes, {
			uuid         => $eu,
			podcast_uuid => $pu,
			(defined $added ? (added     => $added) : ()),
			(length $pub    ? (published => $pub)   : ()),
			(length $title  ? (title     => $title) : ()),
			(length $url    ? (url       => $url)   : ()),
		};
	}

	my $rawUuid    = $str->(1);
	my $origUuid   = $str->(20);
	my $rawSortPos = ($f->{13} && @{$f->{13}}) ? _pb_dec_int($f->{13}[-1]) : undef;
	my $sortPos    = defined($rawSortPos) ? int($rawSortPos) : undef;

	return {
		uuid             => ($origUuid || $rawUuid),
		raw_uuid         => $rawUuid,
		is_deleted       => $varint->(2) ? 1 : 0,
		title            => $str->(3),
		audio_video      => $varint->(4),
		not_downloaded   => $varint->(5, 1) ? 1 : 0,
		downloaded       => $varint->(6, 1) ? 1 : 0,
		finished         => $varint->(8, 1) ? 1 : 0,
		partially_played => $varint->(9, 1) ? 1 : 0,
		unplayed         => $varint->(10, 1) ? 1 : 0,
		starred          => $varint->(11) ? 1 : 0,
		manual           => $varint->(12) ? 1 : 0,
		sort_position    => $sortPos,
		sort_type        => $varint->(14),
		icon_id          => $varint->(15),
		all_podcasts     => $varint->(16, 1) ? 1 : 0,
		filter_hours     => $varint->(17),
		podcast_uuids    => \@podUuids,
		original_uuid    => $origUuid,
		filter_duration  => $varint->(21) ? 1 : 0,
		longer_than      => $varint->(22, 20),
		shorter_than     => $varint->(23, 40),
		episode_order    => \@epOrder,
		episodes         => \@episodes,
		show_archived    => $varint->(26) ? 1 : 0,
	};
}

sub _decode_playlist_sync_response {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my $plain = _gunzip_payload($bytes);
	return undef unless defined $plain;
	my $f = _pb_decode_fields($plain);
	return undef unless defined $f;

	my @playlists;
	for my $rawPl (@{ $f->{1} || [] }) {
		my $pl = _decode_sync_user_playlist($rawPl);
		return undef unless defined $pl;
		next if $pl->{is_deleted};
		next unless _is_valid_uuid($pl->{uuid});
		push @playlists, $pl;
	}

	@playlists = sort {
		my $ad = defined($a->{sort_position}) ? 0 : 1;
		my $bd = defined($b->{sort_position}) ? 0 : 1;
		$ad <=> $bd
		|| (($a->{sort_position} // 0) <=> ($b->{sort_position} // 0))
		|| lc($a->{title} || '') cmp lc($b->{title} || '')
	} @playlists;

	return \@playlists;
}

sub _build_smart_rule_ctx {
	my ($pl, $subsSet) = @_;
	my $hasSubsFilter = (ref($subsSet) eq 'HASH' && %$subsSet) ? 1 : 0;
	my %selectedPods  = map { lc($_) => 1 } @{ $pl->{podcast_uuids} || [] };
	my $usePodFilter  = (!$pl->{all_podcasts} && %selectedPods) ? 1 : 0;

	my $wantUnplayed  = $pl->{unplayed}         ? 1 : 0;
	my $wantPartial   = $pl->{partially_played} ? 1 : 0;
	my $wantFinished  = $pl->{finished}         ? 1 : 0;
	my $useStatusRule = ($wantUnplayed || $wantPartial || $wantFinished) ? 1 : 0;

	my $av         = int($pl->{audio_video} || 0);
	my $fh         = int($pl->{filter_hours} || 0);
	my $cutoffSec  = $fh > 0 ? (_now() - ($fh * 3600)) : 0;
	my $useDurRule = $pl->{filter_duration} ? 1 : 0;
	my $minSec     = int($pl->{longer_than}  || 0) * 60;
	my $maxSec     = int($pl->{shorter_than} || 0) * 60 + 59;

	return {
		subs_set       => $subsSet,
		has_subs       => $hasSubsFilter,
		selected_pods  => \%selectedPods,
		use_pod_filter => $usePodFilter,
		show_archived  => $pl->{show_archived} ? 1 : 0,
		starred        => $pl->{starred} ? 1 : 0,
		want_unplayed  => $wantUnplayed,
		want_partial   => $wantPartial,
		want_finished  => $wantFinished,
		use_status     => $useStatusRule,
		av             => $av,
		cutoff_sec     => $cutoffSec,
		use_dur        => $useDurRule,
		min_sec        => $minSec,
		max_sec        => $maxSec,
	};
}

sub _episode_matches_smart_rules {
	my ($pl, $ep, $subsSet, $ctx) = @_;
	return 0 unless ref($pl) eq 'HASH' && ref($ep) eq 'HASH' && $ep->{uuid};
	$ctx ||= _build_smart_rule_ctx($pl, $subsSet);

	my $pu = $ep->{podcast_uuid} // '';

	# 1. FollowedPodcastRule
	if ($ctx->{has_subs}) {
		return 0 unless length($pu) && $ctx->{subs_set}{$pu};
	}

	# 2. NonArchivedRule
	return 0 if !$ctx->{show_archived} && $ep->{archived};

	# 3. PodcastsRule
	if ($ctx->{use_pod_filter}) {
		return 0 unless length($pu) && $ctx->{selected_pods}{ lc($pu) };
	}

	# 4. StarredRule
	if ($ctx->{starred}) {
		return 0 unless $ep->{starred};
	}

	# 5. EpisodeStatusRule (0/1 = unplayed, 2 = partially_played, 3 = finished)
	if ($ctx->{use_status}) {
		my $st   = int($ep->{status} // 0);
		my $okSt = 0;
		$okSt = 1 if $ctx->{want_unplayed} && ($st == 0 || $st == 1);
		$okSt = 1 if $ctx->{want_partial}  && $st == 2;
		$okSt = 1 if $ctx->{want_finished} && $st == 3;
		return 0 unless $okSt;
	}

	# 6. MediaTypeRule (1 = audio, 2 = video)
	if ($ctx->{av} == 1 || $ctx->{av} == 2) {
		my $isVideo = (($ep->{file_type} // '') =~ m{^video/}i) ? 1 : 0;
		return 0 if $ctx->{av} == 1 && $isVideo;
		return 0 if $ctx->{av} == 2 && !$isVideo;
	}

	# 7. ReleaseDateRule (filter_hours * 3600)
	if ($ctx->{cutoff_sec} > 0) {
		my $pubMs  = _parse_sync_timestamp_ms($ep->{published}, 0);
		my $pubSec = $pubMs > 0 ? ($pubMs / 1000) : 0;
		return 0 unless $pubSec >= $ctx->{cutoff_sec};
	}

	# 8. EpisodeDurationRule (minutes: longer_than*60 .. shorter_than*60 + 59)
	if ($ctx->{use_dur}) {
		my $dur = int($ep->{duration} || 0);
		return 0 if $dur < $ctx->{min_sec} || $dur > $ctx->{max_sec};
	}

	return 1;
}

sub _evaluate_smart_playlist_rules {
	my ($pl, $candidates, $subsSet) = @_;
	return [] unless ref($pl) eq 'HASH' && ref($candidates) eq 'ARRAY';

	my $ctx = _build_smart_rule_ctx($pl, $subsSet);
	my @matched;
	for my $ep (@$candidates) {
		next unless _episode_matches_smart_rules($pl, $ep, $subsSet, $ctx);
		push @matched, $ep;
	}

	my $sorted = _sort_playlist_episodes(\@matched, $pl->{sort_type});
	if (scalar(@$sorted) > $MAX_SMART_FILTER_EPISODES) {
		$sorted = [ @$sorted[0 .. $MAX_SMART_FILTER_EPISODES - 1] ];
	}
	return $sorted;
}

# 0 = newest, 1 = oldest, 2 = shortest, 3 = longest; 4 (drag and drop) falls back to newest.
sub _sort_playlist_episodes {
	my ($list, $sortType) = @_;
	my $st  = int($sortType || 0);
	my @eps = @{ $list || [] };
	if ($st == 1) {
		@eps = sort { ($a->{published} || '') cmp ($b->{published} || '') } @eps;
	} elsif ($st == 2) {
		@eps = sort { ($a->{duration} || 0) <=> ($b->{duration} || 0) } @eps;
	} elsif ($st == 3) {
		@eps = sort { ($b->{duration} || 0) <=> ($a->{duration} || 0) } @eps;
	} else {
		@eps = sort { ($b->{published} || '') cmp ($a->{published} || '') } @eps;
	}
	return \@eps;
}

sub fetch_playlists {
	my ($accId, $force, $ok, $fail) = @_;
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid = $acc->{id} || $accId || 'default';

	my $startFetch = sub {
		my ($fOk, $fFail) = @_;
		my $reqBody = _pb_field_bytes(1, '2') . _pb_field_bytes(2, 'Pocket Casts');
		_auth_request(
			$accId, 'POST',
			'https://api.pocketcasts.com/user/playlist/list',
			[ 'Content-Type' => 'application/octet-stream' ],
			$reqBody,
			14,
			sub {
				my $list = _decode_playlist_sync_response($_[0]->content);
				return $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', 'user/playlist/list'))
					unless defined $list;
				$fOk->($list);
			},
			sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_HTTP', $_[0])) },
		);
	};

	_swr_fetch(
		\%playlistCache, $aid, $PLAYLIST_CACHE_MAX, $PLAYLIST_CACHE_TTL,
		$aid, "playlists:$aid", ($force ? 1 : 0),
		$startFetch, $ok, $fail,
	);
}

sub playlist_episodes {
	my ($accId, $plUuid, $opts, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_PLAYLIST_NOT_FOUND')) unless _is_valid_uuid($plUuid);
	my $acc = get_account($accId)
		or return $fail->($accId ? _tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $accId) : _tr('PLUGIN_TRMPOCKETCASTS_ERR_NO_PROFILE_ACCOUNT'));
	my $aid        = $acc->{id} || $accId || 'default';
	my $startEpoch = account_epoch($aid);

	$opts = ref($opts) eq 'HASH' ? $opts : {};
	my $force  = $opts->{force} ? 1 : 0;
	my $offset = int($opts->{offset} || 0);
	$offset = 0 if $offset < 0;
	my $limit  = (defined $opts->{limit} && $opts->{limit} =~ /^\d+$/ && $opts->{limit} > 0) ? int($opts->{limit}) : 100;
	$limit = 500 if $limit > 500;

	fetch_playlists($accId, $force, sub {
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid))
			unless _account_epoch_ok($accId, $aid, $startEpoch);
		my ($playlists) = @_;
		my ($pl) = grep {
			lc($_->{uuid} // '') eq lc($plUuid)
			|| (defined($_->{raw_uuid}) && length($_->{raw_uuid}) && lc($_->{raw_uuid}) eq lc($plUuid))
		} @{ $playlists || [] };
		return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_PLAYLIST_NOT_FOUND')) unless $pl;

		if (!$pl->{manual} && $pl->{downloaded} && !$pl->{not_downloaded}) {
			return $ok->({
				playlist         => $pl,
				uuid             => $pl->{uuid},
				title            => $pl->{title},
				manual           => 0,
				download_only    => 1,
				limited          => 0,
				scanned_podcasts => 0,
				total_podcasts   => 0,
				total_episodes   => 0,
				offset           => $offset,
				limit            => $limit,
				has_more         => 0,
				episodes         => [],
			});
		}

		my $sliceAndEmit = sub {
			my ($allEps, $meta) = @_;
			$allEps = ref($allEps) eq 'ARRAY' ? $allEps : [];
			$meta   = ref($meta) eq 'HASH'    ? $meta   : {};
			my $total = scalar(@$allEps);
			my @slice;
			if ($offset < $total) {
				my $end = $offset + $limit - 1;
				$end = $total - 1 if $end >= $total;
				@slice = @$allEps[$offset .. $end];
			}
			$ok->({
				playlist         => $pl,
				uuid             => $pl->{uuid},
				title            => $pl->{title},
				manual           => $pl->{manual} ? 1 : 0,
				download_only    => 0,
				limited          => $meta->{limited} ? 1 : 0,
				scanned_podcasts => int($meta->{scanned_podcasts} || 0),
				total_podcasts   => int($meta->{total_podcasts}   || 0),
				total_episodes   => $total,
				offset           => $offset,
				limit            => $limit,
				has_more         => ($offset + scalar(@slice) < $total) ? 1 : 0,
				episodes         => \@slice,
			});
		};

		my $evalKey = "$aid:$pl->{uuid}";

		my $startEval = sub {
			my ($fOk, $fFail, $isBg) = @_;
			my $epochErr = sub { $fFail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $aid)) };
			return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);

			if ($pl->{manual}) {
				my @rawEps = @{ $pl->{episodes} || [] };
				if (!@rawEps) {
					return $fOk->({ episodes => [], limited => 0, scanned_podcasts => 0, total_podcasts => 0 });
				}
				my %entByUuid = map { $_->{uuid} => $_ } grep { ref($_) eq 'HASH' && _is_valid_uuid($_->{uuid}) } @rawEps;
				my @pairs = grep { _is_valid_uuid($_->{uuid}) && _is_valid_uuid($_->{podcast_uuid}) } @rawEps;

				my $buildManual = sub {
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my ($map) = @_;
					$map = ref($map) eq 'HASH' ? $map : {};
					my %seen;
					my @ordered;
					my $resolveEntry = sub {
						my ($eu) = @_;
						my $he  = $map->{$eu};
						my $ent = $entByUuid{$eu};
						my $ep;
						if (ref($he) eq 'HASH') {
							$ep = { %$he };
							if (ref($ent) eq 'HASH') {
								$ep->{title}     = $ent->{title}     if $ep->{no_title} && defined $ent->{title} && length $ent->{title};
								$ep->{published} = $ent->{published} if (!defined $ep->{published} || !length $ep->{published}) && defined $ent->{published} && length $ent->{published};
								$ep->{url}       = $ent->{url}       if (!defined $ep->{url} || !length $ep->{url}) && _is_valid_audio_url($ent->{url});
							}
						} elsif (ref($ent) eq 'HASH' && ((defined $ent->{title} && length $ent->{title}) || _is_valid_audio_url($ent->{url}))) {
							$ep = _parse_episode({
								uuid         => $eu,
								podcast_uuid => $ent->{podcast_uuid},
								title        => $ent->{title},
								published    => $ent->{published},
								url          => $ent->{url},
							});
						}
						return $ep;
					};

					for my $eu (@{ $pl->{episode_order} || [] }) {
						next if $seen{$eu}++;
						my $ep = $resolveEntry->($eu) or next;
						next if !$pl->{show_archived} && $ep->{archived};
						push @ordered, $ep;
					}
					for my $ent (@rawEps) {
						my $eu = $ent->{uuid};
						next if $seen{$eu}++;
						my $ep = $resolveEntry->($eu) or next;
						next if !$pl->{show_archived} && $ep->{archived};
						push @ordered, $ep;
					}
					my $list = $pl->{sort_type} == 4 ? \@ordered : _sort_playlist_episodes(\@ordered, $pl->{sort_type});
					$fOk->({ episodes => $list, limited => 0, scanned_podcasts => 0, total_podcasts => 0 });
				};

				return $buildManual->({}) unless @pairs;
				return _fetch_episodes_by_uuids($accId, \@pairs, $buildManual, $fFail, undef, $startEpoch);
			}

			my %candByUuid;
			my %knownSeen;
			my $allowUnknown   = 1;
			my $trackKnownSeen = 1;
			my $baseRuleCtx    = _build_smart_rule_ctx($pl, undef);
			my $pruneCandidates = sub {
				return unless scalar(keys %candByUuid) > 1_000;
				my $sorted = _sort_playlist_episodes([ values %candByUuid ], $pl->{sort_type});
				my $keep   = scalar(@$sorted) > $MAX_SMART_FILTER_EPISODES ? $MAX_SMART_FILTER_EPISODES : scalar(@$sorted);
				%candByUuid = ();
				for (my $i = 0; $i < $keep; $i++) {
					my $ep = $sorted->[$i];
					$candByUuid{ $ep->{uuid} } = $ep;
				}
			};
			my $addCandidates = sub {
				my ($list, $ruleCtx) = @_;
				my $ctx = $ruleCtx || $baseRuleCtx;
				for my $ep (@{ $list || [] }) {
					next unless ref($ep) eq 'HASH' && $ep->{uuid};
					my $u   = $ep->{uuid};
					my $cur = $candByUuid{$u};
					if (!$ep->{state_known}) {
						next if !$allowUnknown || $knownSeen{$u} || defined $cur;
						next unless _episode_matches_smart_rules($pl, $ep, $ctx->{subs_set}, $ctx);
						$candByUuid{$u} = $ep;
					} else {
						$knownSeen{$u} = 1 if $trackKnownSeen;
						next if $cur && $cur->{state_known};
						if (_episode_matches_smart_rules($pl, $ep, $ctx->{subs_set}, $ctx)) {
							$candByUuid{$u} = $ep;
						} elsif ($cur) {
							delete $candByUuid{$u};
						}
					}
				}
				$pruneCandidates->() if scalar(keys %candByUuid) > 1_000;
			};

			# Smart filter with starred rule: starred tab already contains all starred episodes.
			if ($pl->{starred}) {
				my $subsSet = {};
				my @tabs = ('starred', 'new_releases', 'in_progress');
				push @tabs, 'history' if $pl->{finished};
				my $failed;
				my $remaining = 1 + scalar(@tabs);
				my $doneStep = sub {
					$remaining--;
					return if $remaining > 0;
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my @cands = values %candByUuid;
					return $fFail->($failed) if defined $failed && ($isBg || !@cands);
					my $matched = _evaluate_smart_playlist_rules($pl, \@cands, $subsSet);
					my $val     = { episodes => $matched, limited => 0, scanned_podcasts => 0, total_podcasts => 0 };
					$fOk->($val, defined($failed) ? 1 : 0);
				};

				_get_subs_set($accId, sub {
					$subsSet = $_[0] || {};
					$doneStep->();
				});
				for my $t (@tabs) {
					fetch_tab($accId, $t, 0, sub {
						$addCandidates->($_[0]) if _account_epoch_ok($accId, $aid, $startEpoch);
						$doneStep->();
					}, sub {
						$failed = $_[0] // '';
						$doneStep->();
					});
				}
				return;
			}

			# Smart filter (!$pl->{manual} && !$pl->{starred}):
			# 1. Fetch subs, new_releases, in_progress, and (if finished) history.
			# 2. Harvest warm podcast caches immediately (0 network calls).
			# 3. Fetch cold podcasts in non-blocking batches of 4, capped at $MAX_FILTER_COLD_FETCHES and 7s wall-clock budget.
			my @subsOrder;
			my %subsSet;
			my @tabs = ('new_releases', 'in_progress');
			push @tabs, 'history' if $pl->{finished};

			my $failed;
			my $subsFailed;
			my $phase1Remaining = 1 + scalar(@tabs);
			my $onPhase1Done = sub {
				$phase1Remaining--;
				return if $phase1Remaining > 0;
				return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
				# Without the subscriptions the list would look complete while most podcasts are missing.
				return $fFail->($subsFailed) if defined $subsFailed;

				# Release Phase 1 tracking before Phase 2 so large scans use zero extra memory.
				%knownSeen      = ();
				$allowUnknown   = 0;
				$trackKnownSeen = 0;

				my %allowPods = map { lc($_) => 1 } grep { _is_valid_uuid($_) } @{ $pl->{podcast_uuids} || [] };
				my @targetPods;
				if ($pl->{all_podcasts} || !%allowPods) {
					@targetPods = @subsOrder;
				} else {
					my %seenPod;
					for my $pu (@{ $pl->{podcast_uuids} || [] }) {
						next unless _is_valid_uuid($pu) && !$seenPod{ lc($pu) }++;
						push @targetPods, $pu;
					}
				}

				my $totalTargetPods = scalar(@targetPods);
				my $warmCount       = 0;
				my $phase2Ctx       = _build_smart_rule_ctx($pl, \%subsSet);
				# Unknown account state looks like "unplayed": never match rules against such episodes.
				my $stateKnown = sub {
					my ($eps) = @_;
					return !grep { !$_->{state_known} } @{ $eps || [] };
				};
				my @coldPods;
				for my $pu (@targetPods) {
					if (_pod_not_found_is_fresh("$aid:$pu")) {
						$warmCount++;
						next;
					}
					my $cached = _pod_cache_get("$aid:$pu");
					if ($cached && $stateKnown->($cached->{episodes})) {
						$addCandidates->($cached->{episodes}, $phase2Ctx);
						$warmCount++;
					} else {
						push @coldPods, $pu;
					}
				}

				my $fetchedOkCount    = 0;
				my $anyPodFetchFailed = 0;

				my $finished = 0;
				my $runBatch;
				my $hangTimer;
				my $yieldTimer;
				my $finishSmart = sub {
					return if $finished++;
					Slim::Utils::Timers::killSpecific($hangTimer)  if $hangTimer  && Slim::Utils::Timers->can('killSpecific');
					Slim::Utils::Timers::killSpecific($yieldTimer) if $yieldTimer && Slim::Utils::Timers->can('killSpecific');
					undef $hangTimer;
					undef $yieldTimer;
					undef $runBatch;    # break the closure cycle, or every scan leaks its episodes
					return $epochErr->() unless _account_epoch_ok($accId, $aid, $startEpoch);
					my @cands = values %candByUuid;
					if ($isBg && (defined($failed) || $anyPodFetchFailed)) {
						return $fFail->($failed || 'partial podcast scan failed');
					}
					return $fFail->($failed) if defined $failed && !@cands;
					my $scannedPods = $warmCount + $fetchedOkCount;
					my $limited     = ($scannedPods < $totalTargetPods || $anyPodFetchFailed || defined $failed) ? 1 : 0;
					my $matched     = _evaluate_smart_playlist_rules($pl, \@cands, \%subsSet);
					my $val         = {
						episodes         => $matched,
						limited          => $limited,
						scanned_podcasts => $scannedPods,
						total_podcasts   => $totalTargetPods,
					};
					my $noCache = (defined($failed) || $anyPodFetchFailed) ? 1 : 0;
					$fOk->($val, $noCache);
				};

				return $finishSmart->() unless @coldPods;

				my @toFetch = scalar(@coldPods) > $MAX_FILTER_COLD_FETCHES
					? @coldPods[0 .. $MAX_FILTER_COLD_FETCHES - 1]
					: @coldPods;
				my $deadline  = Time::HiRes::time() + 7.0;
				my $batchSize = 4;
				my $nextIdx   = 0;

				# A batch that hangs must not keep the client waiting past its own time limit.
				$hangTimer = Slim::Utils::Timers::setTimer(undef, $deadline + 3, sub {
					return if $finished;
					undef $hangTimer;
					$anyPodFetchFailed = 1;
					$finishSmart->();
				});

				$runBatch = sub {
					if (!_account_epoch_ok($accId, $aid, $startEpoch)) {
						return $finishSmart->();
					}
					if ($nextIdx >= scalar(@toFetch) || Time::HiRes::time() >= $deadline) {
						return $finishSmart->();
					}
					my $endIdx = $nextIdx + $batchSize - 1;
					$endIdx = $#toFetch if $endIdx > $#toFetch;
					my @batch = @toFetch[$nextIdx .. $endIdx];
					$nextIdx = $endIdx + 1;

					my $batchRem = scalar(@batch);
					my $onPodDone = sub {
						$batchRem--;
						return if $batchRem > 0 || $finished;
						if (!_account_epoch_ok($accId, $aid, $startEpoch)) {
							return $finishSmart->();
						}
						Slim::Utils::Timers::killSpecific($yieldTimer) if $yieldTimer && Slim::Utils::Timers->can('killSpecific');
						$yieldTimer = Slim::Utils::Timers::setTimer(undef, Time::HiRes::time(), sub {
							$yieldTimer = undef;
							return if $finished || !$runBatch;
							$runBatch->();
						});
					};

					for my $pu (@batch) {
						podcast_episodes($accId, $pu, sub {
							my ($res) = @_;
							return if $finished;
							return $finishSmart->() unless _account_epoch_ok($accId, $aid, $startEpoch);
							if (ref($res) eq 'HASH' && $stateKnown->($res->{episodes})) {
								$addCandidates->($res->{episodes}, $phase2Ctx);
								$fetchedOkCount++;
							} else {
								$anyPodFetchFailed = 1;
							}
							$onPodDone->();
						}, sub {
							my ($err) = @_;
							$err = '' unless defined $err;
							return if $finished;
							return $finishSmart->() unless _account_epoch_ok($accId, $aid, $startEpoch);
							if ($err =~ /\b404\b/) {
								_lru_put(\%podNotFoundCache, "$aid:$pu", { time => _now() }, $POD_NOT_FOUND_MAX);
								$fetchedOkCount++;
							} else {
								$anyPodFetchFailed = 1;
							}
							$onPodDone->();
						}, { force => 1, offset => 0, limit => 500, include_archived => ($pl->{show_archived} ? 1 : 0) });
					}
				};

				$runBatch->();
			};

			fetch_tab($accId, 'subs', 0, sub {
				if (_account_epoch_ok($accId, $aid, $startEpoch)) {
					my ($items) = @_;
					my %seenSub;
					for my $p (@{ $items || [] }) {
						next unless ref($p) eq 'HASH' && _is_valid_uuid($p->{uuid});
						next if $seenSub{ $p->{uuid} }++;
						push @subsOrder, $p->{uuid};
						$subsSet{ $p->{uuid} } = 1;
					}
				}
				$onPhase1Done->();
			}, sub {
				$subsFailed = $_[0] // '';
				$onPhase1Done->();
			});

			for my $t (@tabs) {
				fetch_tab($accId, $t, 0, sub {
					$addCandidates->($_[0]) if _account_epoch_ok($accId, $aid, $startEpoch);
					$onPhase1Done->();
				}, sub {
					$failed = $_[0] // '';
					$onPhase1Done->();
				});
			}
		};

		_swr_fetch(
			\%playlistEvalCache, $evalKey, $PLAYLIST_EVAL_CACHE_MAX, $PLAYLIST_EVAL_TTL,
			$aid, "pl_eval:$evalKey", $force,
			$startEval,
			sub { my ($ce) = @_; $sliceAndEmit->($ce->{episodes}, $ce); },
			$fail,
		);
	}, $fail);
}

1;
