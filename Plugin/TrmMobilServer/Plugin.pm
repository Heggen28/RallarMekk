package Plugins::TrmMobilServer::Plugin;

# English overview: TRM Mobile Server (Plugins::TrmMobilServer::Plugin)
# Role: Zero-VPN per-device SSH provisioning (trmmob<N> in group trmtunnel), pure-JS ISO 18004
#       QR pairing generator, LAN-only HTTP onboarding gate, and instant Uid-based revocation.
# Endpoints: POST /plugins/TrmMobilServer/register (loopback rejected); [trm hjem_registrer].
# Architecture: Completely isolated from TrmHjemmeforbindelse (touchtunnel).

# TRM Mobilserver (1.0.0):
#  - Helt uavhengig av TrmHjemmeforbindelse (Touch / touchtunnel forblir urørt).
#  - QR-paring med engangstoken («trm hjem_registrer»), låst rotskript,
#    per-bruker trmmob<N> i trm_keys/, portmodus (9000 / 3483+9000) og Proxied-streaming.

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use HTTP::Status qw(RC_OK RC_FORBIDDEN RC_METHOD_NOT_ALLOWED);
use JSON::XS::VersionOneAndTwo;
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Web::HTTP;
use Slim::Web::Pages;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmmobilserver',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMMOBILSERVER',
});

my $prefs = preferences('plugin.trmmobilserver');

use constant NOKLER_DIR          => '/usr/local/etc/ssh/tunnel/trm_keys';
use constant ROTSKRIPT           => '/usr/local/sbin/trm-tunnel-nokkel.sh';
use constant SERVER_KEY_FILE     => '/usr/local/etc/ssh/tunnel/ssh_host_ed25519_key.pub';
use constant SERVER_KEY_FALLBACK => '/usr/local/etc/ssh/ssh_host_ed25519_key.pub';
use constant TOKEN_TTL           => 300;
use constant MAX_TOKEN_FAILS     => 3;
use constant MAX_IP_REG_FAILS    => 5;
use constant MAX_IP_PIN_FAILS    => 5;
use constant MAX_GLOBAL_PIN_FAILS => 10;
use constant PBKDF2_ITERS        => 60000;
use constant IP_BLOCK_TTL        => 300;

my %pairTokens;   # token => { expires => epoch, fails => int, mode => '9000'|'3483+9000', used => 0|1 }
my %regFailsByIp; # ip => { count => int, until => epoch }
my %pinFailsByIp; # ip => { count => int, until => epoch }
my $globalPinFails = 0;
my $globalPinBlockUntil = 0;
my $csrfToken = '';

sub getDisplayName { 'PLUGIN_TRMMOBILSERVER' }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub _defaultLanHost {
	my $addr = eval { Slim::Utils::Network::serverAddr() };
	return _trim($addr);
}

sub initPlugin {
	my $class = shift;
	$prefs->init({
		devices        => {},
		lan_host       => '',
		lan_http_port  => 9000,
		lan_slim_port  => 3483,
		lan_ssh_port   => 2222,
		ute            => [],
		server_key     => '',
		proxied_macs   => {},
		admin_pin_salt => '',
		admin_pin_hash => '',
	});

	if (main::WEBUI) {
		require Plugins::TrmMobilServer::Settings;
		Plugins::TrmMobilServer::Settings->new;
	}

	# trm hjem_registrer token:<t> pubkey:<k> mac:<m> [name:<n>] [mode:<9000|3483+9000>]
	Slim::Control::Request::addDispatch(['trm', 'hjem_registrer'], [0, 0, 1, \&hjemRegistrerCmd]);

	if (main::WEBUI) {
		Slim::Web::Pages->addRawFunction(qr/^\/?plugins\/TrmMobilServer\/register$/, \&handleRegisterHttp);
	}

	# Sett mp3StreamingMethod = 1 (Proxied) automatisk når en mobil/PC kobler til som spiller
	Slim::Control::Request::subscribe(\&_onClientNew, [['client'], ['new']]);

	$class->SUPER::initPlugin(@_);
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onClientNew);
}

sub _onClientNew {
	my $request = shift;
	my $client  = $request->client or return;
	my $mac     = _mac($client->id) or return;
	my $proxied = $prefs->get('proxied_macs') || {};
	if (ref($proxied) eq 'HASH' && $proxied->{$mac}) {
		preferences('server')->client($client)->set('mp3StreamingMethod', 1);
		$log->info("TrmMobilServer: satte mp3StreamingMethod=1 (Proxied) for $mac");
	}
}

sub _mac { my $m = lc(shift // ''); return $m =~ /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/ ? $m : undef }

sub _virtMac {
	my $m = lc(shift // '');
	$m =~ s/^\s+|\s+$//g;
	return $m =~ /^02:[0-9a-f]{2}(:[0-9a-f]{2}){4}$/ ? $m : undef;
}

sub _validPubkey {
	my $k = shift // '';
	return 0 if $k =~ /[\r\n\0]/;
	return $k =~ /^ssh-ed25519 [A-Za-z0-9+\/=]{20,128}( [A-Za-z0-9._@-]{1,64})?$/ ? 1 : 0;
}

sub _validMode {
	my $m = shift // '';
	return ($m eq '9000' || $m eq '3483+9000') ? 1 : 0;
}

sub _validAccess {
	my $a = shift // '';
	return ($a eq 'free' || $a eq 'restricted') ? 1 : 0;
}

sub _cleanGroup {
	my $g = shift // '';
	$g =~ s/[\x00-\x1f\x7f]+//g;
	$g =~ s/^\s+|\s+$//g;
	$g =~ s/\s+/ /g;
	$g = substr($g, 0, 40) if length($g) > 40;
	return $g;
}

sub _trim {
	my $s = shift // '';
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _parseUte {
	my ($u) = @_;
	my @raw = ref($u) eq 'ARRAY' ? @$u : (defined $u ? split(/[\s,;]+/, $u) : ());
	return [ grep { defined $_ && length $_ && $_ !~ /[\r\n]/ } map { _trim($_) } @raw ];
}

# --- QR-engangstokens & Mobil/PC-håndtering ---

sub _ryddTokens {
	my $now = time();
	for my $t (keys %pairTokens) {
		my $info = $pairTokens{$t};
		if (!$info || $info->{used} || $now > $info->{expires} || ($info->{fails} // 0) >= MAX_TOKEN_FAILS) {
			delete $pairTokens{$t};
		}
	}
	for my $ip (keys %regFailsByIp) {
		delete $regFailsByIp{$ip} if $now >= ($regFailsByIp{$ip}{until} // 0);
	}
	for my $ip (keys %pinFailsByIp) {
		delete $pinFailsByIp{$ip} if $now >= ($pinFailsByIp{$ip}{until} // 0);
	}
}

my $rngCounter = 0;
my %hostIpCache;
my @kernelRoutesCache;
my $kernelRoutesAt = 0;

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
	require Time::HiRes;
	$rngCounter++;
	my $tick = eval { require Win32; Win32::GetTickCount() } // 0;
	my $seed = join(':', Time::HiRes::time(), $$, $rngCounter, $tick, rand(), rand(), \$csrfToken);
	return substr(Digest::SHA::hmac_sha256_hex($seed, "TRM-MS-$^O-$$"), 0, 32);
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

sub lyrionHarPassord {
	return preferences('server')->get('authorize') ? 1 : 0;
}

sub _pbkdf2Hex {
	my ($password, $salt, $iters) = @_;
	$iters ||= PBKDF2_ITERS;
	my $passUtf8 = $password // '';
	utf8::encode($passUtf8) if utf8::is_utf8($passUtf8);
	my $saltUtf8 = $salt // '';
	utf8::encode($saltUtf8) if utf8::is_utf8($saltUtf8);

	my $u = hmac_sha256($saltUtf8 . pack('N', 1), $passUtf8);
	my $acc = $u;
	for (my $i = 2; $i <= $iters; $i++) {
		$u = hmac_sha256($u, $passUtf8);
		$acc ^= $u;
	}
	return unpack('H*', $acc);
}

sub harAdminPin {
	my $salt = _trim($prefs->get('admin_pin_salt'));
	my $hash = _trim($prefs->get('admin_pin_hash'));
	return 0 unless length($salt) >= 16;
	return 1 if $hash =~ /^pbkdf2v1:[1-9][0-9]*:[0-9a-f]{64}$/;
	return ($hash =~ /^[0-9a-f]{64}$/) ? 1 : 0;
}

sub kreverAdminPin {
	return harAdminPin() ? 1 : 0;
}

sub verifiserAdminPin {
	my ($peer, $pin) = @_;
	_ryddTokens();
	my $now = time();
	$peer = length(_trim($peer)) ? _trim($peer) : 'unknown';
	if ($globalPinFails >= MAX_GLOBAL_PIN_FAILS && $now < $globalPinBlockUntil) {
		return (0, _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_PIN_GLOBAL_LIMIT'));
	}
	if ($pinFailsByIp{$peer} && ($pinFailsByIp{$peer}{count} // 0) >= MAX_IP_PIN_FAILS && $now < ($pinFailsByIp{$peer}{until} // 0)) {
		return (0, _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_PIN_IP_LIMIT'));
	}
	if (!harAdminPin()) {
		return (1, undef);
	}
	my $salt = _trim($prefs->get('admin_pin_salt'));
	my $expected = _trim($prefs->get('admin_pin_hash'));
	my $ok = 0;
	if ($expected =~ /^pbkdf2v1:([1-9][0-9]*):([0-9a-f]{64})$/) {
		my ($iters, $hexExpected) = (int($1), $2);
		my $cand = _pbkdf2Hex($pin // '', $salt, $iters);
		$ok = _constTimeEq($cand, $hexExpected);
	} else {
		my $cand = sha256_hex("$salt:" . ($pin // ''));
		$ok = _constTimeEq($cand, $expected);
	}
	if ($ok) {
		delete $pinFailsByIp{$peer};
		$globalPinFails = 0;
		$globalPinBlockUntil = 0;
		return (1, undef);
	}
	my $prev = $pinFailsByIp{$peer}{count} // 0;
	$pinFailsByIp{$peer} = { count => $prev + 1, until => $now + IP_BLOCK_TTL };
	$globalPinFails++;
	$globalPinBlockUntil = $now + IP_BLOCK_TTL if $globalPinFails >= MAX_GLOBAL_PIN_FAILS;
	$log->warn("TrmMobilServer: feil Admin-PIN fra $peer");
	return (0, _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_PIN_WRONG'));
}

sub settAdminPin {
	my ($peer, $nyPin, $gjentaPin, $gammelPin) = @_;
	if (harAdminPin()) {
		my ($ok, $err) = verifiserAdminPin($peer, $gammelPin);
		return $err unless $ok;
	}
	$nyPin = _trim($nyPin);
	$gjentaPin = _trim($gjentaPin);
	return _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_PIN_LENGTH') if length($nyPin) < 8 || length($nyPin) > 64;
	return _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_PIN_MISMATCH') unless $nyPin eq $gjentaPin;
	my $salt = _randHex16();
	my $iters = PBKDF2_ITERS;
	my $hash = "pbkdf2v1:$iters:" . _pbkdf2Hex($nyPin, $salt, $iters);
	$prefs->set('admin_pin_salt', $salt);
	$prefs->set('admin_pin_hash', $hash);
	delete $pinFailsByIp{$peer} if defined $peer;
	$globalPinFails = 0;
	$globalPinBlockUntil = 0;
	$log->warn("TrmMobilServer: Admin-PIN oppdatert fra " . ($peer // 'ukjent'));
	return undef;
}

sub fjernAdminPin {
	my ($peer, $gammelPin) = @_;
	return undef unless harAdminPin();
	my ($ok, $err) = verifiserAdminPin($peer, $gammelPin);
	return $err unless $ok;
	$prefs->set('admin_pin_salt', '');
	$prefs->set('admin_pin_hash', '');
	delete $pinFailsByIp{$peer} if defined $peer;
	$globalPinFails = 0;
	$globalPinBlockUntil = 0;
	$log->warn("TrmMobilServer: Admin-PIN fjernet fra " . ($peer // 'ukjent'));
	return undef;
}

sub opprettQrToken {
	my ($mode, $access, $group) = @_;
	_ryddTokens();
	$mode   = _validMode($mode) ? $mode : '9000';
	$access = _validAccess($access) ? $access : 'free';
	$group  = _cleanGroup($group);
	my $token = _randHex16();
	my $expires = time() + TOKEN_TTL;
	$pairTokens{$token} = {
		expires => $expires,
		fails   => 0,
		mode    => $mode,
		access  => $access,
		group   => $group,
		used    => 0,
	};
	return wantarray ? ($token, $expires) : $token;
}

sub lesServerKey {
	for my $file (SERVER_KEY_FILE, SERVER_KEY_FALLBACK) {
		if (open(my $fh, '<', $file)) {
			my $line = <$fh>;
			close $fh;
			if (defined $line && $line =~ /^(ssh-ed25519\s+[A-Za-z0-9+\/=]+)/) {
				return $1;
			}
		}
	}
	my $prefKey = _trim($prefs->get('server_key'));
	if ($prefKey =~ /^(ssh-ed25519\s+[A-Za-z0-9+\/=]+)/) {
		return $1;
	}
	return $prefKey;
}

sub qrPayload {
	my ($token) = @_;
	my $uteClean = _parseUte($prefs->get('ute'));

	my $lanHost  = _trim($prefs->get('lan_host')) || _defaultLanHost();
	my $httpPort = int(0 + ($prefs->get('lan_http_port') || 9000));
	my $slimPort = int(0 + ($prefs->get('lan_slim_port') || 3483));
	my $sshPort  = int(0 + ($prefs->get('lan_ssh_port')  || 2222));

	return {
		v           => int(0 + 1),
		lanHost     => $lanHost,
		lanHttpPort => $httpPort,
		lanSlimPort => $slimPort,
		lanSshPort  => $sshPort,
		ute         => $uteClean,
		serverKey   => lesServerKey(),
		serverUuid  => (preferences('server')->get('server_uuid') || ''),
		token       => ($token // ''),
	};
}

sub qrJson {
	my ($token) = @_;
	my $json = eval { to_json(qrPayload($token)) } // '{}';
	utf8::decode($json) unless utf8::is_utf8($json);
	return $json;
}

sub hentQrPrefs {
	return {
		lan_host      => _trim($prefs->get('lan_host')) || _defaultLanHost(),
		lan_http_port => int(0 + ($prefs->get('lan_http_port') || 9000)),
		lan_slim_port => int(0 + ($prefs->get('lan_slim_port') || 3483)),
		lan_ssh_port  => int(0 + ($prefs->get('lan_ssh_port')  || 2222)),
		ute           => _parseUte($prefs->get('ute')),
		server_key    => _trim($prefs->get('server_key')),
		effective_key => lesServerKey(),
	};
}

sub lagreQrPrefs {
	my ($p) = @_;
	return unless ref($p) eq 'HASH';

	if (defined $p->{lan_host}) {
		my $h = _trim($p->{lan_host});
		$prefs->set('lan_host', $h) if length $h;
	}
	for my $pair (['lan_http_port', 9000], ['lan_slim_port', 3483], ['lan_ssh_port', 2222]) {
		my ($k, $def) = @$pair;
		if (defined $p->{$k} && $p->{$k} =~ /^\s*(\d+)\s*$/) {
			my $v = int(0 + $1);
			$prefs->set($k, ($v >= 1 && $v <= 65535) ? $v : $def);
		}
	}
	if (defined $p->{ute}) {
		$prefs->set('ute', _parseUte($p->{ute}));
	}
	if (defined $p->{server_key}) {
		my $sk = _trim($p->{server_key});
		if (!length($sk) || $sk =~ /^ssh-ed25519\s+[A-Za-z0-9+\/=]+/) {
			$prefs->set('server_key', $sk);
		}
	}
}

sub _regFail {
	my ($request, $msg) = @_;
	$request->addResult('ok', 0);
	$request->addResult('error', $msg);
	$request->setStatusDone();
}

sub _cleanPeerIp {
	my ($peer) = @_;
	$peer //= '';
	$peer =~ s/^\s+|\s+$//g;
	$peer =~ s/^::ffff://i;
	if ($peer =~ /^(\d+\.\d+\.\d+\.\d+):\d+$/) {
		$peer = $1;
	}
	return $peer;
}

sub _extractPeerIp {
	my ($request) = @_;
	return '' unless ($request->source // '') eq 'JSONRPC';
	my $conn = $request->connectionID;
	return '' unless defined $conn;

	my $peer;
	if (ref($conn)) {
		$peer = eval { $conn->peerhost };
	}
	if (!defined $peer || !length $peer) {
		$peer = $Slim::Web::HTTP::peeraddr{$conn};
	}
	return _cleanPeerIp($peer);
}

sub _extractHttpPeerIp {
	my ($httpClient) = @_;
	return '' unless defined $httpClient;

	my $peer;
	if (ref($httpClient)) {
		$peer = eval { $httpClient->peerhost };
	}
	if (!defined $peer || !length $peer) {
		$peer = $Slim::Web::HTTP::peeraddr{$httpClient};
	}
	return _cleanPeerIp($peer);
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

sub _isLoopbackIp {
	my ($ip) = @_;
	$ip = _cleanPeerIp($ip);
	return 0 unless length($ip);
	return 1 if $ip eq '127.0.0.1' || $ip eq '::1' || $ip =~ /^127\./;
	return 0;
}

sub _hasSshTunnelExposure {
	return 1 if -d '/usr/local/etc/ssh/tunnel' || -d '/etc/trm-ssh-tunnel' || -f '/usr/local/sbin/trm-tunnel-nokkel.sh';
	my $devs = $prefs->get('devices');
	return 1 if ref($devs) eq 'HASH' && scalar(keys %$devs) > 0;
	my $ute = $prefs->get('ute');
	return 1 if ref($ute) eq 'ARRAY' && scalar(@$ute) > 0;
	return 1 if !ref($ute) && defined($ute) && length(_trim($ute)) > 0;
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
	$peer = _cleanPeerIp($peer);
	return 0 unless length($peer);
	if (_isLoopbackIp($peer)) {
		return _hasSshTunnelExposure() ? 0 : 1;
	}
	return 0 if $peer eq '0.0.0.0';
	return 0 unless _isPrivateLanIpv4($peer);

	my $lanHost = _trim($prefs->get('lan_host')) || _defaultLanHost();
	my $lanIp = _resolveHostIpv4($lanHost) || _resolveHostIpv4(_defaultLanHost());
	my $kernelMatch = _peerMatchesLocalKernelSubnet($peer, $lanIp);
	return $kernelMatch if defined $kernelMatch;

	if (defined $lanIp && $lanIp =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})$/) {
		my $prefix = "$1.";
		return ($peer =~ /^\Q$prefix\E(\d{1,3})$/ && int($1) >= 1 && int($1) <= 254) ? 1 : 0;
	}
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
	my $lanHost = lc(_trim($prefs->get('lan_host')) || _defaultLanHost());
	return 1 if length($lanHost) && $h eq $lanHost;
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

sub _nextSshUser {
	my ($devices) = @_;
	my %used;
	for my $d (values %{ $devices || {} }) {
		next unless ref($d) eq 'HASH' && ($d->{sshUser} // '') =~ /^trmmob(\d+)$/;
		$used{int($1)} = 1;
	}
	my $n = 1;
	while ($used{$n} || -e (NOKLER_DIR . "/trmmob$n")) {
		$n++;
	}
	return "trmmob$n";
}

sub _doRegistrer {
	my ($peer, $token, $pubkey, $mac, $name, $reqMode) = @_;

	if (!_isLanPeer($peer)) {
		$log->warn("TrmMobilServer: avviste registrering fra ikke-LAN peer: '$peer'");
		return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_REG_LAN_ONLY') };
	}

	_ryddTokens();
	if ($regFailsByIp{$peer} && ($regFailsByIp{$peer}{count} // 0) >= MAX_IP_REG_FAILS && time() < ($regFailsByIp{$peer}{until} // 0)) {
		$log->warn("TrmMobilServer: midlertidig sperret registreringsforsøk fra $peer (rate-limit)");
		return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_REG_IP_LIMIT') };
	}

	$token   = _trim($token);
	$pubkey  = _trim($pubkey);
	$mac     = lc(_trim($mac));
	$name    = _trim($name);
	$reqMode = _trim($reqMode);

	if (!length($token) || !exists $pairTokens{$token} || $pairTokens{$token}{used} || time() > $pairTokens{$token}{expires}) {
		delete $pairTokens{$token} if length($token) && exists $pairTokens{$token};
		my $prev = $regFailsByIp{$peer}{count} // 0;
		$regFailsByIp{$peer} = { count => $prev + 1, until => time() + IP_BLOCK_TTL };
		return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_QR_TOKEN_INVALID') };
	}

	my $tok = $pairTokens{$token};

	# Valider pubkey og mac FØR engangstokenet konsumeres
	if (!_validPubkey($pubkey)) {
		$tok->{fails}++;
		delete $pairTokens{$token} if $tok->{fails} >= MAX_TOKEN_FAILS;
		return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_PUBKEY') };
	}
	if (!_virtMac($mac)) {
		$tok->{fails}++;
		delete $pairTokens{$token} if $tok->{fails} >= MAX_TOKEN_FAILS;
		return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_VMAC_FMT') };
	}

	my $devices = { %{ $prefs->get('devices') || {} } };
	if (ref($devices->{$mac}) eq 'HASH' && ($devices->{$mac}{sshUser} // '') =~ /^trmmob([1-9][0-9]*)$/) {
		my $existingStatus = mobilKeyStatus($devices->{$mac}{sshUser});
		if (($existingStatus->{status} // '') eq 'sperret') {
			$log->warn("TrmMobilServer: avviste ny paring av sperret enhet $devices->{$mac}{sshUser} ($mac)");
			return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_DEVICE_BLOCKED') };
		}
	}

	# Invalider engangstokenet umiddelbart før rotskriptet kalles
	$tok->{used} = 1;
	delete $pairTokens{$token};

	my $grantedMode = _validMode($tok->{mode}) ? $tok->{mode} : '9000';
	if ($reqMode eq '9000') {
		$grantedMode = '9000';
	}

	$name =~ s/[\r\n\t\0]+/ /g;
	$name = substr($name, 0, 64) if length($name) > 64;
	$name = _tr(undef, 'PLUGIN_TRMMOBILSERVER_DEFAULT_DEVICE_NAME') unless length($name);

	my $sshUser;
	if (ref($devices->{$mac}) eq 'HASH' && ($devices->{$mac}{sshUser} // '') =~ /^trmmob([1-9][0-9]*)$/) {
		$sshUser = $devices->{$mac}{sshUser};
	} else {
		$sshUser = _nextSshUser($devices);
	}

	my $rc = system('sudo', ROTSKRIPT, 'opprett', $sshUser, $grantedMode, $pubkey, $mac);
	if ($rc != 0) {
		$log->error("trm hjem_registrer: rotskript feilet ($rc) for $sshUser ($mac)");
		return { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_CREATE_USER') };
	}

	my $prevDev = ref($devices->{$mac}) eq 'HASH' ? $devices->{$mac} : undef;
	my $grantedAccess = _validAccess($tok->{access})
		? $tok->{access}
		: (($prevDev && _validAccess($prevDev->{access})) ? $prevDev->{access} : 'free');
	my $grantedGroup = length(_cleanGroup($tok->{group}))
		? _cleanGroup($tok->{group})
		: ($prevDev ? _cleanGroup($prevDev->{group}) : '');

	$devices->{$mac} = {
		sshUser      => $sshUser,
		mac          => $mac,
		name         => $name,
		mode         => $grantedMode,
		access       => $grantedAccess,
		group        => $grantedGroup,
		pubkey       => $pubkey,
		registeredAt => time(),
	};
	$prefs->set('devices', $devices);
	eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };

	my $proxied = { %{ $prefs->get('proxied_macs') || {} } };
	$proxied->{$mac} = 1;
	$prefs->set('proxied_macs', $proxied);

	if (my $client = Slim::Player::Client::getClient($mac)) {
		preferences('server')->client($client)->set('mp3StreamingMethod', 1);
	}
	delete $regFailsByIp{$peer};

	$log->warn("TrmMobilServer: registrerte $sshUser ($mac, modus=$grantedMode) fra $peer");
	return {
		ok          => 1,
		sshUser     => $sshUser,
		grantedMode => $grantedMode,
	};
}

sub _sendJsonHttp {
	my ($httpClient, $response, $code, $payload) = @_;
	my $bytes = to_json($payload);
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	$response->code($code || RC_OK);
	$response->content_type('application/json; charset=utf-8');
	$response->header('Cache-Control' => 'no-store');
	$response->header('Connection' => 'close');
	$response->content_length(length($bytes));
	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$bytes, 1, 0);
}

sub handleRegisterHttp {
	my ($httpClient, $response) = @_;
	my $req = $response->request;
	if (uc($req->method // '') ne 'POST') {
		return _sendJsonHttp($httpClient, $response, RC_METHOD_NOT_ALLOWED, {
			id     => 1,
			result => { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_POST_ONLY') },
		});
	}
	if (!_isValidLocalHostHeader($req)) {
		my $hostHdr = _trim(eval { $req->header('Host') } // '');
		$log->warn("TrmMobilServer: avviste register med ugyldig Host/Origin-header ('$hostHdr')");
		return _sendJsonHttp($httpClient, $response, RC_FORBIDDEN, {
			id     => 1,
			result => { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_HOST') },
		});
	}

	my $raw = $req->content // '';
	utf8::encode($raw) if utf8::is_utf8($raw);
	my $body = eval { from_json($raw) };
	if ($@ || ref($body) ne 'HASH') {
		return _sendJsonHttp($httpClient, $response, RC_OK, {
			id     => 1,
			result => { ok => 0, error => _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_JSON') },
		});
	}

	my $id = defined $body->{id} ? $body->{id} : 1;
	my ($token, $pubkey, $mac, $name, $reqMode) = ('', '', '', '', '');

	if (ref($body->{params}) eq 'ARRAY' && ref($body->{params}[1]) eq 'ARRAY') {
		for my $arg (@{ $body->{params}[1] }) {
			next unless defined $arg;
			if ($arg =~ /^token:(.*)$/s) {
				$token = $1;
			} elsif ($arg =~ /^pubkey:(.*)$/s) {
				$pubkey = $1;
			} elsif ($arg =~ /^mac:(.*)$/s) {
				$mac = $1;
			} elsif ($arg =~ /^name:(.*)$/s) {
				$name = $1;
			} elsif ($arg =~ /^mode:(.*)$/s) {
				$reqMode = $1;
			}
		}
	} else {
		$token   = $body->{token}  // '';
		$pubkey  = $body->{pubkey} // '';
		$mac     = $body->{mac}    // '';
		$name    = $body->{name}   // '';
		$reqMode = $body->{mode}   // '';
	}

	my $peer = _extractHttpPeerIp($httpClient);
	my $res  = _doRegistrer($peer, $token, $pubkey, $mac, $name, $reqMode);
	return _sendJsonHttp($httpClient, $response, RC_OK, {
		id     => $id,
		result => $res,
	});
}

sub hjemRegistrerCmd {
	my $request = shift;
	my $peer = _extractPeerIp($request);
	my $res = _doRegistrer(
		$peer,
		$request->getParam('token'),
		$request->getParam('pubkey'),
		$request->getParam('mac'),
		$request->getParam('name'),
		$request->getParam('mode'),
	);

	if (!$res->{ok}) {
		return _regFail($request, $res->{error});
	}

	$request->addResult('ok', 1);
	$request->addResult('sshUser', $res->{sshUser});
	$request->addResult('grantedMode', $res->{grantedMode});
	$request->setStatusDone();
}

sub mobilKeyStatus {
	my ($sshUser) = @_;
	return { status => 'mangler', mode => '' } unless ($sshUser // '') =~ /^trmmob([1-9][0-9]*)$/;
	my $file = NOKLER_DIR . "/$sshUser";
	open(my $fh, '<', $file) or return { status => 'mangler', mode => '' };
	my $line = <$fh>;
	close $fh;
	return { status => 'mangler', mode => '' } unless defined $line && length $line;
	my $sperret = ($line =~ /^#SPERRET /) ? 1 : 0;
	my $mode = ($line =~ /permitopen="127\.0\.0\.1:3483"/) ? '3483+9000' : '9000';
	return { status => ($sperret ? 'sperret' : 'aktiv'), mode => $mode };
}

sub mobilEnheter {
	my $devices = $prefs->get('devices') || {};
	my @out;
	for my $mac (keys %$devices) {
		my $d = $devices->{$mac};
		next unless ref($d) eq 'HASH';
		my $sshUser = $d->{sshUser} || '';
		my $ks = mobilKeyStatus($sshUser);
		(my $k = lc($mac)) =~ s/[^0-9a-f]//g;
		my $num = ($sshUser =~ /^trmmob(\d+)$/) ? int($1) : 999999;
		push @out, {
			key          => $k,
			mac          => lc($mac),
			name         => ($d->{name} || $sshUser || $mac),
			sshUser      => $sshUser,
			mode         => ($ks->{mode} || $d->{mode} || '9000'),
			access       => (($d->{access} // 'free') eq 'restricted' ? 'restricted' : 'free'),
			group        => _cleanGroup($d->{group}),
			status       => $ks->{status},
			registeredAt => ($d->{registeredAt} || 0),
			_num         => $num,
		};
	}
	@out = sort { $a->{_num} <=> $b->{_num} || $a->{mac} cmp $b->{mac} } @out;
	return \@out;
}

sub mobilEnhetForBruker {
	my ($sshUser) = @_;
	return undef unless defined($sshUser) && $sshUser =~ /^trmmob[1-9][0-9]*$/;
	my $devices = $prefs->get('devices') || {};
	for my $mac (keys %$devices) {
		my $d = $devices->{$mac};
		next unless ref($d) eq 'HASH';
		if (($d->{sshUser} // '') eq $sshUser) {
			return {
				%$d,
				mac    => lc($mac),
				access => (($d->{access} // 'free') eq 'restricted' ? 'restricted' : 'free'),
				group  => _cleanGroup($d->{group}),
			};
		}
	}
	return undef;
}

sub byttMobilTilgang {
	my ($mac, $newAccess) = @_;
	$mac = _virtMac($mac) or return _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_VMAC');
	return _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_ACCESS') unless _validAccess($newAccess);
	my $devices = { %{ $prefs->get('devices') || {} } };
	my $d = $devices->{$mac};
	return _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_DEVICE_NOT_FOUND') unless ref($d) eq 'HASH';
	$devices->{$mac} = { %$d, access => $newAccess };
	$prefs->set('devices', $devices);
	eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };
	$log->warn("TrmMobilServer: endret tilgang for " . ($d->{sshUser} // $mac) . " ($mac) til $newAccess");
	return undef;
}

sub lagreMobilGrupper {
	my ($groupMap) = @_;
	return unless ref($groupMap) eq 'HASH' && %$groupMap;
	my $devices = { %{ $prefs->get('devices') || {} } };
	my $changed = 0;
	for my $rawMac (keys %$groupMap) {
		my $mac = _virtMac($rawMac) or next;
		my $d = $devices->{$mac};
		next unless ref($d) eq 'HASH';
		my $clean = _cleanGroup($groupMap->{$rawMac});
		if (($d->{group} // '') ne $clean) {
			$devices->{$mac} = { %$d, group => $clean };
			$changed = 1;
		}
	}
	if ($changed) {
		$prefs->set('devices', $devices);
		eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };
	}
}

sub _runRootForMac {
	my ($mac, $subcmd, @extra) = @_;
	$mac = _virtMac($mac) or return (undef, _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_VMAC'));
	my $devices = { %{ $prefs->get('devices') || {} } };
	my $d = $devices->{$mac};
	return (undef, _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_DEVICE_NOT_FOUND')) unless ref($d) eq 'HASH' && ($d->{sshUser} // '') =~ /^trmmob([1-9][0-9]*)$/;
	my $sshUser = $d->{sshUser};
	my $rc = system('sudo', ROTSKRIPT, $subcmd, $sshUser, @extra);
	return (undef, _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_ROOTSCRIPT_FAILED', $sshUser, $subcmd)) if $rc != 0;
	return ($d, undef);
}

sub sperrMobil {
	my ($mac) = @_;
	my ($d, $err) = _runRootForMac($mac, 'sperr');
	return $err if $err;
	eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };
	$log->warn("TrmMobilServer: sperret mobilnøkkel for $d->{sshUser} ($mac)");
	return undef;
}

sub tillatMobil {
	my ($mac) = @_;
	my ($d, $err) = _runRootForMac($mac, 'tillat');
	return $err if $err;
	eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };
	$log->warn("TrmMobilServer: tillot mobilnøkkel for $d->{sshUser} ($mac)");
	return undef;
}

sub byttMobilModus {
	my ($mac, $newMode) = @_;
	return _tr(undef, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_MODE') unless _validMode($newMode);
	my ($d, $err) = _runRootForMac($mac, 'modus', $newMode);
	return $err if $err;
	my $devices = { %{ $prefs->get('devices') || {} } };
	$devices->{$mac} = { %$d, mode => $newMode };
	$prefs->set('devices', $devices);
	eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };
	$log->warn("TrmMobilServer: endret modus for $d->{sshUser} ($mac) til $newMode");
	return undef;
}

sub slettMobil {
	my ($mac) = @_;
	my ($d, $err) = _runRootForMac($mac, 'slett');
	return $err if $err;
	$mac = lc($mac);
	my $devices = { %{ $prefs->get('devices') || {} } };
	delete $devices->{$mac};
	$prefs->set('devices', $devices);
	my $proxied = { %{ $prefs->get('proxied_macs') || {} } };
	delete $proxied->{$mac};
	$prefs->set('proxied_macs', $proxied);
	eval { Plugins::TrmHjemmeforbindelse::AccessGuard::invalidateCache() };
	$log->warn("TrmMobilServer: slettet enhet $d->{sshUser} ($mac)");
	return undef;
}

1;
