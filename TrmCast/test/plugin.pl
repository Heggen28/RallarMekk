#!/usr/bin/perl
# Checks that the plugin loads, that it installs the lock on Lyrion's side, and that the daemon is not
# started without the lock, and that a new room does not play when it is turned on. Lyrion is made up. Run: perl TrmCast/test/plugin.pl
use strict;
use warnings;
use FindBin;
use Test::More;

our (@order, @errors, $has);
BEGIN {
	$has = @ARGV ? 0 : 1;
	$INC{"$_.pm"} = 1 for qw(Slim/Plugin/Base Slim/Control/Request Slim/Utils/Log Slim/Utils/Prefs Slim/Utils/Timers
		Slim/Utils/Misc Slim/Utils/OSDetect Slim/Utils/PluginManager Slim/Player/Player Slim/Player/StreamingController
		Slim/Player/SqueezePlay Slim/Player/ProtocolHandlers Proc/Background JSON/XS);

	package main;
	use constant { WEBUI => 0 };
	package Slim::Plugin::Base;
	sub initPlugin {}
	package Slim::Utils::Log;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::logger"} = sub { bless {}, 'Slim::Utils::Log' } }
	sub addLogCategory { bless {}, 'Slim::Utils::Log' }
	sub warn {} sub info {} sub error { push @main::errors, $_[1] }
	package Slim::Utils::Prefs;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::preferences"} = sub { bless { ns => $_[0] }, 'Slim::Utils::Prefs' } }
	sub init {} sub get { $_[1] eq 'autorun' }
	sub client { bless { p => $main::prefs{ $_[0]{ns} }{ $_[1]->id } ||= {} }, 'ClientPrefs' }
	package ClientPrefs;
	sub get { $_[0]{p}{ $_[1] } } sub set { $_[0]{p}{ $_[1] } = $_[2] }
	package Room;
	sub new { my ($class, $id, $model) = @_; bless { id => $id, model => $model }, $class }
	sub id { $_[0]{id} } sub modelName { $_[0]{model} } sub client { $_[0] }
	package Slim::Utils::Timers;
	sub setTimer {} sub killTimers {}
	package Slim::Utils::OSDetect;
	sub details { push @main::order, 'daemon'; return { os => 'none' } }
	package Slim::Control::Request;
	our %mockSessions;
	sub subscribe {} sub unsubscribe {} sub addDispatch {}
	sub executeRequest {
		my ($client, $cmd) = @_;
		if ($cmd->[0] eq 'can' && $cmd->[1] eq 'trm') {
			my $sub = $cmd->[2];
			return MockReq->new({ _can => exists($mockSessions{$sub}) ? 1 : 0 });
		}
		if ($cmd->[0] eq 'trm' && exists $mockSessions{ $cmd->[1] }) {
			return MockReq->new($mockSessions{ $cmd->[1] });
		}
		return MockReq->new({});
	}
	package MockReq;
	sub new { bless { client => $_[2], res => $_[1] || {} }, $_[0] }
	sub client { $_[0]{client} }
	sub addResult { $_[0]{res}{ $_[1] } = $_[2] }
	sub getResult { $_[0]{res}{ $_[1] } }
	sub getResults { $_[0]{res} }
	sub setStatusDone { $_[0]{done} = 1 }
	package Slim::Player::ProtocolHandlers;
	our %handlers;
	sub handlerForURL { $handlers{ $_[1] } }
	package MockHandler;
	sub new { bless $_[1] || {}, $_[0] }
	sub getMetadataFor { $_[0]{meta} }
	sub getIcon { $_[0]{icon} }
	package MockTrack;
	sub new { bless $_[1] || {}, $_[0] }
	sub url { $_[0]{url} } sub secs { $_[0]{secs} } sub filesize { $_[0]{filesize} } sub audio_size { $_[0]{audio_size} }
	package MockSong;
	sub new { bless $_[1] || {}, $_[0] }
	sub isRemote { $_[0]{remote} } sub track { $_[0]{track} } sub streamUrl { $_[0]{streamUrl} }
	sub currentTrackHandler { $_[0]{handler} } sub duration { $_[0]{duration} }
	sub pluginData { $_[0]{pdata}{ $_[1] } }
	package MockClient;
	sub new { bless $_[1] || {}, $_[0] }
	sub id { $_[0]{id} || 'aa:bb:cc:dd:ee:ff' }
	sub playingSong { $_[0]{song} }
	sub pluginData { $_[0]{pdata}{ $_[1] } }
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

	{ no warnings; *Plugins::TrmCast::Daemon::readConfig = sub { { devices => [] } }; }
	my $resume = sub {
		my ($id, $model, $value) = @_;
		$main::prefs{server}{$id}{powerOnResume} = $value if $value;
		Plugins::TrmCast::Plugin::_onClientConnected(Room->new($id, $model));
		return $main::prefs{server}{$id}{powerOnResume};
	};
	is($resume->('new',   'TrmCast', 'PauseOff-PlayOn'), 'PauseOff-NoneOn', 'a new room does not play when it is turned on');
	is($resume->('new',   'TrmCast'),                    'PauseOff-NoneOn', 'nor when it comes back');
	is($resume->('new',   'TrmCast', 'PauseOff-PlayOn'), 'PauseOff-PlayOn', 'what the user chooses later is kept');
	is($resume->('own',   'TrmCast', 'StopOff-PlayOn'),  'StopOff-PlayOn',  'and so is a choice made before');
	is($resume->('other', 'SqueezeLite', 'PauseOff-PlayOn'), 'PauseOff-PlayOn', 'other players are left alone');

	# Test trmcast live classification and safe station/programme artwork
	my $askLive = sub {
		my ($client, $sessions) = @_;
		%Slim::Control::Request::mockSessions = %{ $sessions || {} };
		my $req = MockReq->new({}, $client);
		Plugins::TrmCast::Plugin::_liveQuery($req);
		return $req->getResults;
	};
	my $p4Url = 'https://p4.p4groupaudio.com/P04_MH';
	$Slim::Player::ProtocolHandlers::handlers{$p4Url} = MockHandler->new({
		meta => { title => 'Song', artist => 'Band', cover => 'https://cdn/song-cover.jpg', icon => 'https://cdn/p4-logo.png' },
	});
	my $p4Song = MockSong->new({
		remote => 1, handler => 'Slim::Player::Protocols::HTTPS', duration => 262,
		track => MockTrack->new({ url => $p4Url, secs => 0, filesize => 0, audio_size => 0 }),
		pdata => { wmaMeta => { title => 'Song' } },
	});
	my $res = $askLive->(MockClient->new({ song => $p4Song }), {});
	is($res->{live}, 1, 'P4 HTTP stream with RadioNowPlaying duration=262 is classified as live');
	is($res->{artwork_url}, 'https://cdn/p4-logo.png', 'P4 live artwork uses station icon, never song cover');

	my $podSong = MockSong->new({
		remote => 1, handler => 'Slim::Player::Protocols::HTTPS', duration => 1800,
		track => MockTrack->new({ url => 'https://cdn/ep.mp3', secs => 1800, filesize => 20000000 }),
	});
	$res = $askLive->(MockClient->new({ song => $podSong }), {});
	is($res->{live}, 0, 'remote HTTP podcast with filesize/secs is not live');

	my $hlsLiveSong = MockSong->new({
		remote => 1, handler => 'Plugins::PlayHLS::HLSPLAY', duration => 262,
		track => MockTrack->new({ url => 'https://nrk/p1_dk13/muxed.m3u8' }),
	});
	$res = $askLive->(MockClient->new({ song => $hlsLiveSong, pdata => { hls_scandata => { endlist => 0 } } }), {});
	is($res->{live}, 1, 'HLS stream with endlist=0 is live even with duration=262');

	$res = $askLive->(MockClient->new({ song => $hlsLiveSong, pdata => { hls_scandata => { endlist => 1 } } }), {});
	is($res->{live}, 0, 'HLS VOD with endlist=1 is not live');

	$res = $askLive->(MockClient->new({ song => $hlsLiveSong }), {
		nrk_session => { active => 1, is_live => 1, ready => 0, started_at => time(), image => 'plugins/TrmNrkRadio/html/images/icon.png' },
	});
	is($res->{live}, 1, 'NRK live session is live');
	is($res->{pending}, 1, 'brand-new NRK live session with ready=0 is pending');

	$res = $askLive->(MockClient->new({ song => $hlsLiveSong }), {
		nrk_session => { active => 1, is_live => 0 },
	});
	is($res->{live}, 0, 'NRK podcast episode session is not live');

	my $localSong = MockSong->new({ remote => 0, track => MockTrack->new({ url => 'file:///music/a.flac' }) });
	$res = $askLive->(MockClient->new({ song => $localSong }), {});
	is($res->{live}, 0, 'local file is not live');

	Plugins::TrmCast::Plugin->shutdownPlugin;
	is(system($^X, $0, 'missing') >> 8, 0, 'and without the function in Lyrion:');
} else {
	ok(!Plugins::TrmCast::Silence::installed(), 'the lock is not installed');
	ok(!(grep { $_ eq 'daemon' } @order), 'the daemon is not started');
	ok(scalar(grep { /is not started/ } @errors), 'the log says why');
}
done_testing();
