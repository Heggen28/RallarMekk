package Plugins::TrmCast::Daemon;

use strict;
use warnings;
use utf8;

use File::Copy qw(copy);
use File::Spec::Functions qw(catfile);
use JSON::XS ();
use POSIX ();
use Proc::Background;
use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::OSDetect;
use Slim::Utils::PluginManager;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use constant CHECK_INTERVAL => 2;
use constant MAX_BACKOFF    => 60;
use constant STABLE_TIME    => 30;
use constant HANG_TIMEOUT   => 45;

my $prefs = preferences('plugin.trmcast');
my $log   = logger('plugin.trmcast');

my $jsonCodec = JSON::XS->new->utf8->pretty->canonical;
my $jsonRead  = JSON::XS->new->utf8;

my $proc;
my $runningBin   = '';
my $startedMono  = 0;
my $failures     = 0;
my $lastSeq      = 0;
my $lastSeqPID   = 0;
my $lastSeqMono  = 0;

sub _monoNow {
	my $t = eval { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) };
	return (defined $t && $t > 0) ? $t : Time::HiRes::time();
}

sub configFile {
	return catfile(Slim::Utils::OSDetect::dirsFor('prefs'), 'trmcast.json');
}

sub backupConfigFile {
	return configFile() . '.bak';
}

sub statusFile {
	return catfile(Slim::Utils::OSDetect::dirsFor('prefs'), 'trmcast-status.json');
}

sub logFile {
	return catfile(Slim::Utils::OSDetect::dirsFor('log'), 'trmcast.log');
}

sub _linuxArmVersion {
	my ($binArch) = @_;
	return 'trmcast-linux-armv7' if defined $binArch && $binArch =~ /armv(?:7|8)|armhf/i;
	return 'trmcast-linux-armv6' if defined $binArch && $binArch =~ /armv6/i;
	if (open my $fh, '<', '/proc/cpuinfo') {
		while (my $line = <$fh>) {
			if ($line =~ /^CPU architecture\s*:\s*(\d+)/i) {
				close $fh;
				return 'trmcast-linux-armv7' if $1 >= 7;
				return 'trmcast-linux-armv6' if $1 == 6;
				return '';
			}
		}
		close $fh;
	}
	return '';
}

sub detectPlatform {
	my ($osOverride) = @_;
	my $os = (ref($osOverride) eq 'HASH') ? $osOverride : Slim::Utils::OSDetect::details();
	my $osId   = $os->{os}     || '';
	my $osName = $os->{osName} || '';
	(my $osArch = $os->{osArch} || '') =~ s/-.*//;	# Perl says "aarch64-linux", "amd64-freebsd"
	my $binArch = $os->{binArch} || '';

	my $unameMachine = '';
	if (!ref($osOverride)) {
		$unameMachine = eval { (POSIX::uname())[4] } || '';
	}

	if ($osId eq 'Windows') {
		my $is64 = ($osArch =~ /64|amd64/i) ? 1 : 0;
		if (!$is64 && !ref($osOverride)) {
			$is64 = 1 if ($ENV{PROCESSOR_ARCHITECTURE} || '') eq 'AMD64'
				|| ($ENV{PROCESSOR_ARCHITEW6432} || '') =~ /AMD64|ARM64/i;
		}
		return ('Windows', 'x86_64', 'trmcast.exe') if $is64;
		return ('Windows', ($osArch || 'x86'), '');
	}

	if ($osId eq 'Linux') {
		# $osArch is the machine Perl was built on. The kernel knows the one we run on.
		my $machine = $unameMachine || $osArch;
		my $labelArch = $machine || $binArch || 'unknown';
		return ('Linux', $labelArch, 'trmcast-linux-aarch64') if $machine =~ /^(?:aarch64|arm64)$/i;
		return ('Linux', $labelArch, 'trmcast-linux-x86_64')  if $machine =~ /^(?:x86_64|amd64)$/i;
		return ('Linux', $labelArch, 'trmcast-linux-armv7')   if $machine =~ /^armv(?:7|8)/i;
		return ('Linux', $labelArch, 'trmcast-linux-armv6')   if $machine =~ /^armv6/i;
		return ('Linux', $labelArch, 'trmcast-linux-x86')     if $machine =~ /^(?:i[3456]86|x86)$/i;
		if ($machine eq '' || $machine =~ /^arm$/i) {
			return ('Linux', $labelArch, 'trmcast-linux-aarch64') if $binArch =~ /aarch64|arm64/i;
			return ('Linux', $labelArch, 'trmcast-linux-x86_64')  if $binArch =~ /x86_64|amd64/i;
			return ('Linux', $labelArch, 'trmcast-linux-x86')     if $binArch =~ /i[3456]86/i && $binArch !~ /x86_64/i;
			if ($machine =~ /^arm$/i || $binArch =~ /\barm/i) {
				my $armBin = _linuxArmVersion($binArch);
				return ('Linux', $labelArch, $armBin) if length $armBin;
			}
		}
		return ('Linux', $labelArch, '');
	}

	if ($osId eq 'Darwin') {
		my $machine = $osArch || $unameMachine || $binArch || '';
		my $labelArch = $machine || 'unknown';
		return ('macOS', $labelArch, 'trmcast-macos-arm64')  if $machine =~ /arm64|aarch64/i;
		return ('macOS', $labelArch, 'trmcast-macos-x86_64') if $machine =~ /x86_64|amd64/i;
		return ('macOS', $labelArch, '');
	}

	if ($osId eq 'FreeBSD' || ($osId eq 'Unix' && $osName =~ /freebsd/i)) {
		my $machine = $unameMachine || $osArch;
		my $labelArch = $machine || $binArch || 'unknown';
		return ('FreeBSD', $labelArch, 'trmcast-freebsd-x86_64') if $machine =~ /^(?:amd64|x86_64)$/i;
		return ('FreeBSD', $labelArch, 'trmcast-freebsd-x86_64') if $machine eq '' && $binArch =~ /\b(?:amd64|x86_64)\b/i;
		return ('FreeBSD', $labelArch, '');
	}

	my $labelOS   = $osName || $osId || $^O || 'unknown';
	my $labelArch = $osArch || $unameMachine || $binArch || 'unknown';
	return ($labelOS, $labelArch, '');
}

sub binaryName {
	my (undef, undef, $bin) = detectPlatform();
	return $bin;
}

sub platformLabel {
	my ($osLabel, $archLabel) = detectPlatform();
	return length($archLabel) ? "$osLabel $archLabel" : $osLabel;
}

sub isPlatformSupported {
	return length(binaryName()) ? 1 : 0;
}

sub binaryPath {
	my $info = Slim::Utils::PluginManager->allPlugins->{'TrmCast'};
	return '' unless $info && $info->{basedir};
	my $bin  = binaryName();
	return '' unless length $bin;
	my $path = catfile($info->{basedir}, 'Bin', $bin);
	return -f $path ? $path : '';
}

# MP3 for a Chromecast is made by Lyrion, which needs LAME for it.
sub lameAvailable {
	return Slim::Utils::Misc::findbin('lame') ? 1 : 0;
}

sub alive {
	return ($proc && $proc->alive) ? 1 : 0;
}

sub _readJsonHash {
	my ($file) = @_;
	return undef unless defined $file && -f $file && -s $file;
	my $raw = eval {
		open my $fh, '<:raw', $file or die "$!\n";
		local $/;
		my $data = <$fh>;
		close $fh;
		$data;
	};
	return undef unless defined $raw && length $raw;
	my $parsed = eval { $jsonRead->decode($raw) };
	return (ref($parsed) eq 'HASH') ? $parsed : undef;
}

sub checkConfig {
	my $class  = shift;
	my $file   = configFile();
	my $backup = backupConfigFile();

	return unless -e $file || -e $backup;

	if (defined _readJsonHash($file)) {
		if (!-f $backup) {
			copy($file, "$backup.tmp") && rename("$backup.tmp", $backup);
		}
		return;
	}

	if (-e $file) {
		$log->error("TrmCast configuration $file is damaged");
		rename($file, "$file.damaged");
	}
	if (defined _readJsonHash($backup)) {
		$log->warn("Restoring TrmCast configuration from $backup");
		copy($backup, "$file.tmp") && rename("$file.tmp", $file);
	}
}

sub readStatus {
	my $parsed = _readJsonHash(statusFile());
	return $parsed ? $parsed : {};
}

sub readConfig {
	my $class = shift;
	$class->checkConfig if ref($class) || ($class && $class eq __PACKAGE__);

	my $cfg    = _defaultConfigHash();
	my $parsed = _readJsonHash(configFile());
	if ($parsed) {
		for my $k (keys %$parsed) {
			$cfg->{$k} = $parsed->{$k};
		}
	}
	$cfg->{devices}      = [] unless ref($cfg->{devices}) eq 'ARRAY';
	$cfg->{ignored_udns} = [] unless ref($cfg->{ignored_udns}) eq 'ARRAY';
	return $cfg;
}

sub writeConfigAtomic {
	my ($class, $cfg) = @_;
	my $file   = configFile();
	my $tmp    = $file . '.tmp';
	my $backup = backupConfigFile();
	my $json   = $jsonCodec->encode($cfg);

	open my $fh, '>:raw', $tmp or die "Cannot write $tmp: $!\n";
	print $fh $json;
	close $fh or die "Cannot close $tmp: $!\n";
	rename $tmp, $file or die "Cannot rename $tmp -> $file: $!\n";

	# Keep a verified last-good backup for automatic power-cut recovery.
	if (copy($file, "$backup.tmp")) {
		rename("$backup.tmp", $backup);
	}
	return 1;
}

sub _defaultConfigHash {
	return {
		lms_host              => '127.0.0.1',
		lms_slimproto_port    => 3483,
		lms_http_port         => int(preferences('server')->get('httpport') || 9000),
		bind_ip               => ($prefs->get('bind_ip') || ''),
		http_port             => int($prefs->get('http_port') || 49200),
		idle_disconnect_sec   => int($prefs->get('idle_disconnect_sec') || 45),
		volume_mode           => ($prefs->get('volume_mode') || 'bidirectional'),
		stop_receiver_on_stop => $prefs->get('stop_receiver_on_stop') ? JSON::XS::true : JSON::XS::false,
		auto_enable_new       => JSON::XS::false,
		start_debounce_ms     => int($prefs->get('start_debounce_ms') || 250),
		ignored_udns          => [],
		devices               => [],
	};
}

sub start {
	my $class = shift;
	return if alive();

	require Plugins::TrmCast::Silence;
	if (!Plugins::TrmCast::Silence::installed()) {
		$log->error('TrmCast is not started: it cannot make sure that rooms stay silent on this version of Lyrion.');
		return;
	}

	if (!isPlatformSupported()) {
		$log->error('TrmCast does not support this environment (' . platformLabel() . ').');
		return;
	}

	my $path = binaryPath();
	if (!$path) {
		$log->error('TrmCast binary not found for ' . platformLabel() . ': ' . binaryName());
		return;
	}

	my $osId = Slim::Utils::OSDetect::details()->{os} || '';
	if ($osId eq 'Darwin' && -x '/usr/bin/xattr') {
		# Remove browser download quarantine flag if present so macOS Gatekeeper allows execution.
		system('/usr/bin/xattr', '-d', 'com.apple.quarantine', $path);
	}
	if ($osId ne 'Windows') {
		my $mode = (stat($path))[2] || 0;
		chmod 0755, $path unless ($mode & 0100);
	}

	$class->checkConfig;

	# Ensure trmcast.json exists before launching daemon (with bind_ip left empty for dynamic detection)
	if (!-f configFile()) {
		eval { $class->writeConfigAtomic(_defaultConfigHash()) };
		$log->error("TrmCast init config failed: $@") if $@;
	}

	my @args = (
		'-config',     configFile(),
		'-status',     statusFile(),
		'-log',        logFile(),
		'-parent-pid', $$,
	);

	if (!$class->lameAvailable && grep { ref($_) eq 'HASH' && $_->{enabled} && ($_->{audio_mode} || '') eq 'mp3' } @{ $class->readConfig->{devices} }) {
		$log->error('A device is set to MP3, but LAME was not found on this server. It will be silent.');
	}

	eval {
		if ($osId ne 'Windows' && open(my $nullIn, '<', '/dev/null') && open(my $nullOut, '>', '/dev/null')) {
			# Detach OS fds 0/1/2 via POSIX::dup2 (bypasses Lyrion's tied Slim::Utils::Log::Trapper)
			# so boot wrappers (e.g. piCorePlayer bootlocal.sh | tee) never hang waiting for EOF.
			my $save0 = POSIX::dup(0);
			my $save1 = POSIX::dup(1);
			my $save2 = POSIX::dup(2);
			POSIX::dup2(fileno($nullIn),  0);
			POSIX::dup2(fileno($nullOut), 1);
			POSIX::dup2(fileno($nullOut), 2);
			my $bgErr;
			eval { $proc = Proc::Background->new({ die_upon_destroy => 1 }, $path, @args); };
			$bgErr = $@;
			if (defined $save0) { POSIX::dup2($save0, 0); POSIX::close($save0); }
			if (defined $save1) { POSIX::dup2($save1, 1); POSIX::close($save1); }
			if (defined $save2) { POSIX::dup2($save2, 2); POSIX::close($save2); }
			die $bgErr if $bgErr;
		} else {
			$proc = Proc::Background->new({ die_upon_destroy => 1 }, $path, @args);
		}
	};
	if ($@) {
		$log->error("TrmCast failed to start $path: $@");
		$proc = undef;
		return;
	}

	$runningBin  = $path;
	$startedMono = _monoNow();
	$lastSeq     = 0;
	$lastSeqPID  = 0;
	$lastSeqMono = $startedMono;

	Slim::Utils::Timers::killTimers($class, \&_watchdog);
	Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + CHECK_INTERVAL, \&_watchdog);
}

sub _watchdog {
	my $class = shift;
	return unless $prefs->get('autorun');

	my $now = _monoNow();

	if (!alive()) {
		$failures = 0 if ($now - $startedMono) > STABLE_TIME;
		$failures++;
		my $delay = ($failures == 1) ? 1 : (2 ** ($failures - 1));
		$delay = MAX_BACKOFF if $delay > MAX_BACKOFF;
		$log->error("TrmCast daemon exited unexpectedly (failure #$failures) — restarting in ${delay}s");
		Slim::Utils::Timers::killTimers($class, \&_watchdog);
		Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + $delay, sub {
			return unless $prefs->get('autorun');
			$class->start;
		});
		return;
	}

	$failures = 0 if ($now - $startedMono) > STABLE_TIME;

	# NTP-safe hang detection: track monotonic time since heartbeat_seq last advanced.
	my $st  = readStatus();
	my $seq = int($st->{heartbeat_seq} || 0);
	my $pid = int($st->{pid} || 0);
	if ($seq > 0 && ($seq != $lastSeq || $pid != $lastSeqPID)) {
		$lastSeq     = $seq;
		$lastSeqPID  = $pid;
		$lastSeqMono = $now;
	} elsif ($lastSeq > 0 && ($now - $lastSeqMono) > HANG_TIMEOUT) {
		$log->error('TrmCast heartbeat_seq stalled >45s — restarting hung daemon');
		$class->stop;
		$class->start;
		return;
	}

	Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + CHECK_INTERVAL, \&_watchdog);
}

sub stop {
	my $class = shift;
	Slim::Utils::Timers::killTimers($class, \&_watchdog);
	if ($proc && $proc->alive) {
		$log->info('Stopping TrmCast daemon');
		eval { $proc->die };
	}
	$proc = undef;
}

sub restart {
	my $class = shift;
	$class->stop;
	$failures = 0;
	$class->start;
}

1;
