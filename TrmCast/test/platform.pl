#!/usr/bin/perl
# Checks which binary the plugin picks, with the values Lyrion really reports. Run: perl TrmCast/test/platform.pl
use strict;
use warnings;
use FindBin;
use Test::More;

BEGIN { $INC{'Slim/Utils/OSDetect.pm'} = 1; }
sub Slim::Utils::OSDetect::details { return {} }

open my $fh, '<', "$FindBin::Bin/../../Plugin/TrmCast/Daemon.pm" or die $!;
my ($code) = do { local $/; <$fh> } =~ /(sub _linuxArmVersion.*?)\nsub binaryName/s;
eval "package Daemon; use POSIX (); $code; 1" or die $@;

for (
	['Linux',   'x86_64-linux',      'x86_64-linux-gnu-thread-multi',    'trmcast-linux-x86_64'],
	['Linux',   'aarch64-linux',     'aarch64-linux-thread-multi',       'trmcast-linux-aarch64'], # piCorePlayer
	['Linux',   'armv7l-linux',      'arm-linux-gnueabihf-thread-multi', 'trmcast-linux-armv7'],
	['Linux',   'armv8l-linux',      'arm-linux-gnueabihf-thread-multi', 'trmcast-linux-armv7'],
	['Linux',   'armv6l-linux',      'arm-linux-gnueabihf-thread-multi', 'trmcast-linux-armv6'],
	['Linux',   'i686-linux',        'i686-linux-thread-multi',          'trmcast-linux-x86'],
	['Linux',   'mips-linux',        'mips-linux',                       ''],
	['Darwin',  'arm64',             'darwin-thread-multi-2level',       'trmcast-macos-arm64'],
	['Darwin',  'x86_64 (Rosetta)',  'darwin-thread-multi-2level',       'trmcast-macos-x86_64'],
	['FreeBSD', 'amd64-freebsd',     'amd64-freebsd-thread-multi',       'trmcast-freebsd-x86_64'],
	['Windows', 'x64',               'MSWin32-x64-multi-thread',         'trmcast.exe'],
) {
	my ($os, $osArch, $binArch, $want) = @$_;
	my $got = (Daemon::detectPlatform({ os => $os, osArch => $osArch, binArch => $binArch }))[2];
	is($got, $want, "$os $osArch");
}
done_testing();
