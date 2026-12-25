package Plugins::TrmPocketCasts::Api;

# Pocket Casts-klient for Lyrion (støtter flere kontoer, Påbegynt / Up Next /
# Nye episoder / Abonnementer, gzippet episodeliste per podkast og toveis synk).

use strict;
use warnings;

use File::Temp qw(tempfile);
use JSON::XS::VersionOneAndTwo;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Web::ImageProxy;

my $log   = logger('plugin.trmpocketcasts');
my $prefs = preferences('plugin.trmpocketcasts');
my $UA    = 'TRM-PocketCasts/2.0';

sub _tr {
	my ($tok, @args) = @_;
	my $s = string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my %listCache;   # "$accId:$tab" => { time => epoch, items => [...] }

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

sub _pod_jpg {
	my ($podUuid) = @_;
	return undef unless $podUuid && $podUuid =~ /^[0-9a-f-]+$/i;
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
	my $puuid = $e->{podcastUuid} || $e->{podcast_uuid} || $podUuidFallback || '';
	my $raw_img = _pod_jpg($puuid);
	return {
		uuid          => $e->{uuid},
		podcast_uuid  => $puuid,
		podcast_title => $e->{podcastTitle} || $podTitleFallback || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST'),
		title         => $e->{title} || 'Episode',
		url           => $e->{url} || '',
		duration      => int($e->{duration} || 0),
		pos           => int($e->{playedUpTo} || 0),
		status        => int($e->{playingStatus} || 0),
		published     => $e->{published} || '',
		raw_cover     => $raw_img,
		image         => $raw_img ? Slim::Web::ImageProxy::proxiedImage($raw_img) : undef,
	};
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
		'User-Agent'    => $UA,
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
		die "inflate init
" unless $i;
		my $in = $gz;
		$st = $i->inflate($in, $out);
		die "inflate $st
" unless $st == Compress::Raw::Zlib::Z_STREAM_END() || $st == Compress::Raw::Zlib::Z_OK();
		1;
	} or do {
		$log->info("TRM: gzip i minnet feilet ($@), bruker /bin/gzip");
		return undef;
	};
	return $out;
}

sub podcast_episodes {
	my ($accId, $podUuid, $ok, $fail) = @_;
	return $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_INVALID_PODCAST_ID')) unless $podUuid && $podUuid =~ /^[0-9a-f-]+$/i;

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $raw = $_[0]->content;
			if (defined $raw && substr($raw, 0, 2) eq "\x1f\x8b") {
				# Pakk ut i minnet med Compress::Raw::Zlib (ikke Compress::Zlib, se Zlib-fella på Pi-en).
				# Reserve: /bin/gzip med egen fil per kall.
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
				$raw = $out if defined $out;
			}
			my $d = eval { from_json($raw) };
			$d = {} unless ref($d) eq 'HASH';
			my $p = ref($d->{podcast}) eq 'HASH' ? $d->{podcast} : {};
			my $ptitle = $p->{title} || _tr('PLUGIN_TRMPOCKETCASTS_PODCAST');
			my @eps;
			for my $e (@{ $p->{episodes} || [] }) {
				last if @eps >= 40;
				my $ep = _parse_episode($e, $ptitle, $podUuid);
				push @eps, $ep if $ep && $ep->{url};
			}
			# Flett inn brukerens lagrede posisjoner fra in_progress
			fetch_tab($accId, 'in_progress', 0, sub {
				my ($inprog) = @_;
				my %pmap = map { $_->{uuid} => $_ } @$inprog;
				for my $ep (@eps) {
					if (my $m = $pmap{ $ep->{uuid} }) {
						$ep->{pos}    = $m->{pos};
						$ep->{status} = $m->{status};
					}
				}
				$ok->({ title => $ptitle, uuid => $podUuid, episodes => \@eps });
			}, sub {
				$ok->({ title => $ptitle, uuid => $podUuid, episodes => \@eps });
			});
		},
		sub { $fail->(_tr('PLUGIN_TRMPOCKETCASTS_ERR_FETCH_PODCAST', $_[1])) },
		{ timeout => 14 },
	)->get("https://podcast-api.pocketcasts.com/podcast/full/$podUuid", 'Accept-Encoding' => 'identity', 'User-Agent' => $UA);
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
		'User-Agent'    => $UA,
		$body,
	);
}

1;
