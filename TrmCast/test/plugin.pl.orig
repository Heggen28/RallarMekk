#!/usr/bin/perl
# Checks that the plugin loads, that it installs the lock on Lyrion's side, and that the daemon is not
# started without the lock. Lyrion is made up. Run: perl TrmCast/test/plugin.pl
use strict;
use warnings;
use FindBin;
use Test::More;

our (@order, @errors, $has);
BEGIN {
	$has = @ARGV ? 0 : 1;
	$INC{"$_.pm"} = 1 for qw(Slim/Plugin/Base Slim/Control/Request Slim/Utils/Log Slim/Utils/Prefs Slim/Utils/Timers
		Slim/Utils/Misc Slim/Utils/OSDetect Slim/Utils/PluginManager Slim/Player/Player Slim/Player/StreamingController
		Slim/Player/SqueezePlay Proc/Background JSON/XS);

	package main;
	use constant { WEBUI => 0 };
	package Slim::Plugin::Base;
	sub initPlugin {}
	package Slim::Utils::Log;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::logger"} = sub { bless {}, 'Slim::Utils::Log' } }
	sub addLogCategory { bless {}, 'Slim::Utils::Log' }
	sub warn {} sub info {} sub error { push @main::errors, $_[1] }
	package Slim::Utils::Prefs;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::preferences"} = sub { bless {}, 'Slim::Utils::Prefs' } }
	sub init {} sub get { $_[1] eq 'autorun' }
	package Slim::Utils::Timers;
	sub setTimer {} sub killTimers {}
	package Slim::Utils::OSDetect;
	sub details { push @main::order, 'daemon'; return { os => 'none' } }
	package Slim::Control::Request;
	sub subscribe {} sub unsubscribe {} sub addDispatch {}
	package JSON::XS;
	sub new { bless {}, shift } sub utf8 { $_[0] } sub pretty { $_[0] } sub canonical { $_[0] }
	sub true () { 1 } sub false () { 0 }
	package Slim::Player::Player;
	sub isReadyToStream { 1 }
	eval 'sub resumeOnPower { 1 } 1' or die if $main::has;
	package Slim::Player::StreamingController;
	sub playerReadyToStream {} sub playerStopped {} sub isPaused {} sub isStopped {} sub stop {} sub onlyActivePlayer {}
	sub playerTrackStarted {} sub flush {} sub activePlayers {} sub playingSong {} sub streamingSong {} sub _pauseStreaming {}
}
BEGIN {
	unshift @INC, sub {
		my (undef, $file) = @_;
		$file =~ s{^Plugins/TrmCast/}{} or return;
		(my $dir = $FindBin::Bin) =~ s{[^/\\]+[/\\][^/\\]+$}{Plugin/TrmCast};
		open my $fh, '<', "$dir/$file" or return;
		return $fh;
	};
}

require Plugins::TrmCast::Plugin;
Plugins::TrmCast::Plugin->initPlugin;

if ($has) {
	ok(Plugins::TrmCast::Silence::installed(), 'the lock is installed');
	ok(scalar(grep { $_ eq 'daemon' } @order), 'and the daemon is on its way to start');
	Plugins::TrmCast::Plugin->shutdownPlugin;
	is(system($^X, $0, 'missing') >> 8, 0, 'and without the function in Lyrion:');
} else {
	ok(!Plugins::TrmCast::Silence::installed(), 'the lock is not installed');
	ok(!(grep { $_ eq 'daemon' } @order), 'the daemon is not started');
	ok(scalar(grep { /is not started/ } @errors), 'the log says why');
}
done_testing();
