package Plugins::TrmHjemmeforbindelse::AccessGuard;

# English overview: Server-side SSH tunnel access isolation for Lyrion.
# Role: Enforces per-tunnel player and command isolation for external SSH tunnel callers
#       (touchtunnel and restricted trmmob<N> devices) while preserving zero-overhead
#       unrestricted access for home LAN clients, local services (tc/root, e.g. TrmCast),
#       home-LAN-originated tunnels, and free-access mobile devices.

use strict;
use warnings;
use utf8;

use HTTP::Status qw(RC_OK RC_FORBIDDEN);
use JSON::XS::VersionOneAndTwo;
use Socket qw(AF_INET unpack_sockaddr_in);
use Time::HiRes qw(time);

use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Web::HTTP;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmhjemmeforbindelse',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMHJEMMEFORBINDELSE',
});

# Dynamic execution context and nesting depth
our $CURRENT_CTX;
our $EXEC_DEPTH = 0;

# Test-injection overrides (always undef in production)
our $TEST_SOCKET_UID_FN;
our $TEST_UID_TO_USER_FN;
our $TEST_KART_LINES_FN;
our $TEST_IS_LAN_PEER_FN;
our $TEST_HAS_EXPOSURE_FN;
our $TEST_CLOSE_SOCK_FN;
our $TEST_PROC_NET_TCP_PATH;
our $TEST_PROC_NET_TCP6_PATH;

my $hooksInstalled = 0;
my $origJsonRpcHandleURI;
my $origCometdWebHandler;
my $origCometdDisconnect;
my $origProcessURL;
my $origRequestExecute;

my %clidCtx;       # cometd clientId => caller ctx
my %uidUserCache;  # uid => { user => ..., ts => epoch }
my %kartCache = (
	ts               => 0,
	sessions_by_pid  => {},
	http_port_to_pid => {},
	slim_port_to_pid => {},
	sessions_by_user => {},
);
my @kartRefreshTimes; # rate-limit timestamps (max 3/sec)
my %warnThrottle;     # key => last log epoch

my %BLOCKED_GLOBAL_VERBS = map { $_ => 1 } qw(
	pref
	wipecache
	rescan
	abortscan
	serverpowercontrol
	restartserver
	stopserver
	shutdown
	logging
	debug
	extensions
);

my %BLOCKED_FAV_VERBS = map { $_ => 1 } qw(
	add
	addlevel
	delete
	rename
	move
);

my %BLOCKED_JIVEFAV_VERBS = map { $_ => 1 } qw(
	add
	delete
);

my %SAFE_PLAYERLESS_SUBSCRIBE = map { $_ => 1 } qw(
	serverstatus
	players
	menustatus
);

sub _warnOnce {
	my ($key, $msg) = @_;
	my $now = CORE::time();
	return if ($now - ($warnThrottle{$key} // 0)) < 10;
	%warnThrottle = () if scalar(keys %warnThrottle) > 64;
	$warnThrottle{$key} = $now;
	$log->warn($msg);
}

sub _mac {
	my $m = lc(shift // '');
	$m =~ s/^\s+|\s+$//g;
	return $m =~ /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/ ? $m : undef;
}

sub _normGroup {
	my $g = shift // '';
	$g =~ s/[\x00-\x1f\x7f]+//g;
	$g =~ s/^\s+|\s+$//g;
	$g =~ s/\s+/ /g;
	return lc($g);
}

sub _hasExposure {
	return $TEST_HAS_EXPOSURE_FN->() if ref($TEST_HAS_EXPOSURE_FN) eq 'CODE';
	return Plugins::TrmHjemmeforbindelse::Plugin::_hasSshTunnelExposure();
}

sub _isLanPeer {
	my ($ip) = @_;
	return $TEST_IS_LAN_PEER_FN->($ip) if ref($TEST_IS_LAN_PEER_FN) eq 'CODE';
	return Plugins::TrmHjemmeforbindelse::Plugin::_isLanPeer($ip);
}

sub _isLoopbackIp {
	my ($ip) = @_;
	return Plugins::TrmHjemmeforbindelse::Plugin::_isLoopbackIp($ip);
}

sub _erReiseTillatt {
	my ($mac) = @_;
	return Plugins::TrmHjemmeforbindelse::Plugin::erReiseTillatt($mac);
}

sub _gruppeFor {
	my ($mac) = @_;
	return Plugins::TrmHjemmeforbindelse::Plugin::gruppeFor($mac);
}

sub invalidateCache {
	%kartCache = (
		ts               => 0,
		sessions_by_pid  => {},
		http_port_to_pid => {},
		slim_port_to_pid => {},
		sessions_by_user => {},
	);
	%uidUserCache = ();
	%clidCtx      = ();
	@kartRefreshTimes = ();
}

sub _uidToUsername {
	my ($uid) = @_;
	return undef unless defined $uid && $uid =~ /^\d+$/;
	return $TEST_UID_TO_USER_FN->($uid) if ref($TEST_UID_TO_USER_FN) eq 'CODE';
	my $now = CORE::time();
	if (exists $uidUserCache{$uid} && ($now - ($uidUserCache{$uid}{ts} // 0)) < 60) {
		return $uidUserCache{$uid}{user};
	}
	my $user = eval { scalar getpwuid($uid) };
	%uidUserCache = () if scalar(keys %uidUserCache) > 64;
	$uidUserCache{$uid} = { user => $user, ts => $now };
	return $user;
}

sub _extractPeerIpAndPort {
	my ($httpClient) = @_;
	return ('', 0) unless defined $httpClient;

	my $ip = Plugins::TrmHjemmeforbindelse::Plugin::_extractHttpPeerIp($httpClient);
	my $port = 0;

	if (ref($httpClient)) {
		my $p = eval { $httpClient->peerport };
		$port = int($p) if defined($p) && $p =~ /^\d+$/ && $p > 0;
	}
	if (!$port && ref($httpClient)) {
		my $pname = eval { getpeername($httpClient) };
		if (defined $pname && length($pname) >= 16) {
			my ($p) = eval { unpack_sockaddr_in($pname) };
			$port = int($p) if defined($p) && $p > 0;
		}
	}
	if (!$port) {
		my $raw = $Slim::Web::HTTP::peeraddr{$httpClient};
		if (defined $raw) {
			if ($raw =~ /:(\d+)$/) {
				$port = int($1);
			} elsif (length($raw) >= 16) {
				my ($p) = eval { unpack_sockaddr_in($raw) };
				$port = int($p) if defined($p) && $p > 0;
			}
		}
	}

	return ($ip, $port);
}

sub _lookupLoopbackSocketUid {
	my ($peerPort, $serverPort) = @_;
	return undef unless defined($peerPort) && $peerPort =~ /^\d+$/ && $peerPort > 0;
	$serverPort ||= (eval { preferences('server')->get('httpport') } || 9000);
	return $TEST_SOCKET_UID_FN->($peerPort, $serverPort) if ref($TEST_SOCKET_UID_FN) eq 'CODE';

	my $lportHex = sprintf('%04X', $peerPort);
	my $rportHex = sprintf('%04X', $serverPort);
	my $tcpPath  = defined($TEST_PROC_NET_TCP_PATH)  ? $TEST_PROC_NET_TCP_PATH  : '/proc/net/tcp';
	my $tcp6Path = defined($TEST_PROC_NET_TCP6_PATH) ? $TEST_PROC_NET_TCP6_PATH : '/proc/net/tcp6';

	if (open(my $fh, '<', $tcpPath)) {
		my $first = 1;
		while (my $line = <$fh>) {
			if ($first) { $first = 0; next; }
			$line =~ s/^\s+//;
			my @cols = split(/\s+/, $line);
			next unless @cols >= 10;
			my $st = uc($cols[3] // '');
			my $ino = ($cols[9] // '') =~ /^\d+$/ ? int($cols[9]) : 0;
			# Accept ESTABLISHED (01), and half-closed FIN_WAIT1/FIN_WAIT2 (04/05) only while a live
			# process still owns the socket fd (inode > 0); reject orphan sockets (uid=0, inode=0) and TIME_WAIT (06).
			next unless $st eq '01' || (($st eq '04' || $st eq '05') && $ino > 0);
			if ($cols[1] eq "0100007F:$lportHex" && $cols[2] eq "0100007F:$rportHex") {
				close $fh;
				return int($cols[7]);
			}
		}
		close $fh;
	}

	if (open(my $fh6, '<', $tcp6Path)) {
		my $first = 1;
		while (my $line = <$fh6>) {
			if ($first) { $first = 0; next; }
			$line =~ s/^\s+//;
			my @cols = split(/\s+/, $line);
			next unless @cols >= 10;
			my $st = uc($cols[3] // '');
			my $ino = ($cols[9] // '') =~ /^\d+$/ ? int($cols[9]) : 0;
			# Accept ESTABLISHED (01), and half-closed FIN_WAIT1/FIN_WAIT2 (04/05) only while a live
			# process still owns the socket fd (inode > 0); reject orphan sockets (uid=0, inode=0) and TIME_WAIT (06).
			next unless $st eq '01' || (($st eq '04' || $st eq '05') && $ino > 0);
			my ($lip, $lp) = split(/:/, $cols[1], 2);
			my ($rip, $rp) = split(/:/, $cols[2], 2);
			next unless defined($lp) && defined($rp) && uc($lp) eq $lportHex && uc($rp) eq $rportHex;
			if ($lip =~ /^(?:0000000000000000FFFF00000100007F|00000000000000000000000001000000|00000000000000000000000000000001)$/i
			 && $rip =~ /^(?:0000000000000000FFFF00000100007F|00000000000000000000000001000000|00000000000000000000000000000001)$/i) {
				close $fh6;
				return int($cols[7]);
			}
		}
		close $fh6;
	}

	return undef;
}

sub _parseKartLines {
	my ($lines) = @_;
	my %byPid;
	my %httpToPid;
	my %slimToPid;
	my %byUser;

	for my $line (@{ $lines || [] }) {
		next unless defined $line;
		$line =~ s/\r?\n$//;
		next unless $line =~ /^SESSION\t/;
		my (undef, $pid, $user, $uid, $remIp, $slimCsv, $httpCsv) = split(/\t/, $line, 7);
		next unless defined($pid) && $pid =~ /^\d+$/ && defined($user) && length($user);
		my %slimPorts;
		for my $p (split(/,/, $slimCsv // '')) {
			next unless $p =~ /^\d+$/;
			$slimPorts{int($p)} = 1;
			$slimToPid{int($p)} = $pid;
		}
		my %httpPorts;
		for my $p (split(/,/, $httpCsv // '')) {
			next unless $p =~ /^\d+$/;
			$httpPorts{int($p)} = 1;
			$httpToPid{int($p)} = $pid;
		}
		my $sess = {
			pid        => int($pid),
			user       => $user,
			uid        => defined($uid) && $uid =~ /^\d+$/ ? int($uid) : -1,
			remote_ip  => ($remIp // ''),
			slim_ports => \%slimPorts,
			http_ports => \%httpPorts,
		};
		$byPid{$pid} = $sess;
		push @{ $byUser{$user} }, $sess;
	}

	return {
		ts               => time(),
		sessions_by_pid  => \%byPid,
		http_port_to_pid => \%httpToPid,
		slim_port_to_pid => \%slimToPid,
		sessions_by_user => \%byUser,
	};
}

sub _getKartSnapshot {
	my ($forceRefresh) = @_;
	my $now = time();
	my $age = $now - ($kartCache{ts} // 0);

	if (!$forceRefresh && $kartCache{ts} > 0 && $age < 10) {
		return \%kartCache;
	}

	if ($forceRefresh && $kartCache{ts} > 0) {
		@kartRefreshTimes = grep { ($now - $_) < 1.0 } @kartRefreshTimes;
		if (scalar(@kartRefreshTimes) >= 3) {
			return \%kartCache;
		}
	}

	my @lines;
	if (ref($TEST_KART_LINES_FN) eq 'CODE') {
		my $res = $TEST_KART_LINES_FN->();
		@lines = ref($res) eq 'ARRAY' ? @$res : ();
	} else {
		my $script = Plugins::TrmHjemmeforbindelse::Plugin::ROTSKRIPT();
		if (open(my $fh, '-|', 'sudo', $script, 'kart')) {
			@lines = <$fh>;
			close $fh;
		} else {
			_warnOnce('kart_exec', "Hjemmeforbindelse: kunne ikke kjøre sudo $script kart: $!");
			return \%kartCache;
		}
	}

	push @kartRefreshTimes, $now;
	%kartCache = %{ _parseKartLines(\@lines) };
	return \%kartCache;
}

sub _findSessionForHttpPort {
	my ($httpPort) = @_;
	return undef unless $httpPort;
	my $snap = _getKartSnapshot(0);
	my $pid = $snap->{http_port_to_pid}{$httpPort};
	if (!defined $pid) {
		$snap = _getKartSnapshot(1);
		$pid = $snap->{http_port_to_pid}{$httpPort};
	}
	return defined($pid) ? $snap->{sessions_by_pid}{$pid} : undef;
}

sub _findSessionForHttpPortOrUid {
	my ($httpPort, $uid) = @_;
	my $sess = _findSessionForHttpPort($httpPort);
	return $sess if $sess;
	my $snap = _getKartSnapshot(0);
	for my $s (values %{ $snap->{sessions_by_pid} }) {
		return $s if defined($uid) && ($s->{uid} // -1) == $uid;
	}
	return undef;
}

sub _findSessionForSlimPort {
	my ($slimPort) = @_;
	return undef unless $slimPort;
	my $snap = _getKartSnapshot(0);
	my $pid = $snap->{slim_port_to_pid}{$slimPort};
	if (!defined $pid) {
		$snap = _getKartSnapshot(1);
		$pid = $snap->{slim_port_to_pid}{$slimPort};
	}
	return defined($pid) ? $snap->{sessions_by_pid}{$pid} : undef;
}

sub _clientSlimprotoLoopbackPort {
	my ($client) = @_;
	return 0 unless defined $client && ref($client);
	my $sock = eval { $client->tcpsock };
	return 0 unless defined $sock;
	my $conn = eval { $sock->connected };
	return 0 if defined($conn) && !$conn;
	my $host = eval { $sock->peerhost } // '';
	return 0 unless _isLoopbackIp($host);
	my $port = eval { $sock->peerport };
	return (defined($port) && $port =~ /^\d+$/ && $port > 0) ? int($port) : 0;
}

sub _getMobileDeviceForUser {
	my ($user) = @_;
	return undef unless defined($user) && $user =~ /^trmmob[1-9][0-9]*$/;
	my $fn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'mobilEnhetForBruker');
	return $fn->($user) if $fn;

	my $devs = eval { preferences('plugin.trmmobilserver')->get('devices') };
	return undef unless ref($devs) eq 'HASH';
	for my $mac (keys %$devs) {
		my $d = $devs->{$mac};
		next unless ref($d) eq 'HASH';
		if (($d->{sshUser} // '') eq $user) {
			return {
				%$d,
				mac    => lc($mac),
				access => (($d->{access} // 'free') eq 'restricted' ? 'restricted' : 'free'),
				group  => ($d->{group} // ''),
			};
		}
	}
	return undef;
}

sub _getMobileDeviceForMac {
	my ($mac) = @_;
	$mac = _mac($mac) or return undef;
	my $devs = eval { preferences('plugin.trmmobilserver')->get('devices') };
	return undef unless ref($devs) eq 'HASH';
	my $d = $devs->{$mac};
	return undef unless ref($d) eq 'HASH';
	return {
		%$d,
		mac    => $mac,
		access => (($d->{access} // 'free') eq 'restricted' ? 'restricted' : 'free'),
		group  => ($d->{group} // ''),
	};
}

sub _isMobilePlayerActive {
	my ($mac) = @_;
	my $dev = _getMobileDeviceForMac($mac) or return 0;
	my $ksFn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'mobilKeyStatus');
	if ($ksFn && ($dev->{sshUser} // '') =~ /^trmmob[1-9][0-9]*$/) {
		my $ks = $ksFn->($dev->{sshUser});
		return 0 if ref($ks) eq 'HASH' && ($ks->{status} // '') eq 'sperret';
	}
	return 1;
}

sub _collectTouchSessionCallers {
	my ($sess) = @_;
	my %callerMacs;
	my %groups;
	return (\%callerMacs, \%groups) unless ref($sess) eq 'HASH';
	my $slimPorts = $sess->{slim_ports} || {};
	return (\%callerMacs, \%groups) unless %$slimPorts;

	for my $c (Slim::Player::Client::clients()) {
		my $sp = _clientSlimprotoLoopbackPort($c) or next;
		next unless $slimPorts->{$sp};
		my $mac = _mac($c->id) or next;
		next unless _erReiseTillatt($mac);
		$callerMacs{$mac} = 1;
		my $g = _normGroup(_gruppeFor($mac));
		$groups{$g} = 1 if length($g);
	}
	return (\%callerMacs, \%groups);
}

sub resolveCallerFromHttpClient {
	my ($httpClient) = @_;
	return { unrestricted => 1, reason => 'internal' } unless defined $httpClient;

	my ($peerIp, $peerPort) = _extractPeerIpAndPort($httpClient);

	if (!length($peerIp)) {
		return { unrestricted => 1, reason => 'no_exposure' } unless _hasExposure();
		return { unrestricted => 0, blocked_all => 1, reason => 'unknown_peer' };
	}

	if (!_isLoopbackIp($peerIp)) {
		if (_isLanPeer($peerIp)) {
			return { unrestricted => 1, reason => 'lan_direct', peer_ip => $peerIp };
		}
		return { unrestricted => 0, blocked_all => 1, reason => 'non_lan_direct', peer_ip => $peerIp };
	}

	return { unrestricted => 1, reason => 'loopback_no_tunnel' } unless _hasExposure();
	return { unrestricted => 0, blocked_all => 1, reason => 'loopback_no_port' } unless $peerPort;

	my $httpPort = eval { preferences('server')->get('httpport') } || 9000;
	my $uid = _lookupLoopbackSocketUid($peerPort, $httpPort);
	return { unrestricted => 0, blocked_all => 1, reason => 'loopback_no_uid' } unless defined $uid;

	# Fast path: local services (e.g. TrmCast running as tc == $>, or root == 0)
	if ($uid == $> || $uid == 0) {
		return { unrestricted => 1, reason => 'local_service_uid', uid => $uid };
	}

	my $user = _uidToUsername($uid) // '';

	# Mobile / PC per-device tunnel users (trmmob<N>)
	if ($user =~ /^trmmob[1-9][0-9]*$/) {
		my $dev = _getMobileDeviceForUser($user);
		if (!$dev) {
			return { unrestricted => 0, blocked_all => 1, reason => 'unregistered_trmmob', user => $user, uid => $uid };
		}
		if (($dev->{access} // 'free') ne 'restricted') {
			return { unrestricted => 1, reason => 'mobile_free', user => $user, uid => $uid, mac => lc($dev->{mac}) };
		}
		my $sess = _findSessionForHttpPortOrUid($peerPort, $uid);
		my $remIp = $sess ? ($sess->{remote_ip} // '') : '';
		if (length($remIp) && _isLanPeer($remIp)) {
			return { unrestricted => 1, reason => 'mobile_on_lan', user => $user, uid => $uid, remote_ip => $remIp };
		}
		my %groups;
		my $g1 = _normGroup($dev->{group});
		my $g2 = _normGroup(_gruppeFor($dev->{mac}));
		$groups{$g1} = 1 if length($g1);
		$groups{$g2} = 1 if length($g2);
		return {
			unrestricted => 0,
			kind         => 'mobile_restricted',
			user         => $user,
			uid          => $uid,
			remote_ip    => $remIp,
			caller_macs  => { lc($dev->{mac}) => 1 },
			groups       => \%groups,
		};
	}

	# Touch / Radio shared tunnel user (touchtunnel)
	if ($user eq 'touchtunnel') {
		my $sess = _findSessionForHttpPort($peerPort);
		if (!$sess) {
			return { unrestricted => 0, blocked_all => 1, reason => 'touchtunnel_unmapped', user => $user, uid => $uid };
		}
		my $remIp = $sess->{remote_ip} // '';
		if (length($remIp) && _isLanPeer($remIp)) {
			return { unrestricted => 1, reason => 'touchtunnel_on_lan', user => $user, uid => $uid, remote_ip => $remIp };
		}

		my ($callerMacs, $groups) = _collectTouchSessionCallers($sess);
		if (!%$callerMacs && (time() - ($kartCache{ts} // 0)) >= 1.0) {
			my $fresh = _getKartSnapshot(1);
			my $pid = $fresh->{http_port_to_pid}{$peerPort};
			if (defined $pid && $fresh->{sessions_by_pid}{$pid}) {
				$sess = $fresh->{sessions_by_pid}{$pid};
				($callerMacs, $groups) = _collectTouchSessionCallers($sess);
			}
		}

		return {
			unrestricted => 0,
			kind         => 'touchtunnel_external',
			user         => $user,
			uid          => $uid,
			pid          => $sess->{pid},
			remote_ip    => $remIp,
			caller_macs  => $callerMacs,
			groups       => $groups,
		};
	}

	return { unrestricted => 0, blocked_all => 1, reason => 'unknown_loopback_uid', uid => $uid, user => $user };
}

sub _remoteIpForPlayer {
	my ($targetMac) = @_;
	$targetMac = _mac($targetMac) or return '';

	if ($targetMac =~ /^02:/) {
		return '' unless _isMobilePlayerActive($targetMac);
		my $dev = _getMobileDeviceForMac($targetMac) or return '';
		my $snap = _getKartSnapshot(0);
		my $list = $snap->{sessions_by_user}{$dev->{sshUser} // ''} || [];
		for my $s (@$list) {
			return $s->{remote_ip} if length($s->{remote_ip} // '');
		}
		return '';
	}

	return '' unless _erReiseTillatt($targetMac);
	my $targetClient = eval { Slim::Player::Client::getClient($targetMac) } or return '';
	my $sp = _clientSlimprotoLoopbackPort($targetClient) or return '';
	my $snap = _getKartSnapshot(0);
	my $pid = $snap->{slim_port_to_pid}{$sp};
	if (!defined $pid && (time() - ($kartCache{ts} // 0)) >= 2.0) {
		$snap = _getKartSnapshot(1);
		$pid = $snap->{slim_port_to_pid}{$sp};
	}
	return '' unless defined $pid && $snap->{sessions_by_pid}{$pid};
	return $snap->{sessions_by_pid}{$pid}{remote_ip} // '';
}

sub _groupForPlayer {
	my ($targetMac) = @_;
	$targetMac = _mac($targetMac) or return '';
	my $g = _normGroup(_gruppeFor($targetMac));
	return $g if length($g);
	if ($targetMac =~ /^02:/) {
		my $dev = _getMobileDeviceForMac($targetMac);
		return _normGroup($dev->{group}) if $dev;
	}
	return '';
}

sub isPlayerAllowedForCaller {
	my ($ctx, $targetMac) = @_;
	return 1 if !defined($ctx) || $ctx->{unrestricted};
	return 0 if $ctx->{blocked_all};
	$targetMac = _mac($targetMac) or return 0;

	# 1. Own player bound to this tunnel session / mobile device
	return 1 if $ctx->{caller_macs} && $ctx->{caller_macs}{$targetMac};

	# 2. Same configured Room / group
	if ($ctx->{groups} && %{ $ctx->{groups} }) {
		my $tg = _groupForPlayer($targetMac);
		return 1 if length($tg) && $ctx->{groups}{$tg};
	}

	# 3. Same external network (same remote_ip) for travel-allowed or active mobile players
	my $callerRemIp = $ctx->{remote_ip} // '';
	if (length($callerRemIp) && !_isLanPeer($callerRemIp)) {
		my $targetRemIp = _remoteIpForPlayer($targetMac);
		return 1 if length($targetRemIp) && $targetRemIp eq $callerRemIp;
	}

	# 4. Same active Lyrion sync group (only if target is travel-allowed or active mobile)
	if (_erReiseTillatt($targetMac) || ($targetMac =~ /^02:/ && _isMobilePlayerActive($targetMac))) {
		my $targetClient = eval { Slim::Player::Client::getClient($targetMac) };
		if ($targetClient && $ctx->{caller_macs}) {
			for my $ownMac (keys %{ $ctx->{caller_macs} }) {
				my $ownClient = eval { Slim::Player::Client::getClient($ownMac) } or next;
				return 1 if eval { $ownClient->isSyncedWith($targetClient) };
			}
		}
	}

	return 0;
}

sub _isBlockedVerb {
	my ($verb0, $verb1, $hasClient) = @_;
	$verb0 = lc($verb0 // '');
	$verb1 = lc($verb1 // '');
	return 1 if $BLOCKED_GLOBAL_VERBS{$verb0};
	return 1 if $verb0 eq 'favorites' && $BLOCKED_FAV_VERBS{$verb1};
	return 1 if $verb0 eq 'jivefavorites' && $BLOCKED_JIVEFAV_VERBS{$verb1};
	return 1 if $verb0 eq 'trm' && $verb1 =~ /^(?:admin_|pc_admin_|nrk_admin_|st_admin_|rights_(?:all|save|copy)|hjem_registrer)/;
	return 1 if $verb0 eq 'alarms' && !$hasClient;
	return 0;
}

sub _isSyncTargetAllowed {
	my ($ctx, $syncTarget) = @_;
	return 1 if !defined($syncTarget) || !length($syncTarget) || $syncTarget eq '-' || $syncTarget eq '?';
	my $peerClient = eval { Slim::Player::Client::getClient($syncTarget) };
	if ($peerClient) {
		return isPlayerAllowedForCaller($ctx, lc($peerClient->id));
	}
	my $mac = _mac($syncTarget);
	return $mac ? isPlayerAllowedForCaller($ctx, $mac) : 0;
}

sub _isCommandArrayAllowed {
	my ($ctx, $playerId, $cmdArr, $isSubscribe) = @_;
	return 1 if !defined($ctx) || $ctx->{unrestricted};
	return 0 if $ctx->{blocked_all};

	my $hasClient = defined($playerId) && length($playerId);
	if ($hasClient) {
		return 0 unless isPlayerAllowedForCaller($ctx, $playerId);
	}

	return 1 unless ref($cmdArr) eq 'ARRAY' && @$cmdArr;
	my $verb0 = lc($cmdArr->[0] // '');
	my $verb1 = lc($cmdArr->[1] // '');

	return 0 if _isBlockedVerb($verb0, $verb1, $hasClient);

	if ($isSubscribe && !$hasClient) {
		return 0 unless $SAFE_PLAYERLESS_SUBSCRIBE{$verb0};
	}

	if ($verb0 eq 'sync') {
		return 0 unless _isSyncTargetAllowed($ctx, $cmdArr->[1]);
	}

	# Inspect tagged parameters for target player MACs
	for my $arg (@$cmdArr) {
		next unless defined $arg && !ref($arg);
		if ($arg =~ /^(?:mac|player|playerid|client):(.+)$/i) {
			my $pv = $1;
			my $pmac = _mac($pv);
			if (!$pmac) {
				my $c = eval { Slim::Player::Client::getClient($pv) };
				$pmac = $c ? _mac($c->id) : undef;
			}
			return 0 if defined($pmac) && !isPlayerAllowedForCaller($ctx, $pmac);
		}
	}

	return 1;
}

sub _ctxFromRequest {
	my ($request) = @_;
	return undef unless defined $request;

	my $conn = eval { $request->connectionID };
	if (defined $conn) {
		if (ref($conn)) {
			return resolveCallerFromHttpClient($conn);
		}
		if (exists $clidCtx{$conn}) {
			return $clidCtx{$conn};
		}
	}

	my $src = eval { $request->source } // '';
	if (length($src)) {
		if ($src =~ m{^/([0-9a-fA-F]{6,16})/}) {
			return $clidCtx{$1} if exists $clidCtx{$1};
		}
		my @parts = split(/\|/, $src);
		if (@parts >= 4 && defined($parts[3]) && exists $clidCtx{$parts[3]}) {
			return $clidCtx{$parts[3]};
		}
	}

	return undef;
}

sub _sendForbidden {
	my ($httpClient, $response, $msg) = @_;
	$msg //= "403 Forbidden (restricted tunnel)\n";
	my $bytes = $msg;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	$response->code(RC_FORBIDDEN);
	$response->content_type('text/plain; charset=utf-8');
	$response->header('Cache-Control' => 'no-store');
	$response->header('Connection' => 'close');
	$response->content_length(length($bytes));
	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$bytes, 1, 0);
	return;
}

sub _sendJson {
	my ($httpClient, $response, $code, $payload) = @_;
	my $bytes = eval { to_json($payload) } // '[]';
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	$response->code($code || RC_OK);
	$response->content_type('application/json; charset=utf-8');
	$response->header('Cache-Control' => 'no-store');
	$response->content_length(length($bytes));
	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$bytes, 1, 0);
	return;
}

sub _wrappedJsonRpcHandleURI {
	my ($httpClient, $httpResponse, @rest) = @_;
	my $ctx = resolveCallerFromHttpClient($httpClient);
	if (!$ctx->{unrestricted} && $ctx->{blocked_all}) {
		_warnOnce('jsonrpc_blocked', "Hjemmeforbindelse: avviste JSON-RPC fra sperret/ukjent tunnel ($ctx->{reason})");
		return _sendJson($httpClient, $httpResponse, RC_FORBIDDEN, {
			id    => 1,
			error => 'Forbidden (restricted tunnel)',
		});
	}
	local $CURRENT_CTX = $ctx;
	return $origJsonRpcHandleURI->($httpClient, $httpResponse, @rest);
}

sub _wrappedCometdWebHandler {
	my ($httpClient, $httpResponse, @rest) = @_;
	my $ctx = resolveCallerFromHttpClient($httpClient);
	if (!$ctx->{unrestricted} && $ctx->{blocked_all}) {
		_warnOnce('cometd_blocked', "Hjemmeforbindelse: avviste Cometd fra sperret/ukjent tunnel ($ctx->{reason})");
		return _sendForbidden($httpClient, $httpResponse);
	}

	if (ref($httpClient) && $httpClient->can('clid')) {
		my $preClid = eval { $httpClient->clid };
		$clidCtx{$preClid} = $ctx if defined($preClid) && length($preClid);
	}

	if (!$ctx->{unrestricted}) {
		my $req = defined($httpResponse) ? eval { $httpResponse->request } : undef;
		my $raw = defined($req) ? ($req->content // '') : '';
		if (length($raw)) {
			my $rawBytes = $raw;
			utf8::encode($rawBytes) if utf8::is_utf8($rawBytes);
			my $events = eval { from_json($rawBytes) };
			if (ref($events) eq 'ARRAY') {
				my @rejected;
				for my $ev (@$events) {
					next unless ref($ev) eq 'HASH';
					if (defined($ev->{clientId}) && length($ev->{clientId})) {
						$clidCtx{$ev->{clientId}} = $ctx;
					}
					my $chan = $ev->{channel} // '';
					if ($chan eq '/slim/subscribe' || $chan eq '/slim/request') {
						my $reqArr = (ref($ev->{data}) eq 'HASH') ? $ev->{data}{request} : undef;
						if (ref($reqArr) eq 'ARRAY') {
							my $pid = $reqArr->[0] // '';
							my $cmd = $reqArr->[1];
							if (!_isCommandArrayAllowed($ctx, $pid, $cmd, $chan eq '/slim/subscribe' ? 1 : 0)) {
								_warnOnce("cometd_$chan", "Hjemmeforbindelse: avviste Cometd $chan for begrenset tunnel ($ctx->{user})");
								push @rejected, {
									id         => ($ev->{id} // ''),
									channel    => $chan,
									successful => \0,
									error      => '403::Forbidden',
								};
							}
						}
					}
				}
				if (@rejected) {
					return _sendJson($httpClient, $httpResponse, RC_OK, \@rejected);
				}
			}
		}
	}

	local $CURRENT_CTX = $ctx;
	my @ret = $origCometdWebHandler->($httpClient, $httpResponse, @rest);

	if (ref($httpClient) && $httpClient->can('clid')) {
		my $postClid = eval { $httpClient->clid };
		$clidCtx{$postClid} = $ctx if defined($postClid) && length($postClid);
	}
	return @ret;
}

sub _wrappedCometdDisconnect {
	my ($clid, @rest) = @_;
	delete $clidCtx{$clid} if defined $clid;
	return $origCometdDisconnect->($clid, @rest);
}

sub _isAllowedRestrictedHttpPath {
	my ($ctx, $path, $params) = @_;
	$path //= '';
	$params ||= {};

	# Reject legacy HTTP CLI command parameters
	for my $k (qw(p0 command playerpref)) {
		return 0 if defined($params->{$k}) && length($params->{$k});
	}

	# Audio stream endpoint: allowed ONLY for an explicitly authorized player
	if ($path =~ m{^/?stream(?:\.[A-Za-z0-9]+)?$}i) {
		my $player = $params->{player} // '';
		return 0 unless length($player);
		return isPlayerAllowedForCaller($ctx, $player) ? 1 : 0;
	}

	# Artwork and static icons required by SqueezePlay and RallarMekk Mobile
	return 1 if $path =~ m{^/?imageproxy/}i;
	return 1 if $path =~ m{^/?music/[^/]+/cover(?:\.[A-Za-z0-9]+)?$}i;
	return 1 if $path =~ m{^/?contributor/[^/]+/image(?:\.[A-Za-z0-9]+)?$}i;
	return 1 if $path =~ m{^/?(?:html/images/|plugins/[^/]+/html/images/|plugins/[^/]+/html/logos/)}i;
	return 1 if $path =~ m{^/?favicon\.ico$}i;

	return 0;
}

sub _wrappedProcessURL {
	my ($httpClient, $httpResponse, $params, @rest) = @_;
	my $ctx = resolveCallerFromHttpClient($httpClient);
	if ($ctx->{unrestricted}) {
		return $origProcessURL->($httpClient, $httpResponse, $params, @rest);
	}
	if ($ctx->{blocked_all}) {
		_warnOnce('http_blocked', "Hjemmeforbindelse: avviste HTTP fra sperret/ukjent tunnel ($ctx->{reason})");
		return _sendForbidden($httpClient, $httpResponse);
	}

	my $req = defined($httpResponse) ? eval { $httpResponse->request } : undef;
	my $uri = defined($req) ? eval { $req->uri } : undef;
	my $path = (ref($params) eq 'HASH' && defined($params->{path})) ? $params->{path} : '';
	if (!length($path) && defined($uri)) {
		$path = ref($uri) && $uri->can('path') ? ($uri->path // '') : "$uri";
		$path =~ s/\?.*$//;
	}

	# Also inspect raw query string for p0/command/playerpref
	if (defined($uri)) {
		my $q = ref($uri) && $uri->can('query') ? ($uri->query // '') : '';
		if ($q =~ /(?:^|&)(?:p0|command|playerpref)=/i) {
			_warnOnce('http_cli_param', "Hjemmeforbindelse: avviste HTTP CLI-parameter over begrenset tunnel ($path)");
			return _sendForbidden($httpClient, $httpResponse);
		}
	}

	if (!_isAllowedRestrictedHttpPath($ctx, $path, $params)) {
		_warnOnce("http_path_$path", "Hjemmeforbindelse: avviste HTTP-side '$path' over begrenset tunnel");
		return _sendForbidden($httpClient, $httpResponse);
	}

	local $CURRENT_CTX = $ctx;
	return $origProcessURL->($httpClient, $httpResponse, $params, @rest);
}

sub _filterPlayersLoop {
	my ($ctx, $request, $verb0) = @_;
	my $results = eval { $request->getResults };
	return unless ref($results) eq 'HASH';

	if (ref($results->{players_loop}) eq 'ARRAY') {
		my @kept = grep {
			ref($_) eq 'HASH' && isPlayerAllowedForCaller($ctx, $_->{playerid})
		} @{ $results->{players_loop} };
		$results->{players_loop} = \@kept;
		my $n = scalar(@kept);
		if ($verb0 eq 'players') {
			$results->{count} = $n;
		} else {
			$results->{'player count'} = $n;
		}
	}

	if ($verb0 eq 'serverstatus') {
		$results->{other_player_count} = 0 if exists $results->{other_player_count};
		delete $results->{other_players_loop};
		delete $results->{sn_players_loop};
	}
}

sub _wrappedRequestExecute {
	my ($request, @rest) = @_;
	my $reqCtx = _ctxFromRequest($request);
	my $ctx = ($EXEC_DEPTH == 0) ? ($reqCtx || $CURRENT_CTX) : $reqCtx;

	if (!$ctx || $ctx->{unrestricted}) {
		local $EXEC_DEPTH = $EXEC_DEPTH + 1;
		return $origRequestExecute->($request, @rest);
	}

	if ($ctx->{blocked_all}) {
		$request->setStatusBadDispatch();
		return;
	}

	my $client = eval { $request->client };
	my $clientId = $client ? eval { $client->id } : eval { $request->clientid };
	my $hasClient = defined($clientId) && length($clientId);

	if ($hasClient && !isPlayerAllowedForCaller($ctx, $clientId)) {
		_warnOnce("req_player_$clientId", "Hjemmeforbindelse: avviste kommando mot spiller $clientId fra begrenset tunnel");
		$request->setStatusBadDispatch();
		return;
	}

	# Inspect tagged player params (e.g. trm board mac:<mac>)
	for my $pname (qw(mac player playerid client)) {
		my $pv = eval { $request->getParam($pname) };
		next unless defined($pv) && length($pv);
		my $pmac = _mac($pv);
		if (!$pmac) {
			my $c = eval { Slim::Player::Client::getClient($pv) };
			$pmac = $c ? _mac($c->id) : undef;
		}
		if (defined($pmac) && !isPlayerAllowedForCaller($ctx, $pmac)) {
			_warnOnce("req_param_$pmac", "Hjemmeforbindelse: avviste parameter $pname=$pmac fra begrenset tunnel");
			$request->setStatusBadDispatch();
			return;
		}
	}

	my $verb0 = lc(eval { $request->getRequest(0) } // '');
	my $verb1 = lc(eval { $request->getRequest(1) } // '');

	if (_isBlockedVerb($verb0, $verb1, $hasClient)) {
		_warnOnce("req_verb_${verb0}_${verb1}", "Hjemmeforbindelse: avviste global/admin-kommando '$verb0 $verb1' fra begrenset tunnel");
		$request->setStatusBadDispatch();
		return;
	}

	if ($verb0 eq 'sync') {
		my $syncTarget = eval { $request->getParam('_indexid-') };
		$syncTarget = eval { $request->getRequest(1) } if !defined($syncTarget) || !length($syncTarget);
		if (!_isSyncTargetAllowed($ctx, $syncTarget)) {
			_warnOnce('req_sync', "Hjemmeforbindelse: avviste sync mot ikke-tillatt spiller fra begrenset tunnel");
			$request->setStatusBadDispatch();
			return;
		}
	}

	{
		local $EXEC_DEPTH = $EXEC_DEPTH + 1;
		$origRequestExecute->($request, @rest);
	}

	if ($verb0 eq 'players' || $verb0 eq 'serverstatus') {
		_filterPlayersLoop($ctx, $request, $verb0);
	}
	return;
}

sub onClientConnect {
	my ($request) = @_;
	my $client = eval { $request->client } or return;
	return unless _hasExposure();

	my $sock = eval { $client->tcpsock } or return;
	my $peerHost = eval { $sock->peerhost } // '';
	return unless _isLoopbackIp($peerHost);

	my $slimPort = eval { $sock->peerport } || 0;
	return unless $slimPort;

	my $uid = _lookupLoopbackSocketUid($slimPort, 3483);
	return if !defined($uid) || $uid == $> || $uid == 0;

	my $user = _uidToUsername($uid) // '';
	return unless $user eq 'touchtunnel';

	my $sess = _findSessionForSlimPort($slimPort);
	my $remIp = $sess ? ($sess->{remote_ip} // '') : '';
	return if length($remIp) && _isLanPeer($remIp);

	my $mac = _mac($client->id) // '';
	if (!length($mac) || !_erReiseTillatt($mac)) {
		$log->warn("Hjemmeforbindelse: avviste ekstern SlimProto-tilkobling for ikke-reisetillatt spiller $mac fra " . ($remIp || 'ukjent'));
		if (ref($TEST_CLOSE_SOCK_FN) eq 'CODE') {
			$TEST_CLOSE_SOCK_FN->($client, $sock);
		} else {
			eval { Slim::Networking::Slimproto::slimproto_close($sock) };
			eval { $sock->close };
		}
	}
}

sub installHooks {
	return if $hooksInstalled;

	eval { require Slim::Web::Pages };
	eval { require Slim::Web::JSONRPC };
	eval { require Slim::Web::Cometd };

	{
		no warnings 'redefine';
		if (defined &Slim::Web::JSONRPC::handleURI) {
			$origJsonRpcHandleURI = \&Slim::Web::JSONRPC::handleURI;
			*Slim::Web::JSONRPC::handleURI = \&_wrappedJsonRpcHandleURI;
		}
		if (defined &Slim::Web::Cometd::webHandler) {
			$origCometdWebHandler = \&Slim::Web::Cometd::webHandler;
			*Slim::Web::Cometd::webHandler = \&_wrappedCometdWebHandler;
		}
		if (defined &Slim::Web::Cometd::disconnectClient) {
			$origCometdDisconnect = \&Slim::Web::Cometd::disconnectClient;
			*Slim::Web::Cometd::disconnectClient = \&_wrappedCometdDisconnect;
		}
		if (defined &Slim::Web::HTTP::processURL) {
			$origProcessURL = \&Slim::Web::HTTP::processURL;
			*Slim::Web::HTTP::processURL = \&_wrappedProcessURL;
		}
		if (defined &Slim::Control::Request::execute) {
			$origRequestExecute = \&Slim::Control::Request::execute;
			*Slim::Control::Request::execute = \&_wrappedRequestExecute;
		}
	}

	# Lyrion registers these raw handlers before plugins load, caching coderefs in Slim::Web::Pages
	if (eval { Slim::Web::Pages->can('addRawFunction') }) {
		Slim::Web::Pages->addRawFunction('jsonrpc.js', \&_wrappedJsonRpcHandleURI) if $origJsonRpcHandleURI;
		Slim::Web::Pages->addRawFunction('/cometd', \&_wrappedCometdWebHandler) if $origCometdWebHandler;
	}

	Slim::Control::Request::subscribe(\&onClientConnect, [['client'], ['new', 'reconnect']]);
	$hooksInstalled = 1;
}

sub uninstallHooks {
	return unless $hooksInstalled;

	if (eval { Slim::Web::Pages->can('addRawFunction') }) {
		Slim::Web::Pages->addRawFunction('jsonrpc.js', $origJsonRpcHandleURI) if $origJsonRpcHandleURI;
		Slim::Web::Pages->addRawFunction('/cometd', $origCometdWebHandler) if $origCometdWebHandler;
	}

	{
		no warnings 'redefine';
		*Slim::Web::JSONRPC::handleURI      = $origJsonRpcHandleURI if $origJsonRpcHandleURI;
		*Slim::Web::Cometd::webHandler      = $origCometdWebHandler if $origCometdWebHandler;
		*Slim::Web::Cometd::disconnectClient = $origCometdDisconnect if $origCometdDisconnect;
		*Slim::Web::HTTP::processURL        = $origProcessURL       if $origProcessURL;
		*Slim::Control::Request::execute    = $origRequestExecute   if $origRequestExecute;
	}

	Slim::Control::Request::unsubscribe(\&onClientConnect);
	$origJsonRpcHandleURI = undef;
	$origCometdWebHandler = undef;
	$origCometdDisconnect = undef;
	$origProcessURL       = undef;
	$origRequestExecute   = undef;
	$hooksInstalled       = 0;
	invalidateCache();
}

1;
