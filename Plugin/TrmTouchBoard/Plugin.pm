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
use Slim::Utils::Network;
use Slim::Utils::OSDetect;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Web::HTTP;
use Slim::Utils::Timers;
use Slim::Utils::Versions;

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmtouchboard',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMTOUCHBOARD',
});

my $prefs = preferences('plugin.trmtouchboard');

my @SERVICES = (['nrk', 'nrk_live'], ['st', 'st_books'], ['pc', 'pc_list'], ['pod', 'pod_list']);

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

my $origRequestExecute;

sub postinitPlugin {
	if (!$origRequestExecute && defined &Slim::Control::Request::execute) {
		$origRequestExecute = \&Slim::Control::Request::execute;
		no warnings 'redefine';
		*Slim::Control::Request::execute = \&_guardedRequestExecute;
	}
}

sub shutdownPlugin {
	if ($origRequestExecute) {
		no warnings 'redefine';
		*Slim::Control::Request::execute = $origRequestExecute;
		$origRequestExecute = undef;
	}
}

my $csrfToken = '';
my $rngCounter = 0;
my %hostIpCache;
my @kernelRoutesCache;
my $kernelRoutesAt = 0;

sub _trim {
	my $s = shift // '';
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _randHex16 {
	my $bytes = '';
	if (open(my $ur, '<:raw', '/dev/urandom')) {
		my $n = read($ur, $bytes, 16);
		close $ur;
		return unpack('H*', $bytes) if defined($n) && $n == 16;
	}
	my $prng = eval { require Crypt::PRNG; Crypt::PRNG::random_bytes_hex(16) };
	return lc($prng) if defined($prng) && $prng =~ /^[0-9a-f]{32}$/i;
	# Kryssplattform fallback for Windows Lyrion uten /dev/urandom (aldri die i WebUI)
	require Digest::SHA;
	require Time::HiRes;
	$rngCounter++;
	my $tick = eval { require Win32; Win32::GetTickCount() } // 0;
	my $seed = join(':', Time::HiRes::time(), $$, $rngCounter, $tick, rand(), rand(), \$csrfToken);
	return substr(Digest::SHA::hmac_sha256_hex($seed, "TRM-CSRF-$^O-$$"), 0, 32);
}

sub _constTimeEq {
	my ($a, $b) = @_;
	return 0 unless defined $a && defined $b;
	return 0 unless length($a) == length($b) && length($a) > 0;
	my $diff = 0;
	for my $i (0 .. length($a) - 1) {
		$diff |= ord(substr($a, $i, 1)) ^ ord(substr($b, $i, 1));
	}
	return $diff == 0 ? 1 : 0;
}

sub hentCsrfToken {
	if (!length($csrfToken)) {
		$csrfToken = _randHex16() . _randHex16();
	}
	return $csrfToken;
}

sub verifiserCsrfToken {
	my ($cand) = @_;
	return 0 unless length($csrfToken);
	return _constTimeEq(_trim($cand), $csrfToken);
}

sub _cleanIp {
	my ($ip) = @_;
	$ip //= '';
	$ip =~ s/^\s+|\s+$//g;
	$ip =~ s/^::ffff://i;
	$ip = $1 if $ip =~ /^(\d+\.\d+\.\d+\.\d+):\d+$/;
	return $ip;
}

sub _isLoopbackIp {
	my ($ip) = @_;
	$ip = _cleanIp($ip);
	return 0 unless length($ip);
	return 1 if $ip eq '127.0.0.1' || $ip eq '::1' || $ip =~ /^127\./;
	return 0;
}

sub _hasSshTunnelExposure {
	return 1 if -d '/usr/local/etc/ssh/tunnel' || -d '/etc/trm-ssh-tunnel' || -f '/usr/local/sbin/trm-tunnel-nokkel.sh';
	my $devs = eval { preferences('plugin.trmmobilserver')->get('devices') };
	return 1 if ref($devs) eq 'HASH' && scalar(keys %$devs) > 0;
	my $ute = eval { preferences('plugin.trmmobilserver')->get('ute') };
	return 1 if ref($ute) eq 'ARRAY' && scalar(@$ute) > 0;
	return 1 if !ref($ute) && defined($ute) && length(_trim($ute)) > 0;
	return 0;
}

sub _extractHttpPeerIp {
	my ($httpClient) = @_;
	return '' unless defined $httpClient;
	my $peer;
	$peer = eval { $httpClient->peerhost } if ref($httpClient);
	$peer = $Slim::Web::HTTP::peeraddr{$httpClient} if !defined($peer) || !length($peer);
	return _cleanIp($peer);
}

sub _extractRpcPeerIp {
	my ($request) = @_;
	my $conn = $request->connectionID;
	return '' unless defined $conn;
	return _extractHttpPeerIp($conn);
}

sub _isPrivateLanIpv4 {
	my ($ip) = @_;
	return 0 unless defined $ip && $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
	my ($a, $b, $c, $d) = (int($1), int($2), int($3), int($4));
	return 0 if $a > 255 || $b > 255 || $c > 255 || $d > 255;
	return 0 if $a == 127 || $a == 0;
	return 0 if $d < 1 || $d > 254;
	return 1 if $a == 10;
	return 1 if $a == 192 && $b == 168;
	return 1 if $a == 172 && $b >= 16 && $b <= 31;
	return 0;
}

sub _ipv4ToU32 {
	my ($ip) = @_;
	return undef unless _isPrivateLanIpv4($ip);
	my ($a, $b, $c, $d) = map { int($_) } split(/\./, $ip);
	return ($a << 24) | ($b << 16) | ($c << 8) | $d;
}

sub _peerMatchesLocalKernelSubnet {
	my ($peerIp, $serverIp) = @_;
	my $peerU32 = _ipv4ToU32($peerIp);
	return undef unless defined $peerU32;
	my $now = time();
	if ($now - $kernelRoutesAt >= 60) {
		@kernelRoutesCache = ();
		$kernelRoutesAt = $now;
		if (open(my $rfh, '<', '/proc/net/route')) {
			while (my $line = <$rfh>) {
				next if $line =~ /^Iface\b/;
				my ($iface, $destHex, $gwHex, undef, undef, undef, undef, $maskHex) = split(/\s+/, $line);
				next unless defined $maskHex && $gwHex eq '00000000';
				next if $iface =~ /^(?:lo|tun|tap|wg|tailscale|docker|br-|veth|virbr|cni)/i;
				next unless $destHex =~ /^[0-9A-Fa-f]{8}$/ && $maskHex =~ /^[0-9A-Fa-f]{8}$/;
				my $destU32 = unpack('N', pack('V', hex($destHex)));
				my $maskU32 = unpack('N', pack('V', hex($maskHex)));
				next if $maskU32 == 0 || $maskU32 == 0xFFFFFFFF;
				push @kernelRoutesCache, [$destU32, $maskU32];
			}
			close $rfh;
		}
	}
	return undef unless @kernelRoutesCache;
	my $srvU32 = defined($serverIp) ? _ipv4ToU32($serverIp) : undef;
	if (defined $srvU32) {
		for my $rt (@kernelRoutesCache) {
			my ($d, $m) = @$rt;
			if (($srvU32 & $m) == ($d & $m)) {
				return (($peerU32 & $m) == ($d & $m)) ? 1 : 0;
			}
		}
	}
	for my $rt (@kernelRoutesCache) {
		my ($d, $m) = @$rt;
		return 1 if ($peerU32 & $m) == ($d & $m);
	}
	return 0;
}

sub _resolveHostIpv4 {
	my ($host) = @_;
	$host = _trim($host);
	return undef unless length $host;
	return $host if _isPrivateLanIpv4($host);
	my $now = time();
	if (exists $hostIpCache{$host} && ($now - ($hostIpCache{$host}{ts} // 0)) < 60) {
		return $hostIpCache{$host}{ip};
	}
	my $packed = eval { (gethostbyname($host))[4] };
	my $ip;
	if (defined $packed && length($packed) == 4) {
		my $cand = join('.', unpack('C4', $packed));
		$ip = $cand if _isPrivateLanIpv4($cand);
	}
	%hostIpCache = () if scalar(keys %hostIpCache) > 32;
	$hostIpCache{$host} = { ip => $ip, ts => $now };
	return $ip;
}

sub _isLanPeer {
	my ($peer) = @_;
	$peer = _cleanIp($peer);
	return 0 unless length($peer);
	if (_isLoopbackIp($peer)) {
		# På en lokal PC/Mac/Linux uten oppsatt SSH-tunnel skal http://localhost:9000 fungere normalt.
		# På piCorePlayer/Linux med SSH-tunnel sperres 127.0.0.1 strengt.
		return _hasSshTunnelExposure() ? 0 : 1;
	}
	return 0 if $peer eq '0.0.0.0';
	return 0 unless _isPrivateLanIpv4($peer);

	my $mobilLanHost = eval { _trim(preferences('plugin.trmmobilserver')->get('lan_host')) } // '';
	my $srvAddr = eval { _trim(Slim::Utils::Network::serverAddr()) } // '';
	my $lanIp = _resolveHostIpv4($mobilLanHost) || _resolveHostIpv4($srvAddr);

	my $kernelMatch = _peerMatchesLocalKernelSubnet($peer, $lanIp);
	return $kernelMatch if defined $kernelMatch;

	if (defined $lanIp && $lanIp =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})$/) {
		my $prefix = "$1.";
		return ($peer =~ /^\Q$prefix\E(\d{1,3})$/ && int($1) >= 1 && int($1) <= 254) ? 1 : 0;
	}
	# Fallback når serverens eget vertsnavn løses til 127.0.1.1 (Debian/Windows uten TrmMobilServer)
	return 1;
}

sub _isAllowedOriginOrHostValue {
	my ($rawHost) = @_;
	$rawHost = lc(_trim($rawHost));
	return 0 unless length $rawHost;
	my $h;
	if ($rawHost =~ /^\[([0-9a-f:]+)\](?::\d+)?$/i) {
		$h = "[$1]";
	} elsif ($rawHost =~ /^([^:]+)(?::\d+)?$/) {
		$h = $1;
	} else {
		return 0;
	}
	return 1 if $h eq '127.0.0.1' || $h eq 'localhost' || $h eq '[::1]';
	return 1 if _isPrivateLanIpv4($h);
	my $mobilLanHost = eval { lc(_trim(preferences('plugin.trmmobilserver')->get('lan_host'))) } // '';
	my $srvAddr = eval { lc(_trim(Slim::Utils::Network::serverAddr())) } // '';
	return 1 if length($mobilLanHost) && $h eq $mobilLanHost;
	return 1 if length($srvAddr) && $h eq $srvAddr;
	return 0;
}

sub _isValidLocalHostHeader {
	my ($req) = @_;
	return 0 unless defined $req;

	my $secFetch = lc(_trim(eval { $req->header('Sec-Fetch-Site') } // ''));
	return 0 if $secFetch eq 'cross-site';

	my $host = eval { $req->header('Host') };
	return 0 unless _isAllowedOriginOrHostValue($host);

	my $origin = lc(_trim(eval { $req->header('Origin') } // ''));
	if (length $origin) {
		return 0 if $origin eq 'null';
		return 0 unless $origin =~ m{^https?://([^/]+)};
		return 0 unless _isAllowedOriginOrHostValue($1);
	}
	return 1;
}

sub kreverAdminPin {
	my $harPinFn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'harAdminPin');
	return ($harPinFn && $harPinFn->()) ? 1 : 0;
}

sub verifiserAdminPin {
	my ($peer, $pin) = @_;
	my $harPinFn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'harAdminPin');
	return (1, undef) unless $harPinFn && $harPinFn->();
	my $fn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'verifiserAdminPin');
	return $fn->($peer, $pin) if $fn;
	return (1, undef);
}

sub _isDirectLanMutationAllowed {
	my ($request) = @_;
	my $src = $request->source // '';
	return 1 if !length($src) && !defined($request->connectionID);
	my $peer = _extractRpcPeerIp($request);
	return _isLanPeer($peer) ? 1 : 0;
}

sub _isSecretCredentialPref {
	my ($name) = @_;
	$name = lc(_trim($name));
	return 0 unless length $name;
	return 1 if $name =~ /^plugin\.trmmobilserver:(?:admin_pin_hash|admin_pin_salt|devices)$/;
	return 1 if $name =~ /^plugin\.trmpocketcasts:accounts/;
	return 1 if $name =~ /^plugin\.trmstorytel:accounts/;
	return 1 if $name =~ /(?:^|:)(?:password|securitysecret)$/;
	return 0;
}

sub _isProtectedTrmPref {
	my ($name, $isWrite) = @_;
	$name = lc(_trim($name));
	return 0 unless length $name;
	return 1 if $name =~ /^plugin\.trm(?:mobilserver|hjemmeforbindelse|pocketcasts|storytel|rettigheter):/;
	return 1 if $name =~ /(?:^|:)(?:authorize|password|username|securitysecret)$/;
	return 1 if $isWrite && $name =~ /^plugin\.(?:trmtouchboard|trmnrkradio|trmvekker|bilderamme|yrvaer|extensions|state):/;
	return 0;
}

sub _guardedRequestExecute {
	my $request = $_[0];
	my $cmd0 = ref($request) ? ($request->getRequest(0) // '') : '';
	if ($cmd0 eq 'pref' || $cmd0 eq 'playerpref') {
		my $r1 = $request->getRequest(1) // '';
		my $isValidate = ($r1 eq 'validate') ? 1 : 0;
		my $prefName = $request->getParam('_prefname')
			// $request->getParam('_setting')
			// ($isValidate ? $request->getRequest(2) : $r1)
			// '';
		my $newVal = $request->getParam('value')
			// $request->getParam('_newvalue')
			// $request->getParam('_value')
			// ($isValidate ? $request->getRequest(3) : $request->getRequest(2));
		my $isWrite = ($isValidate || !$request->isQuery() || (defined($newVal) && $newVal ne '?')) ? 1 : 0;
		my $isExternal = (length($request->source // '') || defined($request->connectionID)) ? 1 : 0;
		if ($isExternal && _isSecretCredentialPref($prefName)) {
			$log->warn("TRM: avviste ekstern RPC-tilgang til hemmelig innstilling '$prefName'");
			$request->addResult('error', _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_SECRET_PREF'));
			$request->setStatusDone();
			return;
		}
		if (_isProtectedTrmPref($prefName, $isWrite) && !_isDirectLanMutationAllowed($request)) {
			$log->warn("TRM: avviste tilgang til beskyttet innstilling '$prefName' fra ikke-LAN/tunnel");
			$request->addResult('error', _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_PROTECTED_PREF'));
			$request->setStatusDone();
			return;
		}
	}
	goto &$origRequestExecute;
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
			label        => string('PLUGIN_TRMTOUCHBOARD_PRESET_KIDS_LABEL'),
			grid         => '4x2',
			max_vol      => 60,
			lock_menu    => 1,
			roon_ip      => '',
			storytel_acc => '',
			pocket_acc   => '',
			tiles        => [
				{ kind => 'resume_st', name => string('PLUGIN_TRMTOUCHBOARD_TILE_RESUME_AUDIOBOOK'),  color => '0x0284C7FF' },
				{ kind => 'app', ref => 'storytel', name => string('PLUGIN_TRMTOUCHBOARD_TILE_MY_AUDIOBOOKS'), color => '0xEA580CFF' },
				{ kind => 'nrk_live', ref => 'radio_super', name => 'NRK Radio Super', color => '0xD97706FF' },
				{ kind => 'nrk_pod',  ref => 'supernytt',   name => 'Supernytt',       color => '0x2563EBFF' },
				{ kind => 'nrk_pod',  ref => 'eventyrstund', name => string('PLUGIN_TRMTOUCHBOARD_TILE_FAIRY_TALES'),        color => '0x7C3AEDFF' },
				{ kind => 'nrk_live', ref => 'mp3',         name => 'NRK mP3',         color => '0x059669FF' },
				{ kind => 'nrk_live', ref => 'p1', name => 'NRK P1', color => '0x0369A1FF' },
				{ kind => 'app', ref => 'sleep',    name => string('PLUGIN_TRMTOUCHBOARD_TILE_SLEEP_TIMER'),      color => '0x1E293BFF' },
			],
		};
	}
	if ($preset eq 'enkel') {
		return {
			profile      => 'enkel',
			label        => string('PLUGIN_TRMTOUCHBOARD_PRESET_SIMPLE_LABEL'),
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
				{ kind => 'resume_st',                         name => string('PLUGIN_TRMTOUCHBOARD_TILE_RESUME_AUDIOBOOK'), color => '0xC2410CFF' },
				{ kind => 'app',      ref => 'horespill',      name => string('PLUGIN_TRMTOUCHBOARD_TILE_NRK_DRAMA'),   color => '0x78350FFF' },
				{ kind => 'app',      ref => 'alarm',          name => string('PLUGIN_TRMTOUCHBOARD_TILE_ALARM_CLOCK'),    color => '0x374151FF' },
			],
		};
	}
	if ($preset eq 'familie') {
		return {
			profile      => 'familie',
			label        => string('PLUGIN_TRMTOUCHBOARD_PRESET_FAMILY_LABEL'),
			grid         => '4x2',
			max_vol      => 90,
			lock_menu    => 0,
			roon_ip      => '',
			storytel_acc => '',
			pocket_acc   => '',
			tiles        => [
				{ kind => 'nrk_live',  ref => 'p1', name => 'NRK P1', color => '0x0369A1FF' },
				{ kind => 'nrk_live',  ref => 'p2',          name => 'NRK P2',          color => '0x0F766EFF' },
				{ kind => 'resume_st',                       name => string('PLUGIN_TRMTOUCHBOARD_TILE_RESUME_AUDIOBOOK'), color => '0xC2410CFF' },
				{ kind => 'nrk_live',  ref => 'alltid_nyheter', name => 'Alltid Nyheter', color => '0x334155FF' },
				{ kind => 'app',       ref => 'nrk',         name => 'NRK Radio',       color => '0x0284C7FF' },
				{ kind => 'app',       ref => 'storytel',    name => 'Storytel',        color => '0xEA580CFF' },
				{ kind => 'app',       ref => 'horespill',   name => string('PLUGIN_TRMTOUCHBOARD_TILE_NRK_DRAMA'),   color => '0x78350FFF' },
				{ kind => 'app',       ref => 'alarm',       name => string('PLUGIN_TRMTOUCHBOARD_TILE_ALARM_CLOCK'),    color => '0x374151FF' },
			],
		};
	}

	# Standard (flersidig 4x2 med alle apper, Roon, Fortsett og direktekanaler)
	return {
		profile      => 'standard',
		label        => string('PLUGIN_TRMTOUCHBOARD_PRESET_STANDARD_LABEL'),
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
			{ kind => 'resume_st',                          name => string('PLUGIN_TRMTOUCHBOARD_TILE_RESUME_AUDIOBOOK'), color => '0xC2410CFF' },
			{ kind => 'resume_pc',                          name => string('PLUGIN_TRMTOUCHBOARD_TILE_RESUME_PODCAST'),color => '0xB91C1CFF' },
			{ kind => 'nrk_live',  ref => 'p2',             name => 'NRK P2',          color => '0x0F766EFF' },
			{ kind => 'app',       ref => 'alarm',          name => string('PLUGIN_TRMTOUCHBOARD_TILE_ALARM_CLOCK'),    color => '0x374151FF' },
			{ kind => 'nrk_live',  ref => 'p1',    name => 'NRK P1', color => '0x0369A1FF' },
			{ kind => 'nrk_live',  ref => 'jazz',           name => 'NRK Jazz',        color => '0x6D28D9FF' },
			{ kind => 'nrk_pod',   ref => 'dagsnytt_atten', name => 'Dagsnytt 18',     color => '0x1E40AFFF' },
			{ kind => 'app',       ref => 'sleep',          name => string('PLUGIN_TRMTOUCHBOARD_TILE_SLEEP_TIMER'),       color => '0x1E293BFF' },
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
			my $name  = $t->{name}  || _tr($client, 'PLUGIN_TRMTOUCHBOARD_TILE_DEFAULT');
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
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMTOUCHBOARD_ERR_NO_PLAYER'));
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
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMTOUCHBOARD_ERR_NO_PLAYER'));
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
	my $client  = $request->client or return _fail($request, _tr(undef, 'PLUGIN_TRMTOUCHBOARD_ERR_NO_PLAYER'));
	_askSync(['trm', "$_->[0]_sync_now"], $client) for @SERVICES;
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub _authorizeBoardAdminRpc {
	my ($request, $tunnelMsg) = @_;
	my $src = $request->source // '';
	return (1, undef) if !length($src) && !defined($request->connectionID);
	if (!_isDirectLanMutationAllowed($request)) {
		return (0, $tunnelMsg || _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_TUNNEL_CHANGE'));
	}
	if (!verifiserCsrfToken($request->getParam('csrf'))) {
		return (0, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_CSRF'));
	}
	if (kreverAdminPin()) {
		my ($ok, $err) = verifiserAdminPin(_extractRpcPeerIp($request), $request->getParam('pin'));
		return (0, $err) unless $ok;
	}
	return (1, undef);
}

sub adminForwardCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeBoardAdminRpc($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_TUNNEL_ACCOUNT'));
	return _fail($request, $authErr) unless $authOk;
	my $svc  = $request->getParam('service') || '';
	my $pre  = $svc eq 'storytel' ? 'st' : $svc eq 'pocketcasts' ? 'pc' : '';
	return _fail($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_UNKNOWN_SERVICE', $svc)) unless $pre;
	my $cmd  = $request->getRequest(1);
	my @args = map { "$_:" . $request->getParam($_) }
	           grep { defined $request->getParam($_) } qw(id label email password jwt sst token uuid);
	$request->setStatusProcessing();
	_ask(undef, ['trm', "${pre}_$cmd", @args], sub {
		my $r = shift;
		return _fail($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_SERVICE_OFF', $svc)) unless $r;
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
	my $erLan = _isDirectLanMutationAllowed($request) ? 1 : 0;
	$request->addResult('er_lan_klient',       $erLan);
	$request->addResult('krever_admin_pin',    kreverAdminPin() ? 1 : 0);
	$request->addResult('trm_csrf',            $erLan ? hentCsrfToken() : '');
	$request->setStatusDone();
}

sub adminSaveBoardCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeBoardAdminRpc($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_TUNNEL_SAVE_BOARD'));
	return _fail($request, $authErr) unless $authOk;
	my $mac     = lc($request->getParam('mac')  || '') or return _fail($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_NO_MAC'));
	my $raw     = $request->getParam('json') || ''     or return _fail($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_NO_JSON'));
	my $board   = eval { from_json($raw) };
	# from_json venter UTF-8-bytes, men JSON-RPC har allerede gjort teksten om til tegn: æøå i
	# brettet (f.eks. «som før» i navnet) ga «Ugyldig JSON». Prøv da på nytt med teksten som UTF-8.
	$board = eval { from_json(Encode::encode('UTF-8', $raw)) } unless ref($board) eq 'HASH';
	return _fail($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_INVALID_JSON')) unless ref($board) eq 'HASH';
	_saveBoardForMac($mac, $board);
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub adminPresetCmd {
	my $request = shift;
	if (!$request->getParam('dry')) {
		my ($authOk, $authErr) = _authorizeBoardAdminRpc($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_TUNNEL_SAVE_PRESET'));
		return _fail($request, $authErr) unless $authOk;
	}
	my $mac     = lc($request->getParam('mac') || '') or return _fail($request, _tr($request->client, 'PLUGIN_TRMTOUCHBOARD_ERR_NO_MAC'));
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

my $lastListenLaterRefresh = 0;

sub listenLaterQuery {
	my $request = shift;
	my $bridgeSync = '/mnt/mmcblk0p2/roon-bridge/sync-cron.sh';
	if ($request->getParam('refresh') && -x $bridgeSync && (time() - $lastListenLaterRefresh) >= 15) {
		$lastListenLaterRefresh = time();
		system($bridgeSync . ' >/dev/null 2>&1 </dev/null &');
		$request->addResult('refresh_started', 1);
	}

	my $file = File::Spec->catfile(_cacheDir(), 'trm_listen_later.json');
	my $hasBridge = (-f $file || -x $bridgeSync) ? 1 : 0;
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

	my $llAvail = ($hasBridge || $data->{paired} || $data->{awaiting_enable} || scalar(@{$data->{items} || []})) ? 1 : 0;
	$request->addResult('available',       $llAvail);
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
