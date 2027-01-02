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
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;

use Plugins::TrmPocketCasts::Api;

my $log = logger('plugin.trmpocketcasts');
my $P   = 'Plugins::TrmPocketCasts::Plugin';
my $SCHEME = 'trmpc';

my $ITEM_META_MAX = 500;
my $EP_CACHE_MAX  = 500;
my $appCacheSeq   = 0;

my %itemMeta;     # trmpc://-adresse => { title, artist, cover }
my %itemMetaSeq;  # trmpc://-adresse => accessed seq
my %epCache;      # "$acc:$ep_uuid" => episode fra siste liste (lydfil og posisjon)
my %epCacheSeq;   # "$acc:$ep_uuid" => accessed seq

sub clear_account_cache {
	my ($acc) = @_;
	return unless defined $acc && length $acc;
	for my $k (grep { /^\Q$acc\E:/ } keys %epCache) {
		delete $epCache{$k};
		delete $epCacheSeq{$k};
	}
	my $esc    = uri_escape_utf8($acc);
	my $prefix = "$SCHEME://$esc/";
	for my $k (grep { index($_, $prefix) == 0 } keys %itemMeta) {
		delete $itemMeta{$k};
		delete $itemMetaSeq{$k};
	}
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

sub metaFor {
	my ($url) = @_;
	return undef unless defined $url && exists $itemMeta{$url};
	$itemMetaSeq{$url} = ++$appCacheSeq;
	return $itemMeta{$url};
}

sub _remember {
	my ($url, $meta) = @_;
	return unless defined $url && length $url;
	$itemMeta{$url}    = $meta;
	$itemMetaSeq{$url} = ++$appCacheSeq;
	while (scalar(keys %itemMeta) > $ITEM_META_MAX) {
		my ($oldest) = sort { ($itemMetaSeq{$a} || 0) <=> ($itemMetaSeq{$b} || 0) } keys %itemMeta;
		last unless defined $oldest;
		delete $itemMeta{$oldest};
		delete $itemMetaSeq{$oldest};
	}
}

sub _ep_cache_put {
	my ($key, $ep) = @_;
	return unless defined $key && length $key;
	$epCache{$key}    = $ep;
	$epCacheSeq{$key} = ++$appCacheSeq;
	while (scalar(keys %epCache) > $EP_CACHE_MAX) {
		my ($oldest) = sort { ($epCacheSeq{$a} || 0) <=> ($epCacheSeq{$b} || 0) } keys %epCache;
		last unless defined $oldest;
		delete $epCache{$oldest};
		delete $epCacheSeq{$oldest};
	}
}

sub _fmtTime {
	my ($client, $s) = @_;
	$s = int($s || 0);
	return _tr($client, 'PLUGIN_TRMPOCKETCASTS_FMT_HM', int($s / 3600), int(($s % 3600) / 60)) if $s >= 3600;
	return _tr($client, 'PLUGIN_TRMPOCKETCASTS_FMT_M', int($s / 60));
}

sub _fmtClock {
	my ($s) = @_;
	$s = int($s || 0);
	$s = 0 if $s < 0;
	my $h = int($s / 3600);
	my $m = int(($s % 3600) / 60);
	my $sec = $s % 60;
	return $h > 0 ? sprintf('%d:%02d:%02d', $h, $m, $sec) : sprintf('%02d:%02d', $m, $sec);
}

sub _epItem {
	my ($client, $acc, $ep, $withPod) = @_;
	_ep_cache_put("$acc:$ep->{uuid}", $ep) if defined $ep->{uuid} && length $ep->{uuid};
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

# Lyrion walks a menu path from the top for every level opened, so opening a "back" link below
# an action would run the action again. Levels that are only passed through ask for one item.
sub _runOnce {
	my ($args, $action, $ok, $fail) = @_;
	return $ok->({}) if ref($args) eq 'HASH' && defined $args->{quantity} && $args->{quantity} == 1;
	$action->($ok, $fail);
}

sub _upNextActionFeed {
	my ($acc, $op, $params, $okTok, $backUrl, $backTok) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::up_next_mutate($acc, $op, $params || {}, @_) }, sub {
			my @items = (
				{ name => _tr($client, $okTok), type => 'text' },
			);
			if ($backUrl && $backTok) {
				push @items, { name => _tr($client, $backTok), type => 'link', url => $backUrl };
			}
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _upNextClearConfirmFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb) = @_;
		$cb->({ items => [
			{
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CONFIRM_CLEAR_UP_NEXT'),
				type => 'link',
				url  => _upNextActionFeed(
					$acc, 'clear', {},
					'PLUGIN_TRMPOCKETCASTS_UP_NEXT_CLEARED',
				),
			},
			{
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CANCEL'),
				type => 'link',
				url  => _tabFeed($acc, 'up_next'),
			},
		] });
	};
}

sub _upNextEpManageFeed {
	my ($acc, $ep, $idx, $total) = @_;
	return sub {
		my ($client, $cb) = @_;
		my @items;
		my $manageUrl = _upNextManageFeed($acc);
		if ($idx > 0) {
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MOVE_UP'),
				type => 'link',
				url  => _upNextActionFeed(
					$acc, 'move', { uuid => $ep->{uuid}, dir => 'up' },
					'PLUGIN_TRMPOCKETCASTS_UP_NEXT_UPDATED',
					$manageUrl, 'PLUGIN_TRMPOCKETCASTS_MANAGE_UP_NEXT',
				),
			};
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MOVE_TO_TOP'),
				type => 'link',
				url  => _upNextActionFeed(
					$acc, 'move', { uuid => $ep->{uuid}, dir => 'top' },
					'PLUGIN_TRMPOCKETCASTS_UP_NEXT_UPDATED',
					$manageUrl, 'PLUGIN_TRMPOCKETCASTS_MANAGE_UP_NEXT',
				),
			};
		}
		if ($idx < $total - 1) {
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MOVE_DOWN'),
				type => 'link',
				url  => _upNextActionFeed(
					$acc, 'move', { uuid => $ep->{uuid}, dir => 'down' },
					'PLUGIN_TRMPOCKETCASTS_UP_NEXT_UPDATED',
					$manageUrl, 'PLUGIN_TRMPOCKETCASTS_MANAGE_UP_NEXT',
				),
			};
		}
		push @items, {
			name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_REMOVE_FROM_UP_NEXT'),
			type => 'link',
			url  => _upNextActionFeed(
				$acc, 'remove', { uuid => $ep->{uuid} },
				'PLUGIN_TRMPOCKETCASTS_UP_NEXT_UPDATED',
			),
		};
		if ($ep->{podcast_uuid} && $ep->{uuid}) {
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_SHOW_NOTES_AND_CHAPTERS'),
				type => 'link',
				url  => _epDetailsFeed($acc, $ep),
			};
		}
		$cb->({ items => \@items });
	};
}

sub _upNextManageFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_tab($acc, 'up_next', 0, sub {
			my ($items) = @_;
			my @eps = @{ $items || [] };
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES_HERE'), type => 'text' } ] })
				unless @eps;
			my $total = scalar(@eps);
			my @out;
			for my $i (0 .. $#eps) {
				my $ep = $eps[$i];
				push @out, {
					name  => ($i + 1) . '. ' . ($ep->{title} || ''),
					line1 => ($i + 1) . '. ' . ($ep->{title} || ''),
					line2 => $ep->{podcast_title} || '',
					type  => 'link',
					image => $ep->{image},
					url   => _upNextEpManageFeed($acc, $ep, $i, $total),
				};
			}
			$cb->({ items => \@out });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _epShowNotesFeed {
	my ($notes) = @_;
	return sub {
		my ($client, $cb) = @_;
		my $text = $notes // '';
		$text =~ s/^\s+|\s+$//g;
		my @items;
		if (length $text) {
			for my $para (split /\n+/, $text) {
				$para =~ s/^\s+|\s+$//g;
				push @items, { name => $para, type => 'text' } if length $para;
			}
		}
		push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_SHOW_NOTES'), type => 'text' } unless @items;
		$cb->({ items => \@items });
	};
}

sub _epChaptersFeed {
	my ($acc, $ep, $chapters) = @_;
	return sub {
		my ($client, $cb) = @_;
		_ep_cache_put("$acc:$ep->{uuid}", $ep) if $ep->{uuid};
		my @items;
		my $ci = 0;
		for my $ch (@{ $chapters || [] }) {
			my $start = int($ch->{start} || 0);
			my $title = $ch->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PART_N', $ci + 1);
			my $label = _fmtClock($start) . ' · ' . $title;
			my $url   = _url($acc, 'ep', $ep->{podcast_uuid}, $ep->{uuid}, $start);
			_remember($url, {
				title  => $ep->{title} || $title,
				artist => $ep->{podcast_title} || 'Pocket Casts',
				cover  => $ep->{image},
			});
			push @items, {
				name      => $label,
				line1     => $title,
				line2     => _fmtClock($start),
				type      => 'audio',
				url       => $url,
				play      => $url,
				on_select => 'play',
				image     => $ep->{image},
			};
			$ci++;
		}
		$cb->({ items => \@items });
	};
}

sub _epStateActionFeed {
	my ($acc, $ep, $changes, $okTok) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::set_episode_state($acc, $ep->{podcast_uuid}, $ep->{uuid}, $changes, @_) }, sub {
			my $res = shift || {};
			my %updated = %$ep;
			$updated{status}   = $res->{status}   if defined $res->{status};
			$updated{pos}      = $res->{pos}      if defined $res->{pos};
			$updated{starred}  = $res->{starred}  if defined $res->{starred};
			$updated{archived} = $res->{archived} if defined $res->{archived};
			$cb->({ items => [
				{ name => _tr($client, $okTok), type => 'text' },
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_BACK_TO_EPISODE'), type => 'link', url => _epDetailsFeed($acc, \%updated) },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _epDetailsFeed {
	my ($acc, $ep) = @_;
	return sub {
		my ($client, $cb) = @_;
		my $podUuid = $ep->{podcast_uuid} || '';
		my $epUuid  = $ep->{uuid}         || '';
		return $cb->(_errItems($client, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_EPISODE_ID')))
			unless length($podUuid) && length($epUuid);

		Plugins::TrmPocketCasts::Api::episode_details($acc, $podUuid, $epUuid, sub {
			my $info = shift || {};
			my %merged = (
				%$ep,
				uuid          => $info->{uuid}          || $epUuid,
				podcast_uuid  => $info->{podcast_uuid}  || $podUuid,
				title         => (defined($info->{title}) && length($info->{title})) ? $info->{title} : ($ep->{title} || ''),
				podcast_title => (defined($info->{podcast_title}) && length($info->{podcast_title})) ? $info->{podcast_title} : ($ep->{podcast_title} || ''),
				published     => (defined($info->{published}) && length($info->{published})) ? $info->{published} : ($ep->{published} || ''),
				duration      => defined($info->{duration}) && $info->{duration} > 0 ? $info->{duration} : ($ep->{duration} || 0),
				pos           => defined($info->{pos})      ? $info->{pos}      : ($ep->{pos} || 0),
				status        => defined($info->{status})   ? $info->{status}   : ($ep->{status} || 0),
				starred       => defined($info->{starred})  ? $info->{starred}  : ($ep->{starred} || 0),
				archived      => defined($info->{archived}) ? $info->{archived} : ($ep->{archived} || 0),
				image         => $info->{image} || $ep->{image},
			);

			my @items;
			my $playItem = _epItem($client, $acc, \%merged, 0);
			$playItem->{name}  = _tr($client, 'PLUGIN_TRMPOCKETCASTS_PLAY_EPISODE');
			$playItem->{line1} = _tr($client, 'PLUGIN_TRMPOCKETCASTS_PLAY_EPISODE');
			push @items, $playItem;

			my $notes = $info->{show_notes} // '';
			if ($info->{has_show_notes} || length($notes)) {
				push @items, {
					name  => _tr($client, 'PLUGIN_TRMPOCKETCASTS_SHOW_NOTES'),
					line1 => _tr($client, 'PLUGIN_TRMPOCKETCASTS_SHOW_NOTES'),
					line2 => _shortText($notes, 120),
					type  => 'link',
					url   => _epShowNotesFeed($notes),
				};
			}

			my $chs = $info->{chapters} || [];
			if (@$chs) {
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CHAPTERS_COUNT', scalar(@$chs)),
					type => 'link',
					url  => _epChaptersFeed($acc, \%merged, $chs),
				};
			}

			my %upNextParams = (
				uuid      => $merged{uuid},
				podcast   => $merged{podcast_uuid},
				title     => $merged{title},
				url       => $merged{url}       || '',
				published => $merged{published} || '',
			);
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_PLAY_NEXT'),
				type => 'link',
				url  => _upNextActionFeed(
					$acc, 'play_next', \%upNextParams,
					'PLUGIN_TRMPOCKETCASTS_ADDED_PLAY_NEXT',
					_epDetailsFeed($acc, \%merged), 'PLUGIN_TRMPOCKETCASTS_BACK_TO_EPISODE',
				),
			};
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_PLAY_LAST'),
				type => 'link',
				url  => _upNextActionFeed(
					$acc, 'play_last', \%upNextParams,
					'PLUGIN_TRMPOCKETCASTS_ADDED_PLAY_LAST',
					_epDetailsFeed($acc, \%merged), 'PLUGIN_TRMPOCKETCASTS_BACK_TO_EPISODE',
				),
			};

			my $isPlayed = int($merged{status} || 0) == 3 ? 1 : 0;
			push @items, {
				name => _tr($client, $isPlayed ? 'PLUGIN_TRMPOCKETCASTS_MARK_UNPLAYED' : 'PLUGIN_TRMPOCKETCASTS_MARK_PLAYED'),
				type => 'link',
				url  => _epStateActionFeed(
					$acc, \%merged,
					{ played => ($isPlayed ? 0 : 1), ($merged{duration} ? (duration => int($merged{duration})) : ()) },
					$isPlayed ? 'PLUGIN_TRMPOCKETCASTS_MARKED_UNPLAYED' : 'PLUGIN_TRMPOCKETCASTS_MARKED_PLAYED',
				),
			};

			my $isStarred = $merged{starred} ? 1 : 0;
			push @items, {
				name => _tr($client, $isStarred ? 'PLUGIN_TRMPOCKETCASTS_UNSTAR_EPISODE' : 'PLUGIN_TRMPOCKETCASTS_STAR_EPISODE'),
				type => 'link',
				url  => _epStateActionFeed(
					$acc, \%merged,
					{ starred => ($isStarred ? 0 : 1) },
					$isStarred ? 'PLUGIN_TRMPOCKETCASTS_UNSTARRED_OK' : 'PLUGIN_TRMPOCKETCASTS_STARRED_OK',
				),
			};

			my $isArchived = $merged{archived} ? 1 : 0;
			push @items, {
				name => _tr($client, $isArchived ? 'PLUGIN_TRMPOCKETCASTS_UNARCHIVE_EPISODE' : 'PLUGIN_TRMPOCKETCASTS_ARCHIVE_EPISODE'),
				type => 'link',
				url  => _epStateActionFeed(
					$acc, \%merged,
					{ archived => ($isArchived ? 0 : 1) },
					$isArchived ? 'PLUGIN_TRMPOCKETCASTS_UNARCHIVED_OK' : 'PLUGIN_TRMPOCKETCASTS_ARCHIVED_OK',
				),
			};

			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) }, $ep);
	};
}

sub _podEpActionsListFeed {
	my ($acc, $eps) = @_;
	return sub {
		my ($client, $cb) = @_;
		my @list = @{ $eps || [] };
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES'), type => 'text' } ] })
			unless @list;
		my @items = map {
			my $ep = $_;
			{
				name  => $ep->{title},
				line1 => $ep->{title},
				line2 => ($ep->{duration} ? _fmtTime($client, $ep->{duration}) : ''),
				type  => 'link',
				image => $ep->{image},
				url   => _epDetailsFeed($acc, $ep),
			}
		} @list;
		$cb->({ items => \@items });
	};
}

sub _tabFeed {
	my ($acc, $tab) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_tab($acc, $tab, 0, sub {
			my ($items) = @_;
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES_HERE'), type => 'text' } ] }) unless @$items;
			my @out = map { _epItem($client, $acc, $_, 1) } @$items;
			if ($tab eq 'up_next') {
				push @out, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MANAGE_UP_NEXT'),
					type => 'link',
					url  => _upNextManageFeed($acc),
				};
				push @out, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CLEAR_UP_NEXT'),
					type => 'link',
					url  => _upNextClearConfirmFeed($acc),
				};
			}
			$cb->({ items => \@out });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _sortLabel {
	my ($client, $sort) = @_;
	my %map = (
		newest   => 'PLUGIN_TRMPOCKETCASTS_SORT_NEWEST',
		oldest   => 'PLUGIN_TRMPOCKETCASTS_SORT_OLDEST',
		shortest => 'PLUGIN_TRMPOCKETCASTS_SORT_SHORTEST',
		longest  => 'PLUGIN_TRMPOCKETCASTS_SORT_LONGEST',
		title    => 'PLUGIN_TRMPOCKETCASTS_SORT_TITLE',
	);
	return _tr($client, $map{$sort || 'newest'} || 'PLUGIN_TRMPOCKETCASTS_SORT_NEWEST');
}

sub _langForClient {
	my ($client) = @_;
	my $l = ($client && $client->can('languageOverride') ? ($client->languageOverride // '') : '')
		|| (eval { preferences('server')->get('language') } // '')
		|| 'EN';
	return uc($l) =~ /^N[OB]/ ? 'NO' : 'EN';
}

sub _shortText {
	my ($s, $max) = @_;
	$s //= '';
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$max ||= 120;
	return length($s) > $max ? substr($s, 0, $max - 1) . '…' : $s;
}

sub _podItem {
	my ($client, $acc, $p) = @_;
	my @l2;
	push @l2, $p->{author} if defined($p->{author}) && length($p->{author});
	push @l2, _tr($client, 'PLUGIN_TRMPOCKETCASTS_SUBSCRIBED') if $p->{subscribed};
	return {
		name  => $p->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'),
		line1 => $p->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'),
		line2 => join(' · ', @l2),
		type  => 'link',
		image => $p->{image},
		url   => _podFeed($acc, $p->{uuid}),
	};
}

sub _podMoveToFolderActionFeed {
	my ($acc, $podUuid, $folderUuid) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::folder_move_podcasts($acc, $folderUuid, [ $podUuid ], @_) }, sub {
			my $tok = length($folderUuid // '')
				? 'PLUGIN_TRMPOCKETCASTS_FOLDER_MOVED_OK'
				: 'PLUGIN_TRMPOCKETCASTS_FOLDER_REMOVED_OK';
			$cb->({ items => [
				{ name => _tr($client, $tok), type => 'text' },
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_BACK_TO_PODCAST'), type => 'link', url => _podFeed($acc, $podUuid, { force => 1 }) },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _podMoveToFolderFeed {
	my ($acc, $podUuid) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_folders_and_podcasts($acc, 0, sub {
			my $res = shift || {};
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED'), type => 'text' } ] })
				unless $res->{has_plus};
			my $curFolder = '';
			for my $p (@{ $res->{podcasts} || [] }) {
				if (defined($p->{uuid}) && $p->{uuid} eq $podUuid) {
					$curFolder = $p->{folder_uuid} // '';
					last;
				}
			}
			my @items;
			for my $f (@{ $res->{folders} || [] }) {
				my $fuuid = $f->{folder_uuid} // '';
				my $lbl   = $f->{name} || $fuuid;
				$lbl = '* ' . $lbl if length($curFolder) && $curFolder eq $fuuid;
				push @items, {
					name => $lbl,
					type => 'link',
					url  => _podMoveToFolderActionFeed($acc, $podUuid, $fuuid),
				};
			}
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_REMOVE_FROM'),
				type => 'link',
				url  => _podMoveToFolderActionFeed($acc, $podUuid, ''),
			};
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _podAboutFeed {
	my ($acc, $d) = @_;
	return sub {
		my ($client, $cb) = @_;
		my @items;
		push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_AUTHOR_LABEL', $d->{author}), type => 'text' }
			if defined($d->{author}) && length($d->{author});
		push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CATEGORY_LABEL', $d->{category}), type => 'text' }
			if defined($d->{category}) && length($d->{category});
		my $desc = $d->{description} // '';
		$desc =~ s/^\s+|\s+$//g;
		if (length $desc) {
			for my $para (split /\n+/, $desc) {
				$para =~ s/^\s+|\s+$//g;
				push @items, { name => $para, type => 'text' } if length $para;
			}
		}
		push @items, { name => $d->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'), type => 'text' } unless @items;

		if ($acc && $d->{subscribed} && defined($d->{uuid}) && length($d->{uuid})) {
			return Plugins::TrmPocketCasts::Api::subscription_status($acc, 0, sub {
				my $st = shift || {};
				if ($st->{has_plus}) {
					unshift @items, {
						name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MOVE_TO_FOLDER'),
						type => 'link',
						url  => _podMoveToFolderFeed($acc, $d->{uuid}),
					};
				}
				$cb->({ items => \@items });
			}, sub {
				$cb->({ items => \@items });
			});
		}

		$cb->({ items => \@items });
	};
}

sub _subscribeActionFeed {
	my ($acc, $uuid, $subscribe, $sort) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::set_podcast_subscription($acc, $uuid, $subscribe ? 1 : 0, @_) }, sub {
			my $msg = $subscribe
				? _tr($client, 'PLUGIN_TRMPOCKETCASTS_SUBSCRIBED_OK')
				: _tr($client, 'PLUGIN_TRMPOCKETCASTS_UNSUBSCRIBED_OK');
			$cb->({ items => [
				{ name => $msg, type => 'text' },
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_BACK_TO_PODCAST'), type => 'link', url => _podFeed($acc, $uuid, { sort => $sort || 'newest', force => 1 }) },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _unsubscribeConfirmFeed {
	my ($acc, $uuid, $sort) = @_;
	return sub {
		my ($client, $cb) = @_;
		$cb->({ items => [
			{
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CONFIRM_UNSUBSCRIBE'),
				type => 'link',
				url  => _subscribeActionFeed($acc, $uuid, 0, $sort),
			},
			{
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CANCEL'),
				type => 'link',
				url  => _podFeed($acc, $uuid, { sort => $sort || 'newest' }),
			},
		] });
	};
}

sub _podSortFeed {
	my ($acc, $uuid, $curSort, $includeArchived) = @_;
	return sub {
		my ($client, $cb) = @_;
		my @opts = qw(newest oldest shortest longest title);
		my @items = map {
			my $s = $_;
			my $lbl = _sortLabel($client, $s);
			$lbl = '* ' . $lbl if $s eq ($curSort || 'newest');
			{
				name => $lbl,
				type => 'link',
				url  => _podFeed($acc, $uuid, { sort => $s, offset => 0, include_archived => $includeArchived ? 1 : 0 }),
			}
		} @opts;
		$cb->({ items => \@items });
	};
}

sub _podSearchFeed {
	my ($acc, $uuid, $sort, $includeArchived) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		my $q = ($args && defined $args->{search}) ? $args->{search} : '';
		$q =~ s/^\s+|\s+$//g;
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_RESULTS'), type => 'text' } ] })
			unless length $q;
		_podFeed($acc, $uuid, { sort => $sort || 'newest', q => $q, offset => 0, include_archived => $includeArchived ? 1 : 0 })->($client, $cb, $args);
	};
}

sub _podFeed {
	my ($acc, $uuid, $opts) = @_;
	$opts ||= {};
	my $offset          = int($opts->{offset} || 0);
	$offset = 0 if $offset < 0;
	my $limit           = int($opts->{limit}  || 50);
	$limit = 50 if $limit <= 0;
	my $sort            = $opts->{sort} || 'newest';
	my $q               = $opts->{q} // '';
	my $force           = $opts->{force} ? 1 : 0;
	my $includeArchived = $opts->{include_archived} ? 1 : 0;

	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::podcast_episodes($acc, $uuid, sub {
			my $d = shift || {};
			my $curSort = $d->{sort} || $sort;
			my @eps = @{ $d->{episodes} || [] };
			my @items;

			if ($offset == 0 && !length($q)) {
				if ((defined($d->{description}) && length($d->{description}))
					|| (defined($d->{author}) && length($d->{author}))
					|| (defined($d->{category}) && length($d->{category}))
					|| $d->{subscribed}) {
					my $summary = _shortText($d->{description} || $d->{author} || '', 120);
					push @items, {
						name  => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ABOUT_PODCAST'),
						line1 => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ABOUT_PODCAST'),
						line2 => $summary,
						type  => 'link',
						image => $d->{image},
						url   => _podAboutFeed($acc, $d),
					};
				}

				if ($d->{subscribed}) {
					push @items, {
						name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_UNSUBSCRIBE_MENU'),
						type => 'link',
						url  => _unsubscribeConfirmFeed($acc, $uuid, $curSort),
					};
				} else {
					push @items, {
						name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_SUBSCRIBE'),
						type => 'link',
						url  => _subscribeActionFeed($acc, $uuid, 1, $curSort),
					};
				}

				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_SORT_MENU', _sortLabel($client, $curSort)),
					type => 'link',
					url  => _podSortFeed($acc, $uuid, $curSort, $includeArchived),
				};

				push @items, {
					name => _tr($client, $includeArchived ? 'PLUGIN_TRMPOCKETCASTS_HIDE_ARCHIVED' : 'PLUGIN_TRMPOCKETCASTS_SHOW_ARCHIVED'),
					type => 'link',
					url  => _podFeed($acc, $uuid, {
						sort             => $curSort,
						offset           => 0,
						include_archived => ($includeArchived ? 0 : 1),
					}),
				};

				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_SEARCH_IN_PODCAST'),
					type => 'search',
					url  => _podSearchFeed($acc, $uuid, $curSort, $includeArchived),
				};

				if (@eps) {
					push @items, {
						name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_EPISODE_DETAILS_MENU'),
						type => 'link',
						url  => _podEpActionsListFeed($acc, \@eps),
					};
				}
			}

			if (@eps) {
				push @items, map { _epItem($client, $acc, $_, 0) } @eps;
			} else {
				push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES'), type => 'text' };
			}

			if ($d->{has_more}) {
				my $nextOffset = $offset + $limit;
				my $total      = int($d->{total_episodes} || ($nextOffset + $limit));
				my $from       = $nextOffset + 1;
				my $to         = $nextOffset + $limit;
				$to = $total if $to > $total;
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MORE_EPISODES', $from, $to, $total),
					type => 'link',
					url  => _podFeed($acc, $uuid, {
						offset           => $nextOffset,
						limit            => $limit,
						sort             => $curSort,
						q                => $q,
						include_archived => $includeArchived,
					}),
				};
			}

			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) }, {
			offset           => $offset,
			limit            => $limit,
			sort             => $sort,
			q                => $q,
			force            => $force,
			include_archived => $includeArchived,
		});
	};
}

sub _searchFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		my $term = ($args && defined $args->{search}) ? $args->{search} : '';
		$term =~ s/^\s+|\s+$//g;
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_RESULTS'), type => 'text' } ] })
			unless length $term;
		Plugins::TrmPocketCasts::Api::search_combined($acc, $term, {
			type   => 'all',
			offset => 0,
			limit  => 30,
		}, sub {
			my $res = shift || {};
			my @items;
			for my $p (@{ $res->{podcasts} || [] }) {
				push @items, _podItem($client, $acc, $p);
			}
			for my $ep (@{ $res->{episodes} || [] }) {
				push @items, _epItem($client, $acc, $ep, 1);
			}
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_RESULTS'), type => 'text' } ] })
				unless @items;
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _discoverListFeed {
	my ($acc, $sourceId, $region, $offset) = @_;
	$offset = int($offset || 0);
	$offset = 0 if $offset < 0;
	my $limit = 30;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::discover_list($acc, $sourceId, {
			region => $region || '',
			lang   => _langForClient($client),
			offset => $offset,
			limit  => $limit,
		}, sub {
			my $d = shift || {};
			my @items;
			for my $it (@{ $d->{items} || [] }) {
				if (($it->{item_type} || '') eq 'episode') {
					push @items, _epItem($client, $acc, $it, 1);
				} else {
					push @items, _podItem($client, $acc, $it);
				}
			}
			if (!@items) {
				push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_RESULTS'), type => 'text' };
			} elsif ($d->{has_more}) {
				my $nextOffset = $offset + $limit;
				my $total      = int($d->{total} || ($nextOffset + $limit));
				my $from       = $nextOffset + 1;
				my $to         = $nextOffset + $limit;
				$to = $total if $to > $total;
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MORE_ITEMS', $from, $to, $total),
					type => 'link',
					url  => _discoverListFeed($acc, $sourceId, $region, $nextOffset),
				};
			}
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _discoverFeed {
	my ($acc, $region, $saveRegion) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::discover_index($acc, {
			region      => $region || '',
			save_region => ($saveRegion ? 1 : 0),
			lang        => _langForClient($client),
		}, sub {
			my $d = shift || {};
			my $curRegion = $d->{region} || $region || 'us';
			my $curName   = $d->{region_name} || uc($curRegion);
			my @items;

			for my $sec (@{ $d->{sections} || [] }) {
				next unless $sec->{source_id};
				push @items, {
					name => $sec->{title} || $sec->{id},
					type => 'link',
					url  => _discoverListFeed($acc, $sec->{source_id}, $curRegion, 0),
				};
			}

			my $cats = $d->{categories} || [];
			if (@$cats) {
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_DISCOVER_CATEGORIES'),
					type => 'link',
					url  => sub {
						my ($cl, $ccb) = @_;
						$ccb->({ items => [ map {
							{
								name => $_->{name} || $_->{id},
								type => 'link',
								url  => _discoverListFeed($acc, $_->{source_id}, $curRegion, 0),
							}
						} @$cats ] });
					},
				};
			}

			my $regs = $d->{regions} || [];
			if (@$regs) {
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_DISCOVER_REGION', $curName),
					type => 'link',
					url  => sub {
						my ($cl, $rcb) = @_;
						$rcb->({ items => [ map {
							my $code = $_->{code} || '';
							my $name = $_->{name} || uc($code);
							$name = '* ' . $name if lc($code) eq lc($curRegion);
							{
								name => $name,
								type => 'link',
								url  => _discoverFeed($acc, $code, 1),
							}
						} @$regs ] });
					},
				};
			}

			push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_RESULTS'), type => 'text' } unless @items;
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _playlistEpisodesFeed {
	my ($acc, $plUuid, $offset) = @_;
	$offset = int($offset || 0);
	$offset = 0 if $offset < 0;
	my $limit = 50;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::playlist_episodes($acc, $plUuid, {
			force  => 0,
			offset => $offset,
			limit  => $limit,
		}, sub {
			my $d   = shift || {};
			if ($d->{download_only}) {
				return $cb->({ items => [ {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FILTER_DOWNLOADED_UNSUPPORTED'),
					type => 'text',
				} ] });
			}
			my @eps = @{ $d->{episodes} || [] };
			my @items;
			if ($offset == 0 && $d->{limited}) {
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FILTER_LIMITED_NOTICE', int($d->{scanned_podcasts} || 0), int($d->{total_podcasts} || 0)),
					type => 'text',
				};
			}
			if ($offset == 0 && @eps) {
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_EPISODE_DETAILS_MENU'),
					type => 'link',
					url  => _podEpActionsListFeed($acc, \@eps),
				};
			}
			if (@eps) {
				push @items, map { _epItem($client, $acc, $_, 1) } @eps;
			} else {
				push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_EPISODES_HERE'), type => 'text' };
			}
			if ($d->{has_more}) {
				my $nextOffset = $offset + $limit;
				my $total      = int($d->{total_episodes} || ($nextOffset + $limit));
				my $from       = $nextOffset + 1;
				my $to         = $nextOffset + $limit;
				$to = $total if $to > $total;
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MORE_EPISODES', $from, $to, $total),
					type => 'link',
					url  => _playlistEpisodesFeed($acc, $plUuid, $nextOffset),
				};
			}
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _playlistsFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_playlists($acc, 0, sub {
			my $list = shift || [];
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_FILTERS'), type => 'text' } ] })
				unless @$list;
			my @items = map {
				my $pl = $_;
				{
					name => $pl->{title} || $pl->{uuid},
					type => 'link',
					url  => _playlistEpisodesFeed($acc, $pl->{uuid}, 0),
				}
			} @$list;
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderCreateFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		my $name = ($args && defined $args->{search}) ? $args->{search} : '';
		$name =~ s/^\s+|\s+$//g;
		return $cb->(_errItems($client, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_FOLDER_NAME')))
			unless length $name;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::folder_create($acc, $name, {}, @_) }, sub {
			$cb->({ items => [
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_CREATED', $name), type => 'text' },
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_BACK_TO_FOLDERS'), type => 'link', url => _foldersFeed($acc) },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderRenameFeed {
	my ($acc, $folderUuid) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		my $name = ($args && defined $args->{search}) ? $args->{search} : '';
		$name =~ s/^\s+|\s+$//g;
		return $cb->(_errItems($client, _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_FOLDER_NAME')))
			unless length $name;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::folder_rename($acc, $folderUuid, $name, {}, @_) }, sub {
			$cb->({ items => [
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_RENAMED', $name), type => 'text' },
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_BACK_TO_FOLDER'), type => 'link', url => _folderDetailFeed($acc, $folderUuid) },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderDeleteActionFeed {
	my ($acc, $folderUuid) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::folder_delete($acc, $folderUuid, @_) }, sub {
			$cb->({ items => [
				{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_DELETED'), type => 'text' },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderDeleteConfirmFeed {
	my ($acc, $folderUuid, $folderName) = @_;
	return sub {
		my ($client, $cb) = @_;
		$cb->({ items => [
			{
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_DELETE_CONFIRM', $folderName || ''),
				type => 'link',
				url  => _folderDeleteActionFeed($acc, $folderUuid),
			},
			{
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_CANCEL'),
				type => 'link',
				url  => _folderDetailFeed($acc, $folderUuid),
			},
		] });
	};
}

sub _folderMovePodActionFeed {
	my ($acc, $targetFolderUuid, $podUuid) = @_;
	return sub {
		my ($client, $cb, $args) = @_;
		_runOnce($args, sub { Plugins::TrmPocketCasts::Api::folder_move_podcasts($acc, $targetFolderUuid, [ $podUuid ], @_) }, sub {
			my $tok = length($targetFolderUuid // '')
				? 'PLUGIN_TRMPOCKETCASTS_FOLDER_MOVED_OK'
				: 'PLUGIN_TRMPOCKETCASTS_FOLDER_REMOVED_OK';
			$cb->({ items => [
				{ name => _tr($client, $tok), type => 'text' },
			] });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderAddPodcastsFeed {
	my ($acc, $folderUuid) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_folders_and_podcasts($acc, 0, sub {
			my $res = shift || {};
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED'), type => 'text' } ] })
				unless $res->{has_plus};
			my @other = grep { ($_->{folder_uuid} // '') ne $folderUuid } @{ $res->{podcasts} || [] };
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_NO_OTHER_PODCASTS'), type => 'text' } ] })
				unless @other;
			my @items = map {
				my $p = $_;
				{
					name  => $p->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'),
					line1 => $p->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'),
					line2 => $p->{author} || '',
					type  => 'link',
					image => $p->{image},
					url   => _folderMovePodActionFeed($acc, $folderUuid, $p->{uuid}),
				}
			} @other;
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderRemovePodcastsFeed {
	my ($acc, $folderUuid) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_folders_and_podcasts($acc, 0, sub {
			my $res = shift || {};
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED'), type => 'text' } ] })
				unless $res->{has_plus};
			my ($folder) = grep { defined($_->{folder_uuid}) && $_->{folder_uuid} eq $folderUuid } @{ $res->{folders} || [] };
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND'), type => 'text' } ] })
				unless $folder;
			my @pods = @{ $folder->{podcasts} || [] };
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_EMPTY'), type => 'text' } ] })
				unless @pods;
			my @items = map {
				my $p = $_;
				{
					name  => $p->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'),
					line1 => $p->{title} || _tr($client, 'PLUGIN_TRMPOCKETCASTS_PODCAST'),
					line2 => $p->{author} || '',
					type  => 'link',
					image => $p->{image},
					url   => _folderMovePodActionFeed($acc, '', $p->{uuid}),
				}
			} @pods;
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _folderDetailFeed {
	my ($acc, $folderUuid) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_folders_and_podcasts($acc, 0, sub {
			my $res = shift || {};
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED'), type => 'text' } ] })
				unless $res->{has_plus};
			my ($folder) = grep { defined($_->{folder_uuid}) && $_->{folder_uuid} eq $folderUuid } @{ $res->{folders} || [] };
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FOLDER_NOT_FOUND'), type => 'text' } ] })
				unless $folder;

			my @pods = @{ $folder->{podcasts} || [] };
			my @items = (
				{
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_RENAME'),
					type => 'search',
					url  => _folderRenameFeed($acc, $folderUuid),
				},
				{
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_ADD_PODCASTS'),
					type => 'link',
					url  => _folderAddPodcastsFeed($acc, $folderUuid),
				},
			);
			if (@pods) {
				push @items, {
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_REMOVE_PODCASTS'),
					type => 'link',
					url  => _folderRemovePodcastsFeed($acc, $folderUuid),
				};
			}
			push @items, {
				name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_DELETE'),
				type => 'link',
				url  => _folderDeleteConfirmFeed($acc, $folderUuid, $folder->{name}),
			};

			if (@pods) {
				push @items, map { _podItem($client, $acc, $_) } @pods;
			} else {
				push @items, { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_EMPTY'), type => 'text' };
			}
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub _foldersFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb) = @_;
		Plugins::TrmPocketCasts::Api::fetch_folders_and_podcasts($acc, 0, sub {
			my $res = shift || {};
			return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_PLUS_REQUIRED'), type => 'text' } ] })
				unless $res->{has_plus};
			my @items = (
				{
					name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_NEW'),
					type => 'search',
					url  => _folderCreateFeed($acc),
				},
			);
			for my $f (@{ $res->{folders} || [] }) {
				my $cnt      = int($f->{podcast_count} // scalar(@{ $f->{podcasts} || [] }));
				my $firstImg = ($f->{podcasts} && @{ $f->{podcasts} }) ? $f->{podcasts}[0]{image} : undef;
				push @items, {
					name  => $f->{name} || $f->{folder_uuid},
					line1 => $f->{name} || $f->{folder_uuid},
					line2 => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_PODCAST_COUNT', $cnt),
					type  => 'link',
					($firstImg ? (image => $firstImg) : ()),
					url   => _folderDetailFeed($acc, $f->{folder_uuid}),
				};
			}
			my @unfiled = @{ $res->{unfiled_podcasts} || [] };
			if (@unfiled) {
				push @items, {
					name  => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_UNFILED'),
					line1 => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_UNFILED'),
					line2 => _tr($client, 'PLUGIN_TRMPOCKETCASTS_FOLDER_PODCAST_COUNT', scalar(@unfiled)),
					type  => 'link',
					url   => sub {
						my ($cl, $ucb) = @_;
						$ucb->({ items => [ map { _podItem($cl, $acc, $_) } @unfiled ] });
					},
				};
			}
			$cb->({ items => \@items });
		}, sub { $cb->(_errItems($client, $_[0])) });
	};
}

sub handleFeed {
	my ($client, $cb, $args) = @_;
	my $r = rights($client);
	if (exists $r->{app_pocketcasts} && !$r->{app_pocketcasts}) {
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FORBIDDEN'), type => 'text' } ] });
	}
	my $acc = accFor($client);
	if (!$acc) {
		return $cb->({ items => [ { name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_NO_ACCOUNT_FOR_PLAYER'), type => 'text' } ] });
	}
	my $resume = _url($acc, 'resume');
	_remember($resume, { title => _tr($client, 'PLUGIN_TRMPOCKETCASTS_RESUME_PODCAST'), artist => 'Pocket Casts' });

	# The podcasts are in the first menu. What is used less is under Find and More.
	my $link = sub { my ($tok, $feed) = @_; return { name => _tr($client, "PLUGIN_TRMPOCKETCASTS_$tok"), type => 'link', url => $feed } };
	my @top = (
		{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_RESUME_WHERE_LEFT_OFF'), type => 'audio', url => $resume, play => $resume, on_select => 'play' },
		$link->('TAB_NEW_EPISODES', _tabFeed($acc, 'new_releases')),
		{ name => 'Up Next', type => 'link', url => _tabFeed($acc, 'up_next') },
		$link->('MENU_FIND', _findFeed($acc)),
		$link->('MENU_MORE', _moreFeed($acc)),
	);
	Plugins::TrmPocketCasts::Api::fetch_tab($acc, 'subs', 0, sub {
		$cb->({ items => [ @top, map { _podItem($client, $acc, $_) } @{ _accountOrder($_[0]) } ] });
	}, sub {
		# The rest of the menu works even when the podcasts cannot be fetched.
		$cb->({ items => [ @top, @{ _errItems($client, $_[0])->{items} } ] });
	});
}

# The order from drag and drop in the Pocket Casts app, when there is one.
sub _accountOrder {
	my ($subs) = @_;
	my @subs = @{ $subs || [] };
	my %places = map { $_->{sort_position} => 1 } grep { defined $_->{sort_position} } @subs;
	return \@subs if keys %places < 2;
	my $last = 1e9;
	my @order = sort { ($subs[$a]{sort_position} // $last) <=> ($subs[$b]{sort_position} // $last) || $a <=> $b } 0 .. $#subs;
	return [ @subs[@order] ];
}

sub _findFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb) = @_;
		$cb->({ items => [
			{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MENU_SEARCH'),   type => 'search', url => _searchFeed($acc) },
			{ name => _tr($client, 'PLUGIN_TRMPOCKETCASTS_MENU_DISCOVER'), type => 'link',   url => _discoverFeed($acc) },
		] });
	};
}

sub _moreFeed {
	my ($acc) = @_;
	return sub {
		my ($client, $cb) = @_;
		my $emit = sub {
			my ($hasPlus) = @_;
			$cb->({ items => [ map { { name => _tr($client, "PLUGIN_TRMPOCKETCASTS_$_->[0]"), type => 'link', url => $_->[1] } } (
				[ TAB_IN_PROGRESS => _tabFeed($acc, 'in_progress') ],
				[ TAB_FILTERS     => _playlistsFeed($acc) ],
				($hasPlus ? [ TAB_FOLDERS => _foldersFeed($acc) ] : ()),
				[ TAB_STARRED     => _tabFeed($acc, 'starred') ],
				[ TAB_HISTORY     => _tabFeed($acc, 'history') ],
			) ] });
		};
		Plugins::TrmPocketCasts::Api::subscription_status($acc, 0,
			sub { $emit->((shift || {})->{has_plus} ? 1 : 0) },
			sub { $emit->(0) });
	};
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
	my ($acc, $kind, $podUuid, $epUuid, $startOverride) = parseUrl($url);
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless $acc && $kind;
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $acc)) unless Plugins::TrmPocketCasts::Api::get_account($acc);

	# Same rules as «trm pc_play»: player rights, and never another account than the player's own.
	# Such an address can also come from a favourite, a playlist or a synced player.
	my ($allowed, $why) = _p('_checkPocketRights', $client);
	return $fail->($why) unless $allowed;
	my $own = _p('_boardAcc', $client, 'pocket') // '';
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_FORBIDDEN')) if length($own) && $own ne $acc;

	my $hasStart   = defined($startOverride) && $startOverride =~ /^\d+$/;
	my $startEpoch = Plugins::TrmPocketCasts::Api::account_epoch($acc);

	my $play_ep = sub {
		my ($ep) = @_;
		if (!Plugins::TrmPocketCasts::Api::get_account($acc)
			|| Plugins::TrmPocketCasts::Api::account_epoch($acc) != $startEpoch) {
			return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_ACCOUNT_NOT_FOUND', $acc));
		}
		return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_MISSING_AUDIO_URL')) unless $ep && $ep->{url};
		my $pos = $hasStart ? int($startOverride) : int($ep->{pos} || 0);
		my $dur = int($ep->{duration} || 0);
		$pos = 0 if !$hasStart && $dur > 60 && $pos >= $dur - 10;

		_p('_rememberUrlMeta', $ep->{url}, {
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
			pos_unverified  => ($hasStart ? 0 : ($ep->{pos_unverified} ? 1 : 0)),
			seek_pending    => ($pos > 2 ? 1 : 0),
			chapters        => [],
			image           => $ep->{image},
		};
		whenSongPlays($client, $song, sub {
			return unless Plugins::TrmPocketCasts::Api::get_account($sessAcc)
				&& Plugins::TrmPocketCasts::Api::account_epoch($sessAcc) == $sess->{acc_epoch};
			_p('_beginPlay', $client);
			_p('_startSession', $client, $sess);
			_p('_hydrateSessionChapters', $client, $sess, $acc, $ep->{podcast_uuid}, $ep->{uuid});
			_p('_seekWhenPlaying', $client, $sess, $pos, 0) if $pos > 2;
		});
		$ok->($ep->{url});
	};

	if ($kind eq 'resume') {
		return Plugins::TrmPocketCasts::Api::resume_episode($acc, sub { $play_ep->($_[0]) }, $fail);
	}
	return $fail->(_tr($client, 'PLUGIN_TRMPOCKETCASTS_ERR_INVALID_URL')) unless $kind eq 'ep' && $epUuid;

	# Resolve episode directly (supports older / uncached trmpc:// episodes)
	my $cached = $epCache{"$acc:$epUuid"};
	my $hint   = ref($cached) eq 'HASH' ? { %$cached } : {};
	if ($hasStart) {
		$hint->{has_explicit_start} = 1;
		$hint->{explicit_pos}       = int($startOverride);
	}
	Plugins::TrmPocketCasts::Api::resolve_episode($acc, $podUuid, $epUuid, $hint, sub {
		$play_ep->($_[0]);
	}, $fail);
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
