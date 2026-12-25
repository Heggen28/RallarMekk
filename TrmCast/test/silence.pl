#!/usr/bin/perl
# Checks that a TrmCast room never starts playing by itself. Runs Lyrion's own StreamingController, and
# its own functions for power, resume, disconnect and reconnect, with players and songs that are made up.
# Lyrion does not have to run, and nothing is written.
#
#   perl TrmCast/test/silence.pl [/usr/local/slimserver]
use strict;
use warnings;
use FindBin;
use Test::More;

my ($lyrion, $child);
BEGIN {
	$lyrion = $ARGV[0] || '/usr/local/slimserver';
	$child  = $ARGV[1] || '';
}

# --- what Lyrion's code needs around it ---
package main;
use constant { INFOLOG => 0, DEBUGLOG => 0, PERFMON => 0, SCANNER => 0, WEBUI => 0, SB1SLIMP3SYNC => 0 };

our (@timers, @queue, @subs, %prefs, %clients);

BEGIN {
	$INC{"Slim/$_.pm"} = 1 for qw(Utils/Log Utils/Misc Utils/Prefs Utils/Timers Player/Song Player/ReplayGain
		Player/Player Control/Request);

	package Slim::Utils::Log;
	our @lines;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::$_"} = \&$_ for qw(logger logError logBacktrace) }
	sub logger { bless {}, 'Slim::Utils::Log' }
	sub logError {} sub logBacktrace {}
	sub info {} sub debug {} sub is_info { 0 } sub is_debug { 0 } sub is_warn { 0 }
	sub warn { push @lines, $_[1] } sub error { push @lines, "ERROR $_[1]" }

	package Slim::Utils::Misc;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::assert"} = sub {} }

	package Slim::Utils::Prefs;
	sub import { no strict 'refs'; my $to = caller; *{"${to}::preferences"} = \&preferences }
	sub preferences { bless { id => '' }, 'Slim::Utils::Prefs' }
	sub client { bless { id => $_[1]->id }, 'Slim::Utils::Prefs' }
	sub get { $main::prefs{ $_[0]{id} }{ $_[1] } }
	sub set { $main::prefs{ $_[0]{id} }{ $_[1] } = $_[2] }

	package Slim::Utils::Timers;
	sub setTimer { push @main::timers, [@_] }
	sub killTimers { my ($o, $f) = @_; @main::timers = grep { !($_->[0] == $o && $_->[2] == $f) } @main::timers }

	package Slim::Control::Request;
	sub notifyFromArray { push @main::queue, [@_] }
	sub subscribe { push @main::subs, [@_] }
	sub unsubscribe { my $f = shift; @main::subs = grep { $_->[0] != $f } @main::subs }
	sub client { $_[0]{client} }

	package Slim::Player::ReplayGain;
	sub fetchGainMode { 0 }

	package Slim::Player::Song;
	use constant { STATUS_READY => 0, STATUS_STREAMING => 1, STATUS_PLAYING => 2, STATUS_FAILED => 3, STATUS_FINISHED => 4 };
	our ($later, @waiting);
	sub new { my ($c, $ctl, $index) = @_; bless { index => $index, status => 0 }, $c }
	sub index { $_[0]{index} } sub status { $_[0]{status} } sub setStatus { $_[0]{status} = $_[1] }
	sub getNextSong { my ($s, $ok) = @_; $later ? push(@waiting, $ok) : $ok->() }
	sub open { $_[0]{status} = 1; bless {}, 'Stream' }
	sub currentTrackHandler { 'Handler' } sub currentTrack { bless {}, 'Track' }
	sub canSeek { 1 } sub duration { 200 } sub startOffset { 0 } sub getSeekData { { timeOffset => $_[1] } }
	our $AUTOLOAD; sub AUTOLOAD { return }

	package Stream; sub streamUrl { 'x' } sub close {}
	package Track; sub url { 'file:///x.flac' }
	package Handler; sub isRemote { 0 }

	package Slim::Player::Client; sub getClient { $main::clients{ $_[0] } }
	package Slim::Player::Playlist;
	sub count { 9 } sub refreshPlaylist {} sub reshuffle {} sub copyPlaylist {} sub track { 1 } sub shuffle { 0 } sub repeat { 0 }
	package Slim::Player::Source; sub playingSongIndex { 0 }
	package Slim::Player::Sync; sub restoreSync {}
	package Slim::Buttons::Common; sub mode { 'x' } sub setMode {} sub syncPeriodicUpdates {} sub msgOnScreen2 { 0 }
	package Slim::Music::Info; sub standardTitle { 'x' } sub isRemoteURL { 0 } sub getCurrentTitle { 'x' }
	package Slim::Web::ImageProxy; sub proxiedImage { 'x' }
	package Any; our $AUTOLOAD; sub new { bless {}, shift } sub isa { 1 } sub AUTOLOAD { return 0 }
}

# Take the named functions as they are out of Lyrion's own files.
sub real {
	my ($file, $package, @names) = @_;
	open my $fh, '<', "$lyrion/Slim/$file" or die "$lyrion/Slim/$file: $!\n";
	my $source = do { local $/; <$fh> };
	for my $name (@names) {
		my ($code) = $source =~ /^(sub \Q$name\E \{.*?^\})/ms or die "$file has no $name\n";
		eval "package $package; no strict; no warnings; use Time::HiRes; use Slim::Utils::Prefs; use Slim::Utils::Log;
			our (\$prefs, \$log, \$sourcelog) = (preferences('server'), logger('x'), logger('x')); $code; 1" or die $@;
	}
}
BEGIN {
	real('Player/Player.pm',        'Slim::Player::Player', qw(power resumeOnPower isReadyToStream));
	real('Player/Squeezebox.pm',    'Slim::Player::Player', qw(reconnect));
	real('Networking/Slimproto.pm', 'Slim::Networking::Slimproto', qw(persistPlaybackStateForPowerOff));
}
{ no warnings; require "$lyrion/Slim/Player/StreamingController.pm"; $INC{'Slim/Player/StreamingController.pm'} = 1; }

# --- a player ---
package Room;
our @ISA = ('Slim::Player::Player');
our $AUTOLOAD;
sub new {
	my ($class, $id, $model) = @_;
	my $c = bless { id => $id, model => $model, log => [], disconnected => 0, chunks => [], display => Any->new, sock => 1 }, $class;
	$main::prefs{$id} = { power => 1, powerOnResume => 'PauseOff-PlayOn', volume => 20 };
	$main::clients{$id} = $c;
	$c->{controller} = Slim::Player::StreamingController->new($c);
	return $c;
}
sub id { $_[0]{id} } sub name { $_[0]{id} } sub modelName { $_[0]{model} } sub controller { $_[0]{controller} }
sub display { $_[0]{display} } sub chunks { $_[0]{chunks} } sub disconnected { $_[0]{disconnected} }
sub play { push @{ $_[0]{log} }, 'PLAY'; $_[0]{at} = ($_[1]{seekdata} || {})->{timeOffset} || 0; 1 }
sub reportsTrackStart { 1 } sub readyToStream { 1 } sub songElapsedSeconds { 42 } sub maxTransitionDuration { 0 }
sub outputBufferFullness { 0 } sub linesPerScreen { 1 }
sub pause { push @{ $_[0]{log} }, 'pause' } sub resume { push @{ $_[0]{log} }, 'resume' } sub stop { push @{ $_[0]{log} }, 'stop' }
sub fade_volume { my ($c, $f, $cb, $args) = @_; $cb->(@{ $args || [] }) if $cb }
sub isPlaying { $_[0]{controller}->isPlaying($_[1]) } sub isPaused { $_[0]{controller}->isPaused } sub isStopped { $_[0]{controller}->isStopped }
sub isSynced { $_[0]{controller}->allPlayers > 1 }
sub syncedWith { my $c = shift; grep { $_ != $c } $c->{controller}->allPlayers }
sub execute {
	my ($c, $cmd) = @_;
	push @{ $c->{log} }, "cmd @$cmd[0..($#$cmd > 1 ? 1 : $#$cmd)]";
	$c->{controller}->stop if $cmd->[0] eq 'stop';
	$c->{controller}->pause if $cmd->[0] eq 'pause' && !$c->isPaused;
	$c->{controller}->play(0) if $cmd->[0] eq 'play' || ($cmd->[1] || '') eq 'jump';
}
sub AUTOLOAD { return }

package main;

sub plays { scalar grep { $_ eq 'PLAY' } @{ $_[0]{log} } }
sub starts { my $c = shift; my $n = plays($c) + grep({ $_ eq 'resume' } @{ $c->{log} }); $c->{log} = []; $n }
sub deliver { while (my $n = shift @queue) { my $r = bless { client => $n->[0] }, 'Slim::Control::Request';
	$n->[1][0] eq 'client' && $_->[1][1][0] eq $n->[1][1] && $_->[0]->($r) for @subs } }
sub answers { while (my $s = shift @Slim::Player::Song::waiting) { $s->() } }
sub wait30 { my @due = @timers; @timers = (); $_->[2]->($_->[0]) for @due }

# A room in the middle of a track, as TrmCast reports it.
sub playing {
	my ($model) = @_;
	my $c = Room->new($model . ++$main::n, $model);
	$c->controller->play(0);
	$c->controller->playerTrackStarted($c);
	starts($c);
	return $c;
}
sub endOfTrack { my $c = shift; $c->controller->playerReadyToStream($c); answers(); $c->controller->playerStopped($c); answers() }
sub disconnect {
	my $c = shift;
	$c->{disconnected} = 1;
	Slim::Control::Request::notifyFromArray($c, ['client', 'disconnect']);
	$c->controller->playerInactive($c) unless $c->controller->onlyActivePlayer($c);
	Slim::Networking::Slimproto::persistPlaybackStateForPowerOff($c);
	deliver();
}
# The daemon tells Lyrion whether it is the same process that comes back (1) or a new one (0).
our $same = 0;
sub back { my $c = shift; $c->reconnect('', 1, 1, $same, 0); $c->{disconnected} = 0; answers(); deliver() }

my %case = (
	'track ends during a pause' => sub {
		my $c = playing(shift); $c->controller->pause; starts($c); endOfTrack($c); starts($c) },
	'track ends during a pause, next track found later' => sub {
		my $c = playing(shift); $c->controller->pause; starts($c);
		local $Slim::Player::Song::later = 1; endOfTrack($c); answers(); starts($c) },
	'only the end of the stream is reported during a pause' => sub {
		my $c = playing(shift); $c->controller->pause; starts($c); $c->controller->playerReadyToStream($c); starts($c) },
	'the queue is changed during a pause' => sub {
		my $c = playing(shift); $c->controller->pause; starts($c); $c->controller->flush; answers(); starts($c) },
	'server restarted, the old mark says it was playing' => sub {
		my $c = Room->new(($_[0]) . ++$main::n, $_[0]); $prefs{ $c->id }{playingAtPowerOff} = 1;
		$c->reconnect('', 1, 1, undef, undef); starts($c) },
	'power turned off and on while playing' => sub {
		my $c = playing(shift); $c->power(0); starts($c); $c->power(1); starts($c) },
	'gone for a long time while playing' => sub {
		my $c = playing(shift); disconnect($c); wait30(); starts($c); back($c); starts($c) },
	'gone for a long time while the next track was loading' => sub {
		my $c = playing(shift); $c->controller->play(1); disconnect($c); wait30(); starts($c); back($c); starts($c) },
	'gone for a long time from a group that plays' => sub {
		my ($c, $other) = (playing(shift), Room->new('Touch' . ++$main::n, 'Touch'));
		sync($c, $other); disconnect($c); wait30(); starts($c); back($c);
		$main::others = $other->controller->isPlaying; starts($c) },
	'gone and back during a pause' => sub {
		my $c = playing(shift); $c->controller->pause; disconnect($c); starts($c); back($c); starts($c) },
);
# Put a player in the group of another one, as Lyrion does it.
sub sync {
	my ($c, $other) = @_;
	my $ctl = $c->controller;
	push @{ $ctl->{allPlayers} }, $other; push @{ $ctl->{players} }, $other;
	$other->{controller} = $ctl; $ctl->{masterId} = $other->id;
}

# Without the lock most of these start music. That shows that the test finds what it should.
my %before = map { $_ => $case{$_}->('TrmCast') } keys %case;
my $loud = grep { $_ } values %before;
note(sprintf '%-55s %s', $_, $before{$_} ? 'STARTS without the lock' : 'silent also without the lock') for sort keys %before;
cmp_ok($loud, '>=', 7, "without the lock $loud of " . keys(%case) . ' cases start music');
my %touch = map { $_ => $case{$_}->('Touch') } keys %case;

require "$FindBin::Bin/../../Plugin/TrmCast/Silence.pm";

if ($child eq 'missing') {
	no strict 'refs'; undef *{'Slim::Player::Player::resumeOnPower'};
}
ok(Plugins::TrmCast::Silence::install(), 'the lock is installed');
@timers = ();

for (sort keys %case) {
	$main::others = 1;
	is($case{$_}->('TrmCast'), 0, "silent: $_");
	ok($main::others, '  and the others in the group play on') if /group/;
}
is($case{$_}->('Touch'), $touch{$_}, "unchanged for a Touch: $_") for sort keys %case;
{
	local $same = 1;
	is($case{$_}->('TrmCast'), 0, "silent, same process comes back: $_") for grep { /gone/ } sort keys %case;
	my $c = playing('TrmCast'); disconnect($c); starts($c); back($c);
	ok($c->isPlaying && !starts($c), 'same process back after a short break: the music goes on without a restart');
	$c = playing('TrmCast'); $c->controller->pause; disconnect($c); starts($c); back($c);
	ok($c->isPaused, '  and a pause is still a pause');
}

# What people ask for must still work.
my $c = playing('TrmCast');
endOfTrack($c);
is(plays($c), 1, 'the next track follows when a track has ended');
$c = playing('TrmCast'); $c->controller->pause; $c->{log} = []; $c->controller->resume;
is_deeply($c->{log}, ['resume'], 'play after a pause');
$c->controller->playerReadyToStream($c); $c->controller->playerStopped($c);
is(plays($c), 1, '  and the next track after that');
$c = playing('TrmCast'); $c->controller->pause; $c->{log} = []; $c->controller->skip;
is(plays($c), 1, 'next track pressed during a pause');
$c = playing('TrmCast'); $c->controller->pause; endOfTrack($c); starts($c);
ok($c->isPaused, 'still a pause after the lock has been used');
$c->controller->resume;
is_deeply([plays($c), $c->{at}], [1, 42], '  and play goes on from the same place');
$c = playing('TrmCast'); $c->controller->pause; $c->controller->playerTrackStarted($c);
ok($c->isPaused, 'a track reported as started does not end the pause');
$c = playing('TrmCast'); $c->controller->pause; starts($c); $c->controller->flush; answers(); $c->controller->resume;
is_deeply([plays($c), $c->{at}], [1, 42], 'queue changed during a pause: play goes on from the same place');
$c->controller->playerTrackStarted($c); starts($c); endOfTrack($c);
is(plays($c), 1, '  and then comes the next track');
{
	# In a group with a Touch, Lyrion has the next track ready before the pause.
	my ($c, $touch) = (playing('TrmCast'), Room->new('Touch' . ++$main::n, 'Touch'));
	sync($c, $touch);
	my $song = $c->controller->playingSong;
	$touch->controller->playerReadyToStream($touch);
	isnt($c->controller->streamingSong, $song, 'a group has the next track ready');
	$c->controller->pause; starts($_) for $c, $touch;
	$c->controller->flush; answers();
	is(starts($c) + starts($touch), 0, '  the queue is changed during a pause: silent');
	$c->controller->resume;
	is_deeply([plays($c), plays($touch), $c->{at}], [1, 1, 42], '  play: both go on from the same place');
	is($c->controller->playingSong, $song, '  in the same track');
}
$c = playing('TrmCast'); disconnect($c); starts($c); back($c);
is(plays($c), 1, 'a short break in the connection does not stop the music');
wait30(); ok($c->isPlaying, '  and the old timer does nothing');
$c = playing('TrmCast'); $c->power(0); $c->power(1); starts($c); $c->controller->resume;
is(starts($c), 1, 'power off and on, then play: goes on where it was');
is(scalar(grep { /^ERROR/ } @Slim::Utils::Log::lines), 0, 'Lyrion logged no errors') or diag join "\n", @Slim::Utils::Log::lines;

done_testing();
