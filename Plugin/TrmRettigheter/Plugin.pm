package Plugins::TrmRettigheter::Plugin;

# English overview: TRM Permissions (Plugins::TrmRettigheter::Plugin)
# Role: Server-enforced household rules per player MAC (day/night volume caps, allowed hours,
#       menu lock flag, favorite locks, and vetted alarm-audio isolation + ring volume floor).
# Endpoints: Hooks favorites/mixer/power requests and Slim::Utils::Alarm::getPlaylists.
# Architecture: Enforced in LMS core so rules hold across Touch, Web UI, and mobile apps.

# TRM Rettigheter: låste rettigheter per spiller, satt av administrator i Lyrion.
# Håndheves på serveren, så de gjelder uansett om Touch-en, Orange Squeeze eller nettleseren styrer:
#  - maks volum dag og natt
#  - tidsvindu (utenfor vinduet stoppes avspillingen; en gruppert spiller tas ut av gruppen)
#  - vekkerklokka virker alltid, med maks volum 65
#  - sperre for nye favoritter (favorites add/addlevel og jivefavorites add avvises)
#  - begrensede vekkerlyder: bare vekkerklokkelydene og opptil 5 godkjente kilder, maks 30 min
# Menylås, skjult Innstillinger og hvilke apper som vises leses av Touch-en med «trm rights».
# Ukjente spillere får et nøytralt oppsett (ingen grenser, ingen låser).

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use Encode ();
use JSON::XS::VersionOneAndTwo;
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Web::HTTP;
use Slim::Utils::Timers;
use Slim::Utils::Alarm;
use Slim::Utils::Favorites;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmrettigheter',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMRETTIGHETER',
});

my $prefs = preferences('plugin.trmrettigheter');

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

use constant ALARM_MAX => 65;
use constant TICK      => 30;
use constant ALARM_MAX_SEK  => 1800;
use constant ALARM_MAKS_ANT => 5;
# Vekkerklokkelydene på Pi-en er alltid tillatt når vekkerlydene er begrenset
use constant ALARM_MAPPE   => 'file:///mnt/mmcblk0p2/Vekkerklokkelyder/';
use constant ALARM_STANDARD => 'file:///mnt/mmcblk0p2/Vekkerklokkelyder/01%20Klassisk%20ringeklokke.mp3';
use constant ALARM_RESERVE => 'loop://html/slim-backup-alarm.mp3';   # Lyrions egen reservelyd

# Nøytralt oppsett: ingen grenser og ingen låser
sub neutral {
	return {
		max_vol_day   => 100,
		max_vol_night => 100,
		night_from    => '23:00',
		night_to      => '06:30',
		window_on     => 0,
		window_from   => '07:00',
		window_to     => '20:00',
		lock_menu     => 0,
		hide_settings => 0,
		block_favs    => 0,
		app_nrkradio    => 1,
		app_storytel    => 1,
		app_pocketcasts => 1,
		alarm_restrict  => 0,
		alarm_allowed   => [],   # opptil 5 × { url, title }
	};
}

my @FIELDS = keys %{ neutral() };

sub _alarmMappe {
	my $dir = $prefs->get('alarm_dir');
	return (defined($dir) && length($dir)) ? $dir : ALARM_MAPPE;
}

# Sjekker om spilleren har minst én aktiv begrensning sammenlignet med neutral()
sub hasRestrictions {
	my ($r) = @_;
	return 0 unless ref($r) eq 'HASH';
	return 1 if ($r->{max_vol_day}   // 100) < 100;
	return 1 if ($r->{max_vol_night} // 100) < 100;
	return 1 if $r->{window_on} || $r->{lock_menu} || $r->{hide_settings} || $r->{block_favs} || $r->{alarm_restrict};
	return 1 if exists($r->{app_nrkradio})    && !$r->{app_nrkradio};
	return 1 if exists($r->{app_storytel})    && !$r->{app_storytel};
	return 1 if exists($r->{app_pocketcasts}) && !$r->{app_pocketcasts};
	return 0;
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

# Spillere der vekkerklokka ringer akkurat nå (mac => 1)
my %alarming;

sub getDisplayName { 'PLUGIN_TRMRETTIGHETER' }

sub initPlugin {
	my $class = shift;
	$prefs->init({ rights => {} });

	if (main::WEBUI) {
		require Plugins::TrmRettigheter::Settings;
		Plugins::TrmRettigheter::Settings->new;
	}

	Slim::Control::Request::addDispatch(['trm', 'rights'],      [1, 1, 0, \&rightsQuery]);
	# «trm rights ?» havner i en egen spørreplass i Lyrions tabell; uten denne ga den ikke svar
	Slim::Control::Request::addDispatch(['trm', 'rights', '?'], [1, 1, 0, \&rightsQuery]);
	Slim::Control::Request::addDispatch(['trm', 'rights_all'],  [0, 1, 0, \&rightsAllQuery]);
	Slim::Control::Request::addDispatch(['trm', 'rights_save'], [0, 0, 1, \&rightsSaveCmd]);
	Slim::Control::Request::addDispatch(['trm', 'rights_copy'], [0, 0, 1, \&rightsCopyCmd]);

	Slim::Control::Request::subscribe(\&_onVolume, [['mixer'], ['volume']]);
	Slim::Control::Request::subscribe(\&_onPlay,   [['playlist'], ['newsong']]);
	Slim::Control::Request::subscribe(\&_onAlarm,  [['alarm'], ['sound', 'end', 'snooze', 'snooze_end']]);
	# «alarm add/update» har underkommandoen som parameter (_cmd), så forespørselen heter bare «alarm»
	Slim::Control::Request::subscribe(\&_onAlarmEndret, [['alarm']]);

	Slim::Utils::Timers::setTimer(undef, time() + TICK, \&_tick);

	$class->SUPER::initPlugin(@_);
}

# Favorittsperre: pakk inn kommandoene som legger til favoritter. Gjøres etter at alle
# plugins er startet, så Favorites-pluginens egne kommandoer finnes. Originalen kalles
# når sperren ikke gjelder.
my %origFav;
my $origGetPlaylists;

sub postinitPlugin {
	$origFav{add}      = Slim::Control::Request::addDispatch(['favorites', 'add'],      [0, 0, 1, \&_favAdd]);
	$origFav{addlevel} = Slim::Control::Request::addDispatch(['favorites', 'addlevel'], [0, 0, 1, \&_favAdd]);
	$origFav{delete}   = Slim::Control::Request::addDispatch(['favorites', 'delete'],   [0, 0, 1, \&_favAdd]);
	$origFav{jive}     = Slim::Control::Request::addDispatch(['jivefavorites', '_cmd'], [1, 0, 1, \&_jiveFav]);

	# Lydvalget for alarmen: Lyrion bygger lista i Slim::Utils::Alarm->getPlaylists, som brukes av
	# «alarm playlists» (Touch, Orange Squeeze) og nettleserens alarmside. Filtreres for begrensede spillere.
	if (!$origGetPlaylists && defined &Slim::Utils::Alarm::getPlaylists) {
		$origGetPlaylists = \&Slim::Utils::Alarm::getPlaylists;
		no warnings 'redefine';
		*Slim::Utils::Alarm::getPlaylists = \&_alarmPlaylists;
	}
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onVolume);
	Slim::Control::Request::unsubscribe(\&_onPlay);
	Slim::Control::Request::unsubscribe(\&_onAlarm);
	Slim::Control::Request::unsubscribe(\&_onAlarmEndret);
	Slim::Utils::Timers::killTimers(undef, \&_tick);
	if ($origGetPlaylists) {
		no warnings 'redefine';
		*Slim::Utils::Alarm::getPlaylists = $origGetPlaylists;
		$origGetPlaylists = undef;
	}
	Slim::Control::Request::addDispatch(['favorites', 'add'],      [0, 0, 1, $origFav{add}])      if $origFav{add};
	Slim::Control::Request::addDispatch(['favorites', 'addlevel'], [0, 0, 1, $origFav{addlevel}]) if $origFav{addlevel};
	Slim::Control::Request::addDispatch(['favorites', 'delete'],   [0, 0, 1, $origFav{delete}])   if $origFav{delete};
	Slim::Control::Request::addDispatch(['jivefavorites', '_cmd'], [1, 0, 1, $origFav{jive}])     if $origFav{jive};
}

# ---------- favorittsperre ----------

sub _favBlocked {
	my ($client) = @_;
	return 0 unless $client;
	return get($client->id)->{block_favs} ? 1 : 0;
}

sub _favAdd {
	my $request = shift;
	my $client  = $request->client;
	my $which   = $request->getRequest(1) || 'add';
	if (_favBlocked($client)) {
		my $msg = _tr($client, 'PLUGIN_TRMRETTIGHETER_FAV_BLOCKED');
		$log->warn('TRM: ' . $client->name . ": favorites $which avvist (sperret)");
		$request->addResult('error', $msg);
		$request->addResult('count', 0);
		eval { $client->showBriefly({ line => [$msg], jive => { type => 'popupplay', text => [$msg] } }) };
		return $request->setStatusDone();
	}
	my $favKey = $which eq 'addlevel' ? 'addlevel' : ($which eq 'delete' ? 'delete' : 'add');
	my $orig = $origFav{$favKey}
		or return $request->setStatusBadDispatch();
	return $orig->($request, @_);
}

sub _jiveFav {
	my $request = shift;
	my $client  = $request->client;
	my $cmd     = $request->getParam('_cmd') || '';
	if (($cmd eq 'add' || $cmd eq 'delete') && _favBlocked($client)) {
		$log->warn('TRM: ' . $client->name . ': jivefavorites ' . $cmd . ' avvist (sperret)');
		$request->addResult('offset', 0);
		$request->addResult('count', 1);
		$request->addResult('item_loop', [{ text => _tr($client, 'PLUGIN_TRMRETTIGHETER_FAV_BLOCKED'), style => 'itemNoAction', action => 'none' }]);
		return $request->setStatusDone();
	}
	my $orig = $origFav{jive} or return $request->setStatusBadDispatch();
	return $orig->($request, @_);
}

# ---------- oppsett ----------

sub _clean {
	my ($r) = @_;
	my $n = neutral();
	$r = {} unless ref($r) eq 'HASH';
	my %out;
	for my $k (@FIELDS) {
		my $v = defined $r->{$k} ? $r->{$k} : $n->{$k};
		if ($k =~ /^max_vol/) {
			$v = int($v || 0);
			$v = 0   if $v < 0;
			$v = 100 if $v > 100;
		} elsif ($k eq 'alarm_allowed') {
			my @l;
			for my $a (ref($v) eq 'ARRAY' ? @$v : ()) {
				next unless ref($a) eq 'HASH' && defined $a->{url} && !ref($a->{url}) && length $a->{url};
				push @l, { url => "$a->{url}", title => defined $a->{title} ? "$a->{title}" : "$a->{url}" };
				last if @l >= ALARM_MAKS_ANT;
			}
			$v = \@l;
		} elsif ($k =~ /_(from|to)$/) {
			$v = ($v =~ /^([01]?\d|2[0-3]):([0-5]\d)$/) ? sprintf('%02d:%02d', $1, $2) : $n->{$k};
		} else {
			$v = $v ? 1 : 0;
		}
		$out{$k} = $v;
	}
	return \%out;
}

sub get {
	my ($mac) = @_;
	my $all = $prefs->get('rights') || {};
	return _clean($all->{ lc($mac || '') });
}

sub _set {
	my ($mac, $r) = @_;
	$mac = lc($mac || '') or return;
	my $all = { %{ $prefs->get('rights') || {} } };
	$all->{$mac} = _clean($r);
	$prefs->set('rights', $all);
}

# ---------- tid ----------

sub _mins {
	my ($hhmm) = @_;
	my ($h, $m) = split /:/, $hhmm;
	return $h * 60 + $m;
}

# Er klokka nå innenfor [from, to)? Tåler vinduer over midnatt.
sub _inside {
	my ($from, $to, $now) = @_;
	my ($f, $t) = (_mins($from), _mins($to));
	return 1 if $f == $t;
	return $f < $t ? ($now >= $f && $now < $t) : ($now >= $f || $now < $t);
}

sub _now {
	my @t = localtime();
	return $t[2] * 60 + $t[1];
}

sub isNight {
	my ($r) = @_;
	return _inside($r->{night_from}, $r->{night_to}, _now());
}

sub insideWindow {
	my ($r) = @_;
	return 1 unless $r->{window_on};
	return _inside($r->{window_from}, $r->{window_to}, _now());
}

sub _alarmActive {
	my ($client) = @_;
	return 1 if $alarming{ lc($client->id) };
	# En slumrende alarm er fortsatt «gjeldende» i Lyrion, men skal ikke oppheve tidsvindu og nattvolum
	my $a = eval { Slim::Utils::Alarm->getCurrentAlarm($client) };
	return ($a && !eval { $a->snoozeActive }) ? 1 : 0;
}

sub capFor {
	my ($client) = @_;
	my $r = get($client->id);
	if (_alarmActive($client)) {
		return hasRestrictions($r) ? ALARM_MAX : 100;
	}
	return isNight($r) ? $r->{max_vol_night} : $r->{max_vol_day};
}

# ---------- håndheving ----------

sub _clamp {
	my ($client) = @_;
	return unless $client;
	my $cap = capFor($client);
	my $vol = $client->volume;
	return unless defined $vol;
	if (abs($vol) > $cap) {
		$log->info(sprintf('TRM: %s volum %d > %d, settes ned', $client->name, $vol, $cap));
		$client->execute(['mixer', 'volume', $vol < 0 ? -$cap : $cap]);
	}
}

sub _onVolume {
	my $request = shift;
	_clamp($request->client);
}

sub _stopOutsideWindow {
	my ($client) = @_;
	return unless $client && $client->isPlaying;
	return if _alarmActive($client);
	return if insideWindow(get($client->id));
	$log->warn('TRM: ' . $client->name . ' er utenfor tidsvinduet, avspillingen stoppes');
	if ($client->isSynced) {
		$client->execute(['sync', '-']);    # resten av gruppen spiller videre
	}
	$client->execute(['stop']);
}

sub _onPlay {
	my $request = shift;
	my $client  = $request->client or return;
	_stopOutsideWindow($client);
	_clamp($client);
}

sub _onAlarm {
	my $request = shift;
	my $client  = $request->client or return;
	my $what    = $request->getRequest(1) || '';
	if ($what eq 'sound') {
		# Varselet sendes før alarmen spiller, så en ikke godkjent kilde rekkes å byttes ut her
		_sjekkAlarmer($client);
		_startAlarmMaks($client);
	}
	if ($what eq 'sound' || $what eq 'snooze_end') {
		$alarming{ lc($client->id) } = 1;
	} elsif ($what eq 'snooze') {
		delete $alarming{ lc($client->id) };          # settes igjen ved snooze_end
	} elsif ($what eq 'end') {
		delete $alarming{ lc($client->id) };
		Slim::Utils::Timers::killTimers($client, \&_alarmMaks);
		_stopOutsideWindow($client);
	}
	_clamp($client);
}

sub _tick {
	# Lyrion registrerer «jivefavorites» etter at pluginene er startet; pakk den inn når det har skjedd
	my $prev = Slim::Control::Request::addDispatch(['jivefavorites', '_cmd'], [1, 0, 1, \&_jiveFav]);
	$origFav{jive} = $prev if $prev && $prev != \&_jiveFav;
	for my $client (Slim::Player::Client::clients()) {
		eval { _stopOutsideWindow($client); _clamp($client); _sjekkAlarmer($client); 1 } or $log->error("TRM: $@");
	}
	Slim::Utils::Timers::setTimer(undef, time() + TICK, \&_tick);
}

# ---------- begrensede vekkerlyder ----------

sub _alarmBegrenset {
	my ($client) = @_;
	return $client && get($client->id)->{alarm_restrict} ? 1 : 0;
}

sub _alarmTillatt {
	my ($r, $url) = @_;
	return 0 unless defined $url && length $url;           # «gjeldende spilleliste» er ikke tillatt
	my $am = _alarmMappe();
	return 1 if index($url, $am) == 0 || $url eq ALARM_RESERVE;
	return scalar grep { $_->{url} eq $url } @{ $r->{alarm_allowed} || [] };
}

# Vekkerklokkelydene i favorittene (mappen «Vekkerklokkelyder»), i favorittrekkefølge
sub _vekkerlyder {
	my ($client) = @_;
	my @l;
	eval {
		my $f = Slim::Utils::Favorites->new($client);
		@l = map { +{ title => $_->{title}, url => $_->{url} } }
		     grep { defined $_->{url} && index($_->{url}, _alarmMappe()) == 0 } @{ $f->all || [] };
		1;
	};
	return \@l;
}

# Standard vekkerlyd: den lokale fila når den finnes på disken, ellers Lyrions egen reservelyd
sub _reserveLyd {
	my ($client) = @_;
	my $fil = eval { Slim::Utils::Misc::pathFromFileURL(ALARM_STANDARD) };
	return (ALARM_STANDARD, _tr($client, 'PLUGIN_TRMRETTIGHETER_ALARM_CLASSIC_BELL')) if $fil && -f $fil;
	return (ALARM_RESERVE, _tr($client, 'PLUGIN_TRMRETTIGHETER_ALARM_BACKUP_SOUND'));
}

sub _standardLyd {
	my ($client) = @_;
	my $l = _vekkerlyder($client);
	return @$l ? ($l->[0]{url}, $l->[0]{title}) : _reserveLyd($client);
}

# Bytt kilden på alarmer som ikke er godkjent til standard vekkerlyd (bare begrensede spillere)
sub _sjekkAlarmer {
	my ($client) = @_;
	return unless $client;
	# Alle spillere: alarmvolumet lagres aldri over 65, så alarmen starter på 65 og ikke høyere
	# (vekkerklokka har uansett maks 65; uten dette ble volumet først satt høyt og så klemt ned)
	# Lyrion bruker standard alarmvolum for de fleste alarmer; er det over 65, får alarmen eget volum 65
	my $r = get($client->id);
	return unless hasRestrictions($r);
	my $srvPrefs = preferences('server');
	my $cDef = $srvPrefs->client($client)->get('alarmDefaultVolume');
	if (defined $cDef && $cDef > ALARM_MAX) {
		$srvPrefs->client($client)->set('alarmDefaultVolume', ALARM_MAX);
	}
	my $effDef = $srvPrefs->client($client)->get('alarmDefaultVolume') // $srvPrefs->get('alarmDefaultVolume') // 50;
	for my $alarm (Slim::Utils::Alarm->getAlarms($client)) {
		my $v = $alarm->volume // $effDef;
		next unless defined $v && $v > ALARM_MAX;
		$log->warn(sprintf('TRM: %s alarm %s: volum %d satt ned til %d', $client->name, $alarm->id, $v, ALARM_MAX));
		$alarm->volume(ALARM_MAX);
		$alarm->save(0);
	}
	return unless _alarmBegrenset($client);
	for my $alarm (Slim::Utils::Alarm->getAlarms($client)) {
		next if _alarmTillatt($r, $alarm->playlist);
		my ($url, $tittel) = _standardLyd($client);
		$log->warn(sprintf('TRM: %s alarm %s: kilden %s er ikke godkjent, bruker %s',
			$client->name, $alarm->id, (defined $alarm->playlist ? $alarm->playlist : 'gjeldende spilleliste'), $url));
		$alarm->playlist($url);
		$alarm->title($tittel);
		$alarm->save(0);
	}
}

sub _onAlarmEndret {
	my $request = shift;
	my $client  = $request->client or return;
	my $cmd     = $request->getParam('_cmd') || '';
	return unless $cmd eq 'add' || $cmd eq 'update';
	_sjekkAlarmer($client);
}

# En alarm på en begrenset spiller spiller i høyst 30 minutter
sub _startAlarmMaks {
	my ($client) = @_;
	Slim::Utils::Timers::killTimers($client, \&_alarmMaks);
	return unless _alarmBegrenset($client);
	Slim::Utils::Timers::setTimer($client, time() + ALARM_MAX_SEK, \&_alarmMaks);
}

sub _alarmMaks {
	my ($client) = @_;
	my $alarm = eval { Slim::Utils::Alarm->getCurrentAlarm($client) } or return;
	$log->warn('TRM: ' . $client->name . ': alarmen har spilt i 30 minutter, stoppes');
	# Lyrions egen tidsavbrudd-rutine: pauser og avslutter alarmen. TrmVekker ser den som
	# «ingen trykket» og starter ikke musikken fra før igjen.
	if ($alarm->can('_timeout')) {
		$alarm->_timeout;
	} else {
		$client->execute(['pause', 1]);
		$alarm->stop;
	}
	delete $alarming{ lc($client->id) };
}

# Lydvalget for alarmen. Uendret for spillere uten begrensning.
sub _alarmPlaylists {
	my ($class, $client) = @_;
	return $origGetPlaylists->(@_) unless _alarmBegrenset($client);
	my $r = get($client->id);
	my @typer = ({ type => _tr($client, 'PLUGIN_TRMRETTIGHETER_ALARM_SOUNDS'), items => _vekkerlyder($client) });
	if (!@{ $typer[0]{items} }) {
		my ($url, $tittel) = _reserveLyd($client);
		$typer[0]{items} = [ { title => $tittel, url => $url } ];
	}
	if (@{ $r->{alarm_allowed} || [] }) {
		push @typer, { type => _tr($client, 'PLUGIN_TRMRETTIGHETER_ALARM_APPROVED_BY_ADMIN'),
		               items => [ map { +{ title => $_->{title}, url => $_->{url} } } @{ $r->{alarm_allowed} } ] };
	}
	return \@typer;
}

# Alle alarmkilder Lyrion tilbyr (for innstillingssiden), uten filtrering
sub alarmChoices {
	my ($client) = @_;
	my @c;
	my $pl = eval { ($origGetPlaylists || \&Slim::Utils::Alarm::getPlaylists)->('Slim::Utils::Alarm', $client) } || [];
	my %sett;
	for my $t (@$pl) {
		for my $i (@{ $t->{items} || [] }) {
			next unless defined $i->{url} && length $i->{url} && !$sett{ $i->{url} }++;
			push @c, { url => $i->{url}, title => $i->{title}, label => "$t->{type}: $i->{title}" };
		}
	}
	return \@c;
}

# ---------- kommandoer ----------

sub _serverId {
	return preferences('server')->get('server_uuid') || '';
}

sub rightsQuery {
	my $request = shift;
	my $client  = $request->client or do { $request->setStatusBadDispatch(); return };
	my $r = get($client->id);
	$request->addResult($_, $r->{$_}) for sort keys %$r;
	$request->addResult('cap',       capFor($client));
	$request->addResult('night',     isNight($r) ? 1 : 0);
	$request->addResult('inside',    insideWindow($r) ? 1 : 0);
	$request->addResult('alarm_max', hasRestrictions($r) ? ALARM_MAX : 100);
	$request->addResult('server_id', _serverId());
	$request->setStatusDone();
}

sub rightsAllQuery {
	my $request = shift;
	my @players;
	for my $c (sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients()) {
		push @players, { mac => lc($c->id), name => $c->name, model => $c->model, rights => get($c->id) };
	}
	$request->addResult('players',   \@players);
	$request->addResult('neutral',   neutral());
	$request->addResult('server_id', _serverId());
	$request->setStatusDone();
}

sub _authorizeRpcMutation {
	my ($request) = @_;
	my $src = $request->source // '';
	return (1, undef) if !length($src) && !defined($request->connectionID);
	my $peer = _extractRpcPeerIp($request);
	if (!_isLanPeer($peer)) {
		$log->warn("TRM Rettigheter: avviste ekstern/tunnel endring fra '$peer'");
		return (0, _tr($request->client, 'PLUGIN_TRMRETTIGHETER_ERR_SSH_TUNNEL_RPC'));
	}
	if (kreverAdminPin()) {
		my ($ok, $err) = verifiserAdminPin($peer, $request->getParam('pin'));
		return (0, $err) unless $ok;
	}
	return (1, undef);
}

sub rightsSaveCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeRpcMutation($request);
	if (!$authOk) {
		$request->addResult('error', $authErr);
		return $request->setStatusDone();
	}
	my $mac = lc($request->getParam('mac') || '');
	my $raw = $request->getParam('json') || '';
	my $r   = eval { from_json($raw) };
	# from_json venter UTF-8-bytes, men JSON-RPC har allerede gjort teksten om til tegn: æøå i en
	# vekkerlyd-tittel ga «Mangler mac eller gyldig json». Prøv da på nytt med teksten som UTF-8 (1.2.3).
	$r = eval { from_json(Encode::encode('UTF-8', $raw)) } unless ref($r) eq 'HASH';
	unless ($mac && ref($r) eq 'HASH') {
		$request->addResult('error', _tr($request->client, 'PLUGIN_TRMRETTIGHETER_ERR_MISSING_MAC_JSON'));
		return $request->setStatusDone();
	}
	_set($mac, $r);
	_clamp(Slim::Player::Client::getClient($mac));
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

# Kopier rettigheter og flisbrett fra én spiller til en annen
sub copySetup {
	my ($from, $to) = (lc($_[0] || ''), lc($_[1] || ''));
	return string('PLUGIN_TRMRETTIGHETER_ERR_SAME_PLAYER') unless $from && $to && $from ne $to;
	_set($to, get($from));

	my $st = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'admin_state', '?']);
	if ($st && $st->getResult('_can')) {
		my $state  = Slim::Control::Request::executeRequest(undef, ['trm', 'admin_state']);
		my $boards = $state ? ($state->getResult('boards') || {}) : {};
		if (ref($boards->{$from}) eq 'HASH') {
			# Pocket Casts er personlig og kopieres aldri; Storytel følger med. Har målspilleren
			# allerede egne kontoer, beholdes de (som på layoutsiden)
			my $mal   = ref($boards->{$to}) eq 'HASH' ? $boards->{$to} : {};
			my $board = { %{ $boards->{$from} }, pocket_acc => ($mal->{pocket_acc} || '') };
			$board->{storytel_acc} = $mal->{storytel_acc} if $mal->{storytel_acc};
			Slim::Control::Request::executeRequest(undef,
				['trm', 'admin_save_board', "mac:$to", 'json:' . to_json($board)]);
		}
	}
	_clamp(Slim::Player::Client::getClient($to));
	return '';
}

sub rightsCopyCmd {
	my $request = shift;
	my ($authOk, $authErr) = _authorizeRpcMutation($request);
	if (!$authOk) {
		$request->addResult('error', $authErr);
		return $request->setStatusDone();
	}
	my $err = copySetup($request->getParam('from'), $request->getParam('to'));
	$request->addResult($err ? ('error', $err) : ('ok', 1));
	$request->setStatusDone();
}

1;
