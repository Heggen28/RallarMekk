package Plugins::TrmHjemmeforbindelse::Plugin;

# English overview: TRM Home Connection (Plugins::TrmHjemmeforbindelse::Plugin)
# Role: Manages per-Touch SSH tunnel enable/disable state, status reporting, and key locks
#       for remote Squeezebox Touch units connecting via Dropbear (Track A / touchtunnel).
# Endpoints: CLI/JSON-RPC [trm hjem ...]; LMS settings UI under TRM Home Connection.
# Architecture: Completely isolated from TrmMobilServer (Track B).

# TRM Hjemmeforbindelse: oppsett per Touch for SSH-tunnelen hjem.
#  - av/på per Touch (Touch-en spør med «trm hjem» hvert halve minutt og slår tunnelen av/på selv)
#  - status som Touch-en melder (Hjemme / Via internett / Ingen kontakt / Av)
#  - «Sperr nøkkel» / «Tillat nøkkel» via det låste rotskriptet /usr/local/sbin/trm-tunnel-nokkel.sh

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Web::HTTP;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmhjemmeforbindelse',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMHJEMMEFORBINDELSE',
});

my $prefs = preferences('plugin.trmhjemmeforbindelse');

use constant NOKLER    => '/usr/local/etc/ssh/tunnel/authorized_keys';
use constant ROTSKRIPT => '/usr/local/sbin/trm-tunnel-nokkel.sh';
use constant SPERRET   => '#SPERRET ';

my %meldt;   # mac => { status => ..., tid => ... }
my $csrfToken = '';

sub getDisplayName { 'PLUGIN_TRMHJEMMEFORBINDELSE' }

sub initPlugin {
	my $class = shift;
	$prefs->init({ av => {} });

	if (main::WEBUI) {
		require Plugins::TrmHjemmeforbindelse::Settings;
		Plugins::TrmHjemmeforbindelse::Settings->new;
	}

	# trm hjem [status:<tekst>] [aktiv:0|1]  -> aktiv, server_id
	Slim::Control::Request::addDispatch(['trm', 'hjem'], [1, 0, 1, \&hjemCmd]);

	$class->SUPER::initPlugin(@_);
}

sub _trim {
	my $s = shift // '';
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _mac { my $m = lc(shift // ''); return $m =~ /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/ ? $m : undef }

sub _randHex16 {
	my $bytes = '';
	if (open(my $ur, '<:raw', '/dev/urandom')) {
		read($ur, $bytes, 16);
		close $ur;
	}
	if (length($bytes) == 16) {
		return unpack('H*', $bytes);
	}
	$log->error("Hjemmeforbindelse: kritisk feil – kunne ikke lese 16 bytes fra /dev/urandom");
	die "Kunne ikke lese 16 bytes fra /dev/urandom\n";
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

sub aktiv {
	my $mac = _mac(shift) or return 1;
	return ($prefs->get('av') || {})->{$mac} ? 0 : 1;
}

sub settAktiv {
	my ($mac, $paa) = @_;
	$mac = _mac($mac) or return;
	my $av = { %{ $prefs->get('av') || {} } };
	if ($paa) { delete $av->{$mac} } else { $av->{$mac} = 1 }
	$prefs->set('av', $av);
}

sub meldt { my $mac = _mac(shift) or return; return $meldt{$mac} }

sub _cleanIp {
	my ($ip) = @_;
	$ip //= '';
	$ip =~ s/^\s+|\s+$//g;
	$ip =~ s/^::ffff://i;
	$ip = $1 if $ip =~ /^(\d+\.\d+\.\d+\.\d+):\d+$/;
	return $ip;
}

sub _extractHttpPeerIp {
	my ($httpClient) = @_;
	return '' unless defined $httpClient;
	my $peer;
	$peer = eval { $httpClient->peerhost } if ref($httpClient);
	$peer = $Slim::Web::HTTP::peeraddr{$httpClient} if !defined($peer) || !length($peer);
	return _cleanIp($peer);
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

sub _resolveHostIpv4 {
	my ($host) = @_;
	$host = _trim($host);
	return undef unless length $host;
	return $host if _isPrivateLanIpv4($host);
	my $packed = eval { (gethostbyname($host))[4] };
	return undef unless defined $packed && length($packed) == 4;
	my $ip = join('.', unpack('C4', $packed));
	return _isPrivateLanIpv4($ip) ? $ip : undef;
}

sub _isLanPeer {
	my ($peer) = @_;
	return 0 unless defined $peer && length $peer;
	return 0 if $peer eq '127.0.0.1' || $peer eq '::1' || $peer =~ /^127\./ || $peer eq '0.0.0.0';
	return 0 unless _isPrivateLanIpv4($peer);

	my $mobilLanHost = eval { _trim(preferences('plugin.trmmobilserver')->get('lan_host')) } // '';
	my $srvAddr = eval { _trim(Slim::Utils::Network::serverAddr()) } // '';
	my $lanIp = _resolveHostIpv4($mobilLanHost) || _resolveHostIpv4($srvAddr);
	if (defined $lanIp && $lanIp =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})$/) {
		my $prefix = "$1.";
		return ($peer =~ /^\Q$prefix\E(\d{1,3})$/ && int($1) >= 1 && int($1) <= 254) ? 1 : 0;
	}
	return 0;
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
	my $fn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'kreverAdminPin');
	return $fn->() if $fn;
	return preferences('server')->get('authorize') ? 0 : 1;
}

sub verifiserAdminPin {
	my ($peer, $pin) = @_;
	my $fn = UNIVERSAL::can('Plugins::TrmMobilServer::Plugin', 'verifiserAdminPin');
	if ($fn) {
		return $fn->($peer, $pin);
	}
	return (1, undef) if preferences('server')->get('authorize');
	return (0, 'Aktiver Lyrion-passord (Authorize) eller RallarMekk Mobilserver Admin-PIN før nøkkelendring.');
}

sub _canSetAktiv {
	my ($request, $client) = @_;
	return 1 if ($request->source // '') ne 'JSONRPC';
	my $conn = $request->connectionID or return 0;
	my $peer;
	$peer = eval { $conn->peerhost } if ref($conn);
	$peer = $Slim::Web::HTTP::peeraddr{$conn} if !defined($peer) || !length($peer);
	$peer = _cleanIp($peer);
	my $clientIp = _cleanIp(eval { $client->ip });
	return 0 if !length($peer) || $peer eq '127.0.0.1' || $peer eq '::1' || $peer =~ /^127\./;
	return (length($clientIp) && $peer eq $clientIp) ? 1 : 0;
}

sub hjemCmd {
	my $request = shift;
	my $client  = $request->client or do { $request->setStatusBadDispatch(); return };
	my $mac = lc($client->id);
	my $a = $request->getParam('aktiv');
	if (defined $a && $a =~ /^[01]$/) {
		if (_canSetAktiv($request, $client)) {
			settAktiv($mac, $a);
		} else {
			$log->warn("Hjemmeforbindelse: avviste ekstern/tunnel JSON-RPC endring av aktiv for $mac");
		}
	}
	my $s = $request->getParam('status');
	if (defined $s && length $s && length $s < 40) {
		$meldt{$mac} = { status => $s, tid => time() };
	}
	$request->addResult('aktiv',     aktiv($mac));
	$request->addResult('sperret',   (nokkelStatus()->{$mac} // '') eq 'sperret' ? 1 : 0);
	$request->addResult('server_id', preferences('server')->get('server_uuid') || '');
	$request->setStatusDone();
}

# mac => 'aktiv' | 'sperret' for nøklene i tunnelens authorized_keys (filen kan leses av alle)
sub nokkelStatus {
	my %s;
	open(my $fh, '<', NOKLER) or return \%s;
	while (my $l = <$fh>) {
		my ($sp, $mac) = $l =~ /^(#SPERRET )?.*?\bssh-\S+ \S+ .*?([0-9a-f]{2}(?::[0-9a-f]{2}){5})\s*$/i or next;
		$s{lc $mac} = $sp ? 'sperret' : 'aktiv';
	}
	close $fh;
	return \%s;
}

# Sperr eller tillat nøkkelen til én Touch via låst rotskript. Returnerer feiltekst eller undef.
sub settNokkel {
	my ($mac, $sperr) = @_;
	$mac = _mac($mac) or return 'Ugyldig MAC';
	my $st = nokkelStatus();
	return 'Touch-en har ingen nøkkel på serveren' unless exists $st->{$mac};
	my $subcmd = $sperr ? 'touch-sperr' : 'touch-tillat';
	my $feil = system('sudo', ROTSKRIPT, $subcmd, $mac);
	return 'Kunne ikke oppdatere nøkkelfilen via låst rotskript (sudo)' if $feil != 0;
	$log->warn("Hjemmeforbindelse: nøkkel for $mac " . ($sperr ? 'sperret' : 'tillatt'));
	return undef;
}

1;
