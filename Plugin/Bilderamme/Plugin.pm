package Plugins::Bilderamme::Plugin;

# English overview: TRM Photo Frame (Plugins::Bilderamme::Plugin)
# Role: Fetches shared photo albums on LMS, caches scaled thumbnails, and serves
#       the Squeezebox Touch screensaver without direct internet calls from the player.
# Endpoints: CLI/JSON-RPC [bilderamme images|par|status]; raw HTTP handler for cached images.
# Architecture: Standalone Lyrion plugin (zero cross-plugin Perl imports).

# Bilderamme for Squeezebox Touch: henter delte Google Photos-album, lagrer bildene
# på serveren og melder dem som skjermsparer til Touch-ens innebygde bildeviser.
#   bilderamme images    bildeliste i formatet bildeviseren venter, ett bilde om gangen
#   bilderamme par       det samme, men stående bilder to og to (image og image2)

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

use Digest::MD5 qw(md5_hex);
use File::Spec::Functions qw(catdir catfile);
use List::Util qw(shuffle);
use Time::HiRes ();

use Slim::Control::Jive;
use Slim::Control::Request;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;
use Slim::Web::HTTP;
use Slim::Web::Pages;

use Plugins::Bilderamme::Album;

my $log = Slim::Utils::Log->addLogCategory({
	category => 'plugin.bilderamme', defaultLevel => 'ERROR', description => 'PLUGIN_BILDERAMME',
});
my $prefs = preferences('plugin.bilderamme');
$prefs->init({ albums => '', hours => 6, max => 1000, seconds => 10 });

my @UA = (
	'User-Agent'      => 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
	'Accept-Language' => 'nb-NO,nb;q=0.9,en;q=0.8',
	'Accept-Encoding' => 'identity',
	'Cookie'          => 'SOCS=CAISHAgBEhJnd3NfMjAyMzA4MTAtMF9SQzIaAm5vIAEaBgiAo_CmBg',
);
my $BUNKE = 60;    # bilder per liste til Touch-en
my $run   = 0;     # løpenummer; en ny runde avbryter den forrige
my $startupRetryDone = 0;
our $status = '';
our ($ferdig, $totalt) = (0, 0);    # fremdrift for hentingen; totalt 0 = henter ikke

sub initPlugin {
	my $class = shift;
	Slim::Control::Request::addDispatch(['bilderamme', 'images', '_index', '_quantity'], [0, 1, 0, \&imagesQuery]);
	Slim::Control::Request::addDispatch(['bilderamme', 'par'], [0, 1, 0, \&parQuery]);
	Slim::Control::Request::addDispatch(['bilderamme', 'status'], [0, 1, 0, \&statusQuery]);
	Slim::Web::Pages->addRawFunction(qr{^/?plugins/Bilderamme/bilde/[0-9a-f]{32}\.jpg$}, \&imageHandler);

	Slim::Control::Jive::registerPluginMenu([{
		stringToken  => 'PLUGIN_BILDERAMME',
		id           => 'pluginBilderamme',
		node         => 'extras',
		weight       => 90,
		window       => { 'icon-id' => 'plugins/Bilderamme/html/images/icon.png' },
		# trykk på menypunktet starter visningen med en gang
		actions      => { go => { player => 0, cmd => ['bilderamme', 'images'], params => { slideshow => 1 } } },
		screensavers => [{ cmd => ['bilderamme', 'images'], stringToken => 'PLUGIN_BILDERAMME' }],
	}]);

	if (main::WEBUI) {
		require Plugins::Bilderamme::Settings;
		Plugins::Bilderamme::Settings->new;
	}
	$prefs->setChange(\&refresh, 'albums', 'max', 'hours');
	$class->SUPER::initPlugin(@_);
	Slim::Utils::Timers::setTimer(undef, time() + 20, \&refresh);
}

sub shutdownPlugin {
	Slim::Utils::Timers::killTimers(undef, \&refresh);
	$run++;
}

sub getDisplayName { 'PLUGIN_BILDERAMME' }

sub dir {
	my $d = catdir(preferences('server')->get('cachedir'), 'bilderamme');
	mkdir $d unless -d $d;
	return $d;
}

sub _files {
	opendir my $dh, dir() or return ();
	my @f = grep { /^[0-9a-f]{32}\.jpg$/ } readdir $dh;
	closedir $dh;
	return @f;
}

sub _list {
	open my $fh, '<', catfile(dir(), 'liste.txt') or return ();
	my @l;
	while (my $linje = <$fh>) {
		# fil, S for stående, albumnummer (bare fil i lister fra eldre utgaver)
		my ($f, $type, $album) = $linje =~ /^([0-9a-f]{32}\.jpg)(?: ([LS]) (\d+))?\s*$/ or next;
		push @l, { file => $f, type => $type || 'L', album => $album || 0 } if -s catfile(dir(), $f);
	}
	close $fh;
	return @l;
}

sub imagesQuery {
	my $request = shift;
	my @l = shuffle(_list());
	@l = @l[0 .. $BUNKE - 1] if @l > $BUNKE;
	$request->addResult('seconds', $prefs->get('seconds') || 10);
	$request->addResult('data', [map { { image => _sti($_) } } @l]);
	$request->setStatusDone();
}

sub _sti { "plugins/Bilderamme/bilde/$_[0]{file}" }

# liggende bilder alene, stående to og to fra samme album så langt det går
sub _par {
	my @l  = shuffle(@_);
	my @ut = map { { image => _sti($_) } } grep { $_->{type} ne 'S' } @l;
	my @s  = grep { $_->{type} eq 'S' } @l;
	my %album;
	push @{ $album{ $_->{album} } }, $_ for @s;
	for my $liste (values %album) {
		while (my $en = shift @$liste) {
			# er det ett til overs, får det et tilfeldig annet stående bilde ved siden av seg
			my $to = shift @$liste;
			($to) = shuffle(grep { $_->{file} ne $en->{file} } @s) unless $to;
			push @ut, { image => _sti($en), $to ? (image2 => _sti($to)) : () };
		}
	}
	return shuffle(@ut);
}

sub parQuery {
	my $request = shift;
	my @l = _par(_list());
	@l = @l[0 .. $BUNKE - 1] if @l > $BUNKE;
	$request->addResult('seconds', $prefs->get('seconds') || 10);
	$request->addResult('data', \@l);
	$request->setStatusDone();
}

# hvor langt hentingen er kommet
sub statusQuery {
	my $request = shift;
	$request->addResult('seconds', $prefs->get('seconds') || 10);
	$request->addResult('ferdig', $ferdig);
	$request->addResult('totalt', $totalt);
	$request->addResult('status', $status);
	$request->setStatusDone();
}

sub imageHandler {
	my ($httpClient, $response) = @_;
	my ($f) = $response->request->uri->path =~ m{/([0-9a-f]{32}\.jpg)$};
	my $path = $f && catfile(dir(), $f);
	if ($path && -s $path) {
		$response->code(200);
		Slim::Web::HTTP::sendStreamingFile($httpClient, $response, 'image/jpeg', $path);
		return;
	}
	my $body = string('PLUGIN_BILDERAMME_NOT_FOUND');
	$response->code(404);
	$response->content_type('text/plain');
	$response->content_length(length $body);
	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$body);
}

sub albumUrls {
	return grep { Plugins::Bilderamme::Album::validUrl($_) } split /[\s,]+/, $prefs->get('albums') || '';
}

sub refresh {
	Slim::Utils::Timers::killTimers(undef, \&refresh);
	Slim::Utils::Timers::setTimer(undef, time() + 3600 * ($prefs->get('hours') || 6), \&refresh);
	my $r = ++$run;
	$totalt = 0;
	my @urls = albumUrls();
	unless (@urls) {
		# tøm bare når feltet er tomt, ikke ved en skrivefeil i lenken
		my $tomt = ($prefs->get('albums') || '') !~ /\S/;
		$status = $tomt ? string('PLUGIN_BILDERAMME_STATUS_NO_ALBUMS') : string('PLUGIN_BILDERAMME_STATUS_NO_VALID_LINK');
		_save([]) if $tomt;
		return;
	}
	$status = string('PLUGIN_BILDERAMME_STATUS_FETCHING');
	_albums($r, \@urls, [], 0);
}

# ett album om gangen; $fail teller album som ikke kunne leses
sub _albums {
	my ($r, $urls, $items, $fail) = @_;
	return if $r != $run;
	if (!@$urls) {
		# kan ikke noe leses, beholdes det som alt er lagret
		if (!@$items) {
			$status = $fail ? string('PLUGIN_BILDERAMME_STATUS_READ_FAILED') : string('PLUGIN_BILDERAMME_STATUS_NO_PHOTOS');
			$log->error($status);
			if ($fail && !$startupRetryDone) {
				$startupRetryDone = 1;
				Slim::Utils::Timers::killTimers(undef, \&refresh);
				Slim::Utils::Timers::setTimer(undef, time() + 120, \&refresh);
			}
			return;
		}
		$startupRetryDone = 1;
		return _download($r, $items, $fail);
	}
	my $url = shift @$urls;
	my $bad = sub {
		$log->error("album: $_[0]");
		_albums($r, $urls, $items, $fail + 1);
	};
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $finalUrl = eval { $http->url } || $url;
			my ($album, $auth) = Plugins::Bilderamme::Album::albumKeys($http->content, $finalUrl);
			return $bad->(string('PLUGIN_BILDERAMME_ERR_NO_ALBUM_KEY')) unless $album;
			my $nr = scalar @$urls;
			_page($r, $album, $auth, undef, [], 1, sub { $_->{album} = $nr for @{ $_[0] }; _albums($r, $urls, [@$items, @{ $_[0] }], $fail) }, $bad);
		},
		sub { $bad->($_[1]) },
		{ timeout => 30 },
	)->get($url, @UA);
}

sub _page {
	my ($r, $album, $auth, $page, $got, $n, $done, $bad) = @_;
	return if $r != $run;
	my ($u, $body) = Plugins::Bilderamme::Album::pageRequest($album, $auth, $page);
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my ($items, $next) = eval { Plugins::Bilderamme::Album::parsePage(shift->content) };
			return $bad->(sprintf(string('PLUGIN_BILDERAMME_ERR_PARSE'), $@)) if $@;
			my @all = (@$got, @$items);
			return $done->(\@all) if !$next || $n >= 70;
			_page($r, $album, $auth, $next, \@all, $n + 1, $done, $bad);
		},
		sub { $bad->($_[1]) },
		{ timeout => 30 },
	)->post($u, @UA,
		'Content-Type' => 'application/x-www-form-urlencoded;charset=UTF-8',
		'Origin'       => 'https://photos.google.com',
		$body);
}

sub _download {
	my ($r, $items, $fail) = @_;
	my %seen;
	my @items = grep { !$seen{ $_->{id} }++ } @$items;
	my $max = $prefs->get('max') || 1000;
	if (@items > $max) {
		# spre utvalget jevnt over albumene
		my $step = @items / $max;
		@items = map { $items[int($_ * $step)] } 0 .. $max - 1;
	}
	# stående bilder har eget navn, så de gamle utgavene med svarte kanter hentes på nytt
	for my $i (@items) {
		$i->{type} = $i->{w} > $i->{h} ? 'L' : 'S';
		$i->{file} = md5_hex($i->{id} . ($i->{type} eq 'S' ? '-h' : '')) . '.jpg';
	}
	my $mangler = grep { !-s catfile(dir(), $_->{file}) } @items;
	($ferdig, $totalt) = (@items - $mangler, scalar @items);
	_fetch($r, [map { +{ file => $_->{file}, type => $_->{type}, album => $_->{album} } } @items], [grep { !-s catfile(dir(), $_->{file}) } @items], 0, $fail);
}

# ett bilde om gangen, med pause, så serveren har ro til å spille musikk
sub _fetch {
	my ($r, $names, $todo, $err, $fail) = @_;
	return if $r != $run;
	$ferdig = @$names - @$todo;
	$status = sprintf(string('PLUGIN_BILDERAMME_STATUS_PROGRESS'), $ferdig, $totalt) if @$todo;
	my $i = shift @$todo;
	if (!$i) {
		$totalt = 0;
		return _finish($names, $err, $fail);
	}
	my $again = sub {
		my ($wait, $e) = @_;
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $wait, sub { _fetch($r, $names, $todo, $err + $e, $fail) });
	};
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $c = shift->content;
			return $again->(0.3, 1) unless defined $c && substr($c, 0, 2) eq "\xFF\xD8" && length($c) < 1_000_000;
			$again->(0.3, _write($i->{file}, $c) ? 0 : 1);
		},
		sub { $again->(2, 1) },
		{ timeout => 30 },
	)->get(Plugins::Bilderamme::Album::imageUrl($i), @UA);
}

sub _finish {
	my ($names, $err, $fail) = @_;
	my @have = grep { -s catfile(dir(), $_->{file}) } @$names;
	if (!@have) {
		$status = string('PLUGIN_BILDERAMME_STATUS_SAVE_NONE');
		$log->error($status);
		return;
	}
	# mangler et album eller bilde, beholdes de gamle bildene i lista også
	if ($fail || $err) {
		my %new = map { $_->{file} => 1 } @have;
		push @have, grep { !$new{ $_->{file} } } _list();
	}
	_save(\@have) or return;
	$status = sprintf(string('PLUGIN_BILDERAMME_STATUS_COUNT'), scalar(@have))
		. ($err ? ', ' . sprintf(string('PLUGIN_BILDERAMME_STATUS_ERR_COUNT'), $err) : '')
		. ($fail ? ', ' . sprintf(string('PLUGIN_BILDERAMME_STATUS_FAIL_ALBUMS'), $fail) : '');
	$log->error($status) if $err || $fail;
}

# skriver via midlertidig fil, så en halv fil aldri blir liggende
sub _write {
	my ($name, $content) = @_;
	my $p = catfile(dir(), $name);
	open my $fh, '>:raw', "$p.tmp" or return 0;
	my $ok = print {$fh} $content;
	$ok = close($fh) && $ok;
	if (!$ok || !rename("$p.tmp", $p)) {
		unlink("$p.tmp");
		return 0;
	}
	return 1;
}

# skriver lista og fjerner bilder som ikke lenger er med
sub _save {
	my $names = shift;
	unless (_write('liste.txt', join '', map { "$_->{file} $_->{type} $_->{album}\n" } @$names)) {
		$status = string('PLUGIN_BILDERAMME_STATUS_SAVE_LIST_FAILED');
		$log->error("$status: $!");
		return 0;
	}
	my %keep = map { $_->{file} => 1 } @$names;
	unlink catfile(dir(), $_) for grep { !$keep{$_} } _files();
	return 1;
}

1;
