package Plugins::TrmTouchBoard::Plugin;

# English overview: TRM Touch Board (Plugins::TrmTouchBoard::Plugin)
# Role: Role-based tile grid backend (4x2 / 3x2 / 2x2), drag-and-drop browser board designer
#       (layout.html), mobile HTML5 remote (fjern.html), and unified playback session state.
# Endpoints: CLI/JSON-RPC [trm board|session|seek|sync_now|admin_*].
# Architecture: Queries optional content plugins strictly via [can trm ...] dispatch.

# TRM Touch-brett – egen Lyrion-plugin i RallarMekk.
# Flisbrett og brukerprofiler (Standard, Familie, Barn, Enkel XL) per Squeezebox Touch, felles
# «spilles nå»/spoling for Touch-appen, og layoutsiden. Snakker med TRM NRK Radio, TRM Storytel
# og TRM Pocket Casts bare via Lyrion-kommandoer; er en av dem slått av, virker resten.

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use Encode ();
use File::Basename ();
use File::Spec::Functions qw(catdir catfile);
use File::Spec ();
use HTTP::Status qw(RC_OK RC_NOT_FOUND RC_METHOD_NOT_ALLOWED);
use JSON::XS::VersionOneAndTwo;
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::OSDetect;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Utils::Versions;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmtouchboard',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMTOUCHBOARD',
});

my $prefs = preferences('plugin.trmtouchboard');

my @SERVICES = (['nrk', 'nrk_live'], ['st', 'st_books'], ['pc', 'pc_list']);

sub getDisplayName { 'PLUGIN_TRMTOUCHBOARD' }

sub initPlugin {
	my $class = shift;
	$prefs->init({ boards => {}, roon_ip => '' });

	# Første oppstart: hent brettene fra TrmKomplett (de gamle innstillingene står urørt)
	my $old = preferences('plugin.trmkomplett');
	if (!%{ $prefs->get('boards') || {} } && ref($old->get('boards')) eq 'HASH') {
		$prefs->set('boards', $old->get('boards'));
		$prefs->set('roon_ip', $old->get('roon_ip')) if $old->get('roon_ip');
		$log->warn('TRM: kopierte brett fra TrmKomplett');
	}

	if (main::WEBUI) {
		require Plugins::TrmTouchBoard::Settings;
		Plugins::TrmTouchBoard::Settings->new;
		require Slim::Web::Pages;
		require Slim::Web::HTTP;
		Slim::Web::Pages->addRawFunction(
			qr|^/?plugins/TrmTouchBoard/html/ll_covers/([A-Za-z0-9_-]{3,40})\.jpg$|,
			\&serveListenLaterCover
		);
	}

	Slim::Control::Request::addDispatch(['trm', 'board'],             [0, 1, 1, \&boardQuery]);
	Slim::Control::Request::addDispatch(['trm', 'board_acc'],         [1, 1, 1, \&boardAccQuery]);
	Slim::Control::Request::addDispatch(['trm', 'session'],           [1, 1, 0, \&sessionQuery]);
	Slim::Control::Request::addDispatch(['trm', 'seek'],              [1, 0, 1, \&seekCmd]);
	Slim::Control::Request::addDispatch(['trm', 'sync_now'],          [1, 0, 0, \&syncNowCmd]);
	Slim::Control::Request::addDispatch(['trm', 'listen_later'],      [0, 1, 1, \&listenLaterQuery]);
	Slim::Control::Request::addDispatch(['trm', 'admin_state'],       [0, 1, 0, \&adminStateQuery]);
	Slim::Control::Request::addDispatch(['trm', 'admin_save_board'],  [0, 0, 1, \&adminSaveBoardCmd]);
	Slim::Control::Request::addDispatch(['trm', 'admin_preset'],      [0, 0, 1, \&adminPresetCmd]);
	# Eldre kommandoer fra TrmKomplett (brukes av verktøy): sendes videre til riktig tjeneste
	Slim::Control::Request::addDispatch(['trm', 'admin_import_tok'],  [0, 0, 1, \&adminForwardCmd]);
	Slim::Control::Request::addDispatch(['trm', 'admin_login'],       [0, 0, 1, \&adminForwardCmd]);
	Slim::Control::Request::addDispatch(['trm', 'admin_del_account'], [0, 0, 1, \&adminForwardCmd]);

	eval {
		require Slim::Music::VirtualLibraries;
		Slim::Music::VirtualLibraries->registerLibrary({
			id      => 'trmTidalTracksOnly',
			name    => 'TIDAL tracks only (RallarMekk)',
			persist => 1,
			sql     => qq{
				INSERT OR IGNORE INTO library_track (library, track)
					SELECT '%s', tracks.id
					FROM tracks
					WHERE tracks.remote = 1
					  AND (tracks.url LIKE 'tidal:%%' OR tracks.extid LIKE 'tidal:%%')
			},
		});
	};
	if ($@) {
		$log->warn("TRM: kunne ikke registrere trmTidalTracksOnly: $@");
	}

	_registerTouchApplets();

	$class->SUPER::initPlugin(@_);
}

# Touch-applets i Touch-ens Applet-installasjon (Innstillinger > Avansert).
# Byggeskriptet legger RallarMekk-pakken for Touch (zip + sha1) og applets/manifest.json inn i denne
# pluginen. Touch-en kan ikke hente fra GitHub (ingen HTTPS i SqueezePlay), så zip-fila
# serveres fra Lyrion over vanlig HTTP på /trmapplets/<fil>, som JiveExtras gjør.
my %touchApplets;

sub _registerTouchApplets {
	my $dir  = catdir(File::Basename::dirname(__FILE__), 'applets');
	my $file = catfile($dir, 'manifest.json');
	return unless -f $file;

	my $list = eval {
		open(my $fh, '<:raw', $file) or die "$!\n";
		local $/;
		my $raw = <$fh>;
		close($fh);
		from_json($raw);
	};
	if (ref($list) ne 'ARRAY') {
		$log->error("TRM: kunne ikke lese applets/manifest.json: " . ($@ || 'feil format'));
		return;
	}

	for my $e (@$list) {
		next unless ref($e) eq 'HASH' && $e->{name} && $e->{version} && $e->{file};
		next unless $e->{file} =~ /^[A-Za-z0-9._-]+\.zip$/;
		my $path = catfile($dir, $e->{file});
		if (!-f $path) {
			$log->error("TRM: mangler $e->{file}");
			next;
		}
		$touchApplets{ $e->{file} } = { %$e, path => $path };
	}
	return unless %touchApplets;

	Slim::Control::Jive::registerExtensionProvider('trmtouchboard', \&_touchAppletProvider);
	Slim::Web::Pages->addRawDownload('^trmapplets/', \&_touchAppletFile, 'binary');
}

sub _touchAppletProvider {
	my $args = shift;
	my @res;

	if (($args->{type} || '') eq 'applet') {
		my $lang = $args->{lang} || 'EN';
		for my $e (values %touchApplets) {
			if ($args->{target} && $e->{target}) {
				next unless grep { $_ eq $args->{target} } split(/\|/, $e->{target});
			}
			if ($args->{version} && $e->{minTarget} && $e->{maxTarget}) {
				next unless Slim::Utils::Versions->checkVersion($args->{version}, $e->{minTarget}, $e->{maxTarget});
			}
			my %txt = map {
				my $h = $e->{$_};
				($_ => ref($h) eq 'HASH' ? ($h->{$lang} || $h->{EN} || '') : ($h || ''));
			} qw(title desc);
			push @res, {
				name    => $e->{name},
				version => $e->{version},
				sha     => lc($e->{sha} || ''),
				url     => Slim::Utils::Network::serverURL() . "/trmapplets/$e->{file}",
				relurl  => "/trmapplets/$e->{file}",
				title   => $txt{title} || $e->{name},
				desc    => $txt{desc},
				creator => $e->{creator} || 'RallarMekk',
			};
			delete $res[-1]{sha} unless $res[-1]{sha};
		}
	}

	$args->{cb}->(@{ $args->{pt} || [] }, \@res);
}

sub _touchAppletFile {
	my $path = shift || '';
	my ($file) = $path =~ m{^/?trmapplets/([A-Za-z0-9._-]+\.zip)$};
	return '' unless $file && $touchApplets{$file};
	return $touchApplets{$file}{path};
}


sub _fail {
	my ($request, $why) = @_;
	$log->error("TRM: $why");
	$request->addResult('error', $why);
	$request->setStatusDone();
}

sub _can {
	my ($cmd) = @_;
	my $r = Slim::Control::Request::executeRequest(undef, ['can', 'trm', $cmd, '?']);
	return $r && $r->getResult('_can') ? 1 : 0;
}

sub _results {
	my ($r) = @_;
	my $res = $r ? $r->getResults() : undef;
	return {} unless $res;
	return { map { $_ => $res->{$_} } keys %$res };
}

# Synkront kall til en annen TRM-plugin; {} hvis den er slått av
sub _askSync {
	my ($cmd, $client) = @_;
	return {} unless _can($cmd->[1]);
	return _results(Slim::Control::Request::executeRequest($client, $cmd));
}

# Asynkront kall; $cb får resultatene (eller undef hvis tjenesten er slått av)
sub _ask {
	my ($client, $cmd, $cb) = @_;
	return $cb->(undef) unless _can($cmd->[1]);
	my $done = 0;
	Slim::Control::Request::executeRequest($client, $cmd, sub {
		my $r = shift;
		return unless $r && $r->isStatusDone() && !$done++;
		$cb->(_results($r));
	});
}

# Fliser som trenger Storytel-tjenesten. Er den ikke installert, vises de ikke (brettene beholdes som lagret).
sub _er_storytel_flis {
	my ($t) = @_;
	my $kind = $t->{kind} || '';
	return 1 if $kind eq 'resume_st' || $kind eq 'st_book';
	return $kind eq 'app' && ($t->{ref} || '') eq 'storytel' ? 1 : 0;
}

sub _synlige_fliser {
	my ($tiles) = @_;
	my @t = @{ $tiles || [] };
	return \@t if _can('st_books');
	return [ grep { !_er_storytel_flis($_) } @t ];
}

# Ferdige brett, uten Storytel-fliser når tjenesten ikke er installert
sub _preset_board {
	my $board = _preset_board_alle(@_);
	$board->{tiles} = _synlige_fliser($board->{tiles});
	return $board;
}

sub _preset_board_alle {
	my ($preset) = @_;
	$preset ||= 'standard';

	if ($preset eq 'barn') {
		return {
			profile      => 'barn',
			label        => 'Barn (8 låste fliser)',
			grid         => '4x2',
			max_vol      => 60,
			lock_menu    => 1,
			roon_ip      => '',
			storytel_acc => '',
			pocket_acc   => '',
			tiles        => [
				{ kind => 'resume_st', name => 'Fortsett Lydbok',  color => '0x0284C7FF' },
				{ kind => 'app', ref => 'storytel', name => 'Mine Lydbøker', color => '0xEA580CFF' },
				{ kind => 'nrk_live', ref => 'radio_super', name => 'NRK Radio Super', color => '0xD97706FF' },
				{ kind => 'nrk_pod',  ref => 'supernytt',   name => 'Supernytt',       color => '0x2563EBFF' },
				{ kind => 'nrk_pod',  ref => 'eventyrstund', name => 'Eventyr',        color => '0x7C3AEDFF' },
				{ kind => 'nrk_live', ref => 'mp3',         name => 'NRK mP3',         color => '0x059669FF' },
				{ kind => 'nrk_live', ref => 'p1', name => 'NRK P1', color => '0x0369A1FF' },
				{ kind => 'app', ref => 'sleep',    name => 'Sovetimer',      color => '0x1E293BFF' },
			],
		};
	}
	if ($preset eq 'enkel') {
		return {
			profile      => 'enkel',
			label        => 'Enkel XL (Store, trygge fliser)',
			grid         => '3x2',
			max_vol      => 85,
			lock_menu    => 1,
			roon_ip      => '',
			storytel_acc => '',
			pocket_acc   => '',
			tiles        => [
				{ kind => 'nrk_live', ref => 'p1',    name => 'NRK P1', color => '0x0369A1FF' },
				{ kind => 'nrk_live', ref => 'p1pluss',        name => 'NRK P1+',         color => '0x1D4ED8FF' },
				{ kind => 'nrk_live', ref => 'alltid_nyheter', name => 'Alltid Nyheter',  color => '0x334155FF' },
				{ kind => 'resume_st',                         name => 'Fortsett Lydbok', color => '0xC2410CFF' },
				{ kind => 'app',      ref => 'horespill',      name => 'NRK Hørespill',   color => '0x78350FFF' },
				{ kind => 'app',      ref => 'alarm',          name => 'Vekkerklokke',    color => '0x374151FF' },
			],
		};
	}
	if ($preset eq 'familie') {
		return {
			profile      => 'familie',
			label        => 'Familie',
			grid         => '4x2',
			max_vol      => 90,
			lock_menu    => 0,
			roon_ip      => '',
			storytel_acc => '',
			pocket_acc   => '',
			tiles        => [
				{ kind => 'nrk_live',  ref => 'p1', name => 'NRK P1', color => '0x0369A1FF' },
				{ kind => 'nrk_live',  ref => 'p2',          name => 'NRK P2',          color => '0x0F766EFF' },
				{ kind => 'resume_st',                       name => 'Fortsett Lydbok', color => '0xC2410CFF' },
				{ kind => 'nrk_live',  ref => 'alltid_nyheter', name => 'Alltid Nyheter', color => '0x334155FF' },
				{ kind => 'app',       ref => 'nrk',         name => 'NRK Radio',       color => '0x0284C7FF' },
				{ kind => 'app',       ref => 'storytel',    name => 'Storytel',        color => '0xEA580CFF' },
				{ kind => 'app',       ref => 'horespill',   name => 'NRK Hørespill',   color => '0x78350FFF' },
				{ kind => 'app',       ref => 'alarm',       name => 'Vekkerklokke',    color => '0x374151FF' },
			],
		};
	}

	# Standard (flersidig 4x2 med alle apper, Roon, Fortsett og direktekanaler)
	return {
		profile      => 'standard',
		label        => 'Standard (Komplett Touch)',
		grid         => '4x2',
		max_vol      => 100,
		lock_menu    => 0,
		roon_ip      => '',
		storytel_acc => '',
		pocket_acc   => '',
		tiles        => [
			{ kind => 'app',       ref => 'nrk',            name => 'NRK Radio',       color => '0x0284C7FF' },
			{ kind => 'app',       ref => 'pocket',         name => 'Pocket Casts',    color => '0xDC2626FF' },
			{ kind => 'app',       ref => 'storytel',       name => 'Storytel',        color => '0xEA580CFF' },
			{ kind => 'app',       ref => 'roon',           name => 'Roon',     color => '0x312E81FF' },
			{ kind => 'resume_st',                          name => 'Fortsett Lydbok', color => '0xC2410CFF' },
			{ kind => 'resume_pc',                          name => 'Fortsett Podkast',color => '0xB91C1CFF' },
			{ kind => 'nrk_live',  ref => 'p2',             name => 'NRK P2',          color => '0x0F766EFF' },
			{ kind => 'app',       ref => 'alarm',          name => 'Vekkerklokke',    color => '0x374151FF' },
			{ kind => 'nrk_live',  ref => 'p1',    name => 'NRK P1', color => '0x0369A1FF' },
			{ kind => 'nrk_live',  ref => 'jazz',           name => 'NRK Jazz',        color => '0x6D28D9FF' },
			{ kind => 'nrk_pod',   ref => 'dagsnytt_atten', name => 'Dagsnytt 18',     color => '0x1E40AFFF' },
			{ kind => 'app',       ref => 'sleep',          name => 'Sovetimer',       color => '0x1E293BFF' },
		],
	};
}

sub _getBoardForMac {
	my ($mac) = @_;
	$mac = lc($mac || '');
	my $boards = $prefs->get('boards');
	$boards = {} unless ref($boards) eq 'HASH';
	if ($mac && ref($boards->{$mac}) eq 'HASH') {
		return $boards->{$mac};
	}
	return _preset_board('standard');
}

sub _saveBoardForMac {
	my ($mac, $board) = @_;
	$mac = lc($mac || '') or return;
	my $boards = { %{ $prefs->get('boards') || {} } };
	$boards->{$mac} = $board;
	$prefs->set('boards', $boards);
}

sub boardQuery {
	my $request = shift;
	my $client  = $request->client;
	my $mac     = $request->getParam('mac') || ($client && $client->id) || '';
	my $board   = _getBoardForMac($mac);
	my $tiles   = _synlige_fliser($board->{tiles});

	$request->setStatusProcessing();

	my $st_acc = $board->{storytel_acc} || '';
	my $pc_acc = $board->{pocket_acc}   || '';

	# Hent eventuell «Fortsett»-info for Storytel og Pocket Casts asynkront hvis brettet har slike fliser
	my $need_st = grep { ($_->{kind} || '') eq 'resume_st' } @$tiles;
	my $need_pc = grep { ($_->{kind} || '') eq 'resume_pc' } @$tiles;

	my ($res_st, $res_pc);
	my $pending = ($need_st ? 1 : 0) + ($need_pc ? 1 : 0);

	my $emit = sub {
		$request->addResult('profile',      $board->{profile}      || 'standard');
		$request->addResult('label',        $board->{label}        || 'RallarMekk');
		$request->addResult('grid',         $board->{grid}         || '4x2');
		$request->addResult('max_vol',      int($board->{max_vol}  || 100));
		$request->addResult('lock_menu',    $board->{lock_menu} ? 1 : 0);
		$request->addResult('roon_ip',      $board->{roon_ip}      || $prefs->get('roon_ip') || '');
		$request->addResult('storytel_acc', $st_acc);
		$request->addResult('pocket_acc',   $pc_acc);

		my $i = 0;
		for my $t (@$tiles) {
			my $kind  = $t->{kind}  || 'app';
			my $name  = $t->{name}  || 'Flis';
			my $sub   = $t->{sub}   || '';
			my $image = $t->{image};

			if ($kind eq 'resume_st' && $res_st) {
				$name  = $res_st->{title};
				$sub   = 'Storytel';
				$image = $res_st->{image};
			} elsif ($kind eq 'resume_pc' && $res_pc) {
				$name  = $res_pc->{podcast_title} || $res_pc->{title};
				$sub   = $res_pc->{title};
				$image = $res_pc->{image};
			}

			$request->addResultLoop('tiles_loop', $i, 'idx',   $i + 1);
			$request->addResultLoop('tiles_loop', $i, 'kind',  $kind);
			$request->addResultLoop('tiles_loop', $i, 'ref',   $t->{ref}   || '');
			$request->addResultLoop('tiles_loop', $i, 'acc',   $t->{acc}   || '');
			$request->addResultLoop('tiles_loop', $i, 'url',   $t->{url}   || '');
			$request->addResultLoop('tiles_loop', $i, 'name',  $name);
			$request->addResultLoop('tiles_loop', $i, 'sub',   $sub);
			$request->addResultLoop('tiles_loop', $i, 'color', $t->{color} || '0x2A3038FF');
			$request->addResultLoop('tiles_loop', $i, 'image', $image) if $image;
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	};

	return $emit->() if $pending == 0;


	my $sent = 0;
	my $step_done = sub {
		$pending--;
		$emit->() if $pending <= 0 && !$sent++;
	};
	# Svarer en tjeneste ikke, vises brettet likevel etter 5 s
	Slim::Utils::Timers::setTimer(undef, time() + 5, sub { $emit->() unless $sent++ });

	if ($need_st) {
		# Brettets egen Touch (mac), også når den styrer en annen spiller: siste bok er per Touch
		_ask($client, ['trm', 'st_resume_info', "acc:$st_acc", ($mac ? "mac:$mac" : ())], sub {
			my $r = shift;
			$res_st = { title => $r->{title}, image => $r->{image} } if $r && $r->{title};
			$step_done->();
		});
	}
	if ($need_pc) {
		_ask($client, ['trm', 'pc_resume_info', "acc:$pc_acc"], sub {
			my $r = shift;
			$res_pc = $r if $r && $r->{title};
			$step_done->();
		});
	}
}

# Kontoen brettet har valgt for en tjeneste (brukes av TRM Storytel / TRM Pocket Casts)
sub boardAccQuery {
	my $request = shift;
	my $client  = $request->client;
	my $svc     = $request->getParam('service') || '';
	my $board   = _getBoardForMac($request->getParam('mac') || ($client && $client->id));
	my $acc     = $svc eq 'storytel' ? ($board->{storytel_acc} || '')
	            : $svc eq 'pocket'   ? ($board->{pocket_acc}   || '')
	            : '';
	$request->addResult('acc', $acc);
	$request->setStatusDone();
}

# Den tjenesten som sist startet noe på denne spilleren og fortsatt spiller den
sub _activeService {
	my ($client) = @_;
	my ($best, $bestRes);
	for my $s (@SERVICES) {
		my $res = _askSync(['trm', "$s->[0]_session"], $client);
		next unless $res->{active};
		if (!$best || ($res->{started_at} || 0) > ($bestRes->{started_at} || 0)) {
			($best, $bestRes) = ($s->[0], $res);
		}
	}
	return ($best, $bestRes);
}

sub sessionQuery {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
	my ($svc, $res) = _activeService($client);
	if (!$svc) {
		$request->addResult('active', 0);
	} else {
		$request->addResult($_, $res->{$_}) for grep { $_ ne 'started_at' } keys %$res;
	}
	$request->setStatusDone();
}

sub seekCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
	my $pos     = int($request->getParam('pos') // 0);
	my $lag     = $request->getParam('lag');
	my ($svc)   = _activeService($client);
	if (!$svc) {
		$pos = 0 if $pos < 0;
		eval { $client->execute(['time', $pos]) };
		$request->addResult('pos', $pos);
		return $request->setStatusDone();
	}
	$request->setStatusProcessing();
	_ask($client, ['trm', "${svc}_seek", "pos:$pos", (defined $lag ? ("lag:$lag") : ())], sub {
		my $r = shift || {};
		$request->addResult($_, $r->{$_}) for keys %$r;
		$request->setStatusDone();
	});
}

sub syncNowCmd {
	my $request = shift;
	my $client  = $request->client or return _fail($request, 'Mangler spiller');
	_askSync(['trm', "$_->[0]_sync_now"], $client) for @SERVICES;
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub adminForwardCmd {
	my $request = shift;
	my $svc  = $request->getParam('service') || '';
	my $pre  = $svc eq 'storytel' ? 'st' : $svc eq 'pocketcasts' ? 'pc' : '';
	return _fail($request, "Ukjent tjeneste: $svc") unless $pre;
	my $cmd  = $request->getRequest(1);
	my @args = map { "$_:" . $request->getParam($_) }
	           grep { defined $request->getParam($_) } qw(id label email password jwt sst token uuid);
	$request->setStatusProcessing();
	_ask(undef, ['trm', "${pre}_$cmd", @args], sub {
		my $r = shift;
		return _fail($request, "Tjenesten $svc er slått av") unless $r;
		$request->addResult($_, $r->{$_}) for keys %$r;
		$request->setStatusDone();
	});
}

sub adminStateQuery {
	my $request = shift;

	my @players;
	for my $c (Slim::Player::Client::clients()) {
		push @players, {
			mac       => lc($c->id),
			name      => $c->name,
			model     => $c->model,
			ip        => $c->ip,
			is_touch  => ($c->model eq 'fab4' ? 1 : 0),
		};
	}

	my @st_list = map { { id => $_->{id}, label => $_->{label}, email => $_->{email} } } @{ _askSync(['trm', 'st_accounts'])->{accounts_loop} || [] };
	my @pc_list = map { { id => $_->{id}, label => $_->{label}, email => $_->{email} } } @{ _askSync(['trm', 'pc_accounts'])->{accounts_loop} || [] };
	my $nrk  = _askSync(['trm', 'nrk_live']);
	my $favs = _askSync(['trm', 'nrk_favs']);

	my $boards = $prefs->get('boards') || {};
	$request->addResult('players',             \@players);
	$request->addResult('storytel_accounts',   \@st_list);
	$request->addResult('pocketcasts_accounts',\@pc_list);
	$request->addResult('boards',              $boards);
	$request->addResult('nrk_channels',        $nrk->{channels_loop}  || []);
	$request->addResult('nrk_favorites',       $favs->{favs_loop}     || []);
	$request->addResult('services', {
		storytel => _can('st_books')   ? 1 : 0,
		pocket   => _can('pc_list')    ? 1 : 0,
		nrk      => _can('nrk_live')   ? 1 : 0,
	});
	$request->addResult('default_board',       _preset_board('standard'));
	$request->setStatusDone();
}

sub adminSaveBoardCmd {
	my $request = shift;
	my $mac     = lc($request->getParam('mac')  || '') or return _fail($request, 'Mangler MAC');
	my $raw     = $request->getParam('json') || ''     or return _fail($request, 'Mangler JSON');
	my $board   = eval { from_json($raw) };
	# from_json venter UTF-8-bytes, men JSON-RPC har allerede gjort teksten om til tegn: æøå i
	# brettet (f.eks. «som før» i navnet) ga «Ugyldig JSON». Prøv da på nytt med teksten som UTF-8.
	$board = eval { from_json(Encode::encode('UTF-8', $raw)) } unless ref($board) eq 'HASH';
	return _fail($request, 'Ugyldig JSON') unless ref($board) eq 'HASH';
	_saveBoardForMac($mac, $board);
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub adminPresetCmd {
	my $request = shift;
	my $mac     = lc($request->getParam('mac') || '') or return _fail($request, 'Mangler MAC');
	my $preset  = $request->getParam('preset') || 'standard';
	my $board   = _preset_board($preset);
	_saveBoardForMac($mac, $board) unless $request->getParam('dry');
	$request->addResult('ok',    1);
	$request->addResult('board', $board);
	$request->setStatusDone();
}

sub _cacheDir {
	return preferences('server')->get('cachedir') || Slim::Utils::OSDetect::dirsFor('cache') || '/tmp';
}

sub listenLaterQuery {
	my $request = shift;
	my $bridgeSync = '/mnt/mmcblk0p2/roon-bridge/sync-cron.sh';
	if ($request->getParam('refresh') && -x $bridgeSync) {
		system($bridgeSync . ' >/dev/null 2>&1 </dev/null &');
		$request->addResult('refresh_started', 1);
	}

	my $file = File::Spec->catfile(_cacheDir(), 'trm_listen_later.json');
	my $data;
	if (-f $file && open my $fh, '<:raw', $file) {
		local $/;
		my $raw = <$fh>;
		close $fh;
		if (defined $raw && length($raw)) {
			$raw =~ s/^\xEF\xBB\xBF//;
			$data = eval { from_json($raw) };
			$data = eval { from_json(Encode::encode('UTF-8', $raw)) } unless ref($data) eq 'HASH';
		}
	}
	$data = {} unless ref($data) eq 'HASH';

	$request->addResult('paired',          $data->{paired} ? 1 : 0);
	$request->addResult('awaiting_enable', $data->{awaiting_enable} ? 1 : 0);
	$request->addResult('core_name',       $data->{core_name}  || '');
	$request->addResult('updated_at',      $data->{updated_at} || '');
	$request->addResult('waiting',         int($data->{waiting} || 0));

	my $items = ref($data->{items}) eq 'ARRAY' ? $data->{items} : [];
	my $i = 0;
	for my $it (@$items) {
		next unless ref($it) eq 'HASH';
		$request->addResultLoop('items_loop', $i, 'kind',   $it->{kind}   // 'album');
		$request->addResultLoop('items_loop', $i, 'key',    $it->{key}    // '');
		$request->addResultLoop('items_loop', $i, 'title',  $it->{title}  // '');
		$request->addResultLoop('items_loop', $i, 'artist', $it->{artist} // '');
		$request->addResultLoop('items_loop', $i, 'album',  $it->{album}  // '');
		$request->addResultLoop('items_loop', $i, 'year',   int($it->{year} || 0));
		$request->addResultLoop('items_loop', $i, 'source', $it->{source} // 'TIDAL');
		$request->addResultLoop('items_loop', $i, 'format', $it->{format} // '');
		$request->addResultLoop('items_loop', $i, 'added',  $it->{added}  // '');
		$request->addResultLoop('items_loop', $i, 'image',  $it->{image}  // '');
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}

sub serveListenLaterCover {
	my ($httpClient, $response) = @_;
	my $req    = $response->request;
	my $method = uc($req->method // '');
	if ($method ne 'GET' && $method ne 'HEAD') {
		my $empty = '';
		$response->code(RC_METHOD_NOT_ALLOWED);
		$response->header('Connection' => 'close');
		$response->content_length(0);
		return Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$empty, 1, 0);
	}
	my $path = eval { $req->uri->path } // ($req->uri . '');
	if ($path !~ m|/ll_covers/([A-Za-z0-9_-]{3,40})\.jpg$|) {
		my $empty = '';
		$response->code(RC_NOT_FOUND);
		$response->header('Connection' => 'close');
		$response->content_length(0);
		return Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$empty, 1, 0);
	}
	my $id   = $1;
	my $file = File::Spec->catfile(_cacheDir(), 'trm_listen_later_covers', "$id.jpg");
	my $fh;
	if (!-f $file || !open $fh, '<:raw', $file) {
		my $empty = '';
		$response->code(RC_NOT_FOUND);
		$response->header('Connection' => 'close');
		$response->content_length(0);
		return Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$empty, 1, 0);
	}
	local $/;
	my $bytes = <$fh>;
	close $fh;
	$bytes = '' unless defined $bytes;

	$response->code(RC_OK);
	$response->content_type('image/jpeg');
	$response->header('Cache-Control' => 'public, max-age=604800');
	$response->header('Connection'    => 'close');
	$response->content_length(length($bytes));
	my $body = $method eq 'HEAD' ? '' : $bytes;
	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$body, 1, 0);
}

1;
