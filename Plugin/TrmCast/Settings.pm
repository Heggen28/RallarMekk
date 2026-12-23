package Plugins::TrmCast::Settings;

use strict;
use warnings;
use utf8;

use base qw(Slim::Web::Settings);
use Digest::SHA ();
use File::Spec::Functions qw(catfile);
use JSON::XS ();
use Time::HiRes ();

use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::OSDetect;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);

use Plugins::TrmCast::Daemon;

my $prefs = preferences('plugin.trmcast');
my $log   = logger('plugin.trmcast');

my $csrfToken = '';

sub _csrf {
	if (!length $csrfToken) {
		my $seed = join(':', Time::HiRes::time(), $$, rand(), rand());
		$csrfToken = substr(Digest::SHA::hmac_sha256_hex($seed, 'TRMCAST-CSRF'), 0, 32);
	}
	return $csrfToken;
}

sub _normalizeUDN {
	my ($u) = @_;
	$u = lc($u // '');
	$u =~ s/-//g;
	$u =~ s/^\s+|\s+$//g;
	return $u;
}

sub _normalizeAudioMode {
	my ($m) = @_;
	$m = lc($m // '');
	return 'mp3'    if $m eq 'mp3';
	return 'flac48' if $m eq 'flac48';
	return 'auto';
}

sub _forgetLmsClient {
	my ($mac) = @_;
	return unless defined $mac && length $mac;
	eval {
		my $c = Slim::Player::Client::getClient(lc($mac));
		$c->forgetClient() if $c && $c->can('forgetClient');
	};
}

sub name { 'PLUGIN_TRMCAST' }

sub page { 'plugins/TrmCast/settings/basic.html' }

sub handler {
	my ($class, $client, $params) = @_;

	my $cfg    = Plugins::TrmCast::Daemon->readConfig;
	my $status = Plugins::TrmCast::Daemon->readStatus;
	my $msg    = '';

	$cfg->{ignored_udns} = [] unless ref($cfg->{ignored_udns}) eq 'ARRAY';
	my %ignoredSet = map { _normalizeUDN($_) => 1 } @{ $cfg->{ignored_udns} };

	my %statusByNorm;
	for my $sd (@{ $status->{devices} || [] }) {
		next unless ref($sd) eq 'HASH' && $sd->{udn};
		$statusByNorm{ _normalizeUDN($sd->{udn}) } = $sd;
	}

	my $deleteNorm   = _findActionParam($params, 'delete_dev_');
	my $unignoreNorm = _findActionParam($params, 'unignore_dev_');
	my $isPost = $params->{saveSettings} || $params->{importCastBridge} || $params->{restartDaemon}
		|| $params->{purgeOffline} || length($deleteNorm) || length($unignoreNorm);

	if ($isPost) {
		my $tok = $params->{trmcast_csrf} // '';
		if ($tok ne _csrf()) {
			$msg = cstring($client, 'PLUGIN_TRMCAST_MSG_CSRF_INVALID');
		} elsif ($params->{restartDaemon}) {
			Plugins::TrmCast::Daemon->restart;
			$msg = cstring($client, 'PLUGIN_TRMCAST_MSG_RESTARTED');
		} elsif (length $deleteNorm) {
			my $sd = $statusByNorm{$deleteNorm};
			my $isLiveOnWifi = ($sd && ($sd->{health_state} || 'offline') ne 'offline') ? 1 : 0;
			my @kept;
			my $removedMac = $sd ? ($sd->{mac} || '') : '';
			for my $d (@{ $cfg->{devices} || [] }) {
				next unless ref($d) eq 'HASH' && $d->{udn};
				if (_normalizeUDN($d->{udn}) eq $deleteNorm) {
					$removedMac ||= $d->{mac} || '';
					next;
				}
				push @kept, $d;
			}
			$cfg->{devices} = \@kept;
			_forgetLmsClient($removedMac);
			if ($isLiveOnWifi) {
				$ignoredSet{$deleteNorm} = 1;
				$cfg->{ignored_udns} = [ sort keys %ignoredSet ];
				$msg = cstring($client, 'PLUGIN_TRMCAST_MSG_REMOVED_HIDDEN');
			} else {
				delete $ignoredSet{$deleteNorm};
				$cfg->{ignored_udns} = [ sort keys %ignoredSet ];
				$msg = cstring($client, 'PLUGIN_TRMCAST_MSG_REMOVED_PERM');
			}
			eval { Plugins::TrmCast::Daemon->writeConfigAtomic($cfg) };
			$msg = sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_REMOVE_ERR'), $@) if $@;
		} elsif (length $unignoreNorm) {
			delete $ignoredSet{$unignoreNorm};
			$cfg->{ignored_udns} = [ sort keys %ignoredSet ];
			eval { Plugins::TrmCast::Daemon->writeConfigAtomic($cfg) };
			$msg = $@
				? sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_RESTORE_ERR'), $@)
				: cstring($client, 'PLUGIN_TRMCAST_MSG_RESTORED');
		} elsif ($params->{purgeOffline}) {
			my @kept;
			my $removed = 0;
			for my $d (@{ $cfg->{devices} || [] }) {
				next unless ref($d) eq 'HASH' && $d->{udn};
				my $n  = _normalizeUDN($d->{udn});
				my $sd = $statusByNorm{$n};
				my $offline = (!$sd || ($sd->{health_state} || 'offline') eq 'offline') ? 1 : 0;
				if ($offline && !$d->{enabled}) {
					delete $statusByNorm{$n};
					_forgetLmsClient($d->{mac});
					$removed++;
					next;
				}
				push @kept, $d;
			}
			$cfg->{devices} = \@kept;
			eval { Plugins::TrmCast::Daemon->writeConfigAtomic($cfg) };
			$msg = $@
				? sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_PURGE_ERR'), $@)
				: sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_PURGED'), $removed);
		} elsif ($params->{importCastBridge}) {
			my $count = _importLiveMacsFromCastBridgeXML($cfg, \%statusByNorm, \%ignoredSet);
			eval { Plugins::TrmCast::Daemon->writeConfigAtomic($cfg) };
			$msg = $@
				? sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_IMPORT_ERR'), $@)
				: sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_IMPORTED'), $count);
		} else {
			my $autorun = $params->{autorun} ? 1 : 0;
			my $httpPort = int($params->{http_port} || 49200);
			$httpPort = 49200 if $httpPort < 1024 || $httpPort > 65535;
			my $idleSec = int($params->{idle_disconnect_sec} || 45);
			$idleSec = 10 if $idleSec < 10;
			$idleSec = 3600 if $idleSec > 3600;
			my $volMode = ($params->{volume_mode} || '') eq 'lms_only' ? 'lms_only' : 'bidirectional';
			my $stopRecv = $params->{stop_receiver_on_stop} ? 1 : 0;

			my $portChanged = ($httpPort != int($cfg->{http_port} || 49200));

			$prefs->set('autorun', $autorun);
			$prefs->set('http_port', $httpPort);
			$prefs->set('idle_disconnect_sec', $idleSec);
			$prefs->set('volume_mode', $volMode);
			$prefs->set('stop_receiver_on_stop', $stopRecv);

			$cfg->{http_port}             = $httpPort;
			$cfg->{idle_disconnect_sec}   = $idleSec;
			$cfg->{volume_mode}           = $volMode;
			$cfg->{stop_receiver_on_stop} = $stopRecv ? JSON::XS::true : JSON::XS::false;
			# Keep bind_ip empty unless explicitly configured in prefs so network changes work dynamically.
			$cfg->{bind_ip}               = ($prefs->get('bind_ip') || '') unless defined $cfg->{bind_ip};

			my %byNorm;
			for my $d (@{ $cfg->{devices} || [] }) {
				next unless ref($d) eq 'HASH' && $d->{udn};
				my $n = _normalizeUDN($d->{udn});
				next if $ignoredSet{$n};
				$byNorm{$n} = $d;
			}
			for my $n (keys %statusByNorm) {
				next if $ignoredSet{$n};
				my $sd = $statusByNorm{$n};
				$byNorm{$n} ||= {
					udn             => $sd->{udn},
					name            => $sd->{friendly_name} || $sd->{udn},
					friendly_name   => $sd->{friendly_name} || $sd->{udn},
					model           => $sd->{model} || '',
					mac             => $sd->{mac} || '',
					enabled         => JSON::XS::false,
					audio_mode      => 'auto',
					max_sample_rate => 96000,
				};
				if ($sd->{ip}) {
					$byNorm{$n}{last_ip}   = $sd->{ip};
					$byNorm{$n}{last_port} = int($sd->{port} || 8009);
				}
			}

			my @updated;
			for my $n (sort keys %byNorm) {
				my $d    = $byNorm{$n};
				my $en   = $params->{"dev_enabled_$n"} ? JSON::XS::true : JSON::XS::false;
				my $nm   = $params->{"dev_name_$n"};
				my $mode = _normalizeAudioMode($params->{"dev_audiomode_$n"} // $d->{audio_mode});
				$d->{name}            = $nm if defined $nm && length $nm;
				$d->{enabled}         = $en;
				$d->{audio_mode}      = $mode;
				$d->{max_sample_rate} = ($mode eq 'auto') ? 96000 : 48000;
				if (defined $params->{"dev_follow_$n"}) {
					my $mac = lc($params->{"dev_follow_$n"});
					if ($mac =~ /^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$/ && $mac ne lc($d->{mac} || '')) {
						$d->{follow} = $mac;
					} else {
						delete $d->{follow};
					}
				}
				push @updated, $d;
			}
			$cfg->{devices} = \@updated;

			eval { Plugins::TrmCast::Daemon->writeConfigAtomic($cfg) };
			if ($@) {
				$msg = sprintf(cstring($client, 'PLUGIN_TRMCAST_MSG_SAVE_ERR'), $@);
			} else {
				if (!$autorun) {
					Plugins::TrmCast::Daemon->stop;
				} elsif (!Plugins::TrmCast::Daemon->alive || $portChanged) {
					Plugins::TrmCast::Daemon->restart;
				}
				$msg = cstring($client, 'PLUGIN_TRMCAST_MSG_SAVED');
			}
		}
	}

	my %seen;
	my @rows;
	my @ignoredRows;
	for my $d (@{ $cfg->{devices} || [] }) {
		next unless ref($d) eq 'HASH' && $d->{udn};
		my $n = _normalizeUDN($d->{udn});
		next if $ignoredSet{$n};
		$seen{$n} = 1;
		push @rows, _row($client, $n, $d, $statusByNorm{$n} || {});
	}
	for my $n (sort keys %statusByNorm) {
		my $sd = $statusByNorm{$n};
		if ($ignoredSet{$n}) {
			push @ignoredRows, {
				norm  => $n,
				name  => $sd->{friendly_name} || $sd->{udn},
				model => $sd->{model} || '',
			};
			next;
		}
		next if $seen{$n};
		push @rows, _row($client, $n, {
			udn           => $sd->{udn},
			name          => $sd->{friendly_name} || $sd->{udn},
			friendly_name => $sd->{friendly_name} || $sd->{udn},
			model         => $sd->{model} || '',
			mac           => $sd->{mac} || '',
			audio_mode    => 'auto',
			enabled       => 0,
		}, $sd);
	}
	@rows = sort { ($b->{enabled} <=> $a->{enabled}) || (lc($a->{name}) cmp lc($b->{name})) } @rows;

	# Players a screen can follow. A chosen player stays in the list while Lyrion does not know it.
	my %playerName = map { lc($_->id) => ($_->name || $_->id) } Slim::Player::Client::clients();
	for my $row (@rows) {
		next unless $row->{has_screen} || length $row->{follow};
		my %names = %playerName;
		$names{ $row->{follow} } ||= $row->{follow} if length $row->{follow};
		delete $names{ lc($row->{mac}) };
		$row->{players} = [ map { { mac => $_, name => $names{$_} } }
			sort { lc($names{$a}) cmp lc($names{$b}) || $a cmp $b } keys %names ];
	}

	my $supported = Plugins::TrmCast::Daemon::isPlatformSupported();
	$params->{trmcast_csrf}          = _csrf();
	$params->{trmcast_msg}           = $msg;
	$params->{running}               = Plugins::TrmCast::Daemon->alive;
	$params->{unsupported_msg}       = $supported ? '' : sprintf(cstring($client, 'PLUGIN_TRMCAST_UNSUPPORTED_PLATFORM'), Plugins::TrmCast::Daemon::platformLabel());
	$params->{binary}                = $supported ? (Plugins::TrmCast::Daemon->binaryPath || Plugins::TrmCast::Daemon->binaryName) : '-';
	$params->{autorun}               = $prefs->get('autorun') ? 1 : 0;
	$params->{http_port}             = int($cfg->{http_port} || 49200);
	$params->{idle_disconnect_sec}   = int($cfg->{idle_disconnect_sec} || 45);
	$params->{volume_mode}           = $cfg->{volume_mode} || 'bidirectional';
	$params->{stop_receiver_on_stop} = $cfg->{stop_receiver_on_stop} ? 1 : 0;
	$params->{device_rows}           = \@rows;
	$params->{ignored_rows}          = \@ignoredRows;
	$params->{ignored_count}         = scalar(@ignoredRows);
	$params->{has_castbridge_xml}    = -f catfile(Slim::Utils::OSDetect::dirsFor('prefs'), 'castbridge.xml') ? 1 : 0;

	my $lameOK = Plugins::TrmCast::Daemon->lameAvailable;
	$params->{lame_missing}          = (grep { $_->{enabled} && $_->{audio_mode} eq 'mp3' } @rows) && !$lameOK ? 1 : 0;
	$params->{lame_not_installed}    = !$lameOK ? 1 : 0;

	return $class->SUPER::handler($client, $params);
}

sub _findActionParam {
	my ($params, $prefix) = @_;
	for my $k (keys %$params) {
		if (index($k, $prefix) == 0 && $params->{$k}) {
			return substr($k, length($prefix));
		}
	}
	return '';
}

sub _row {
	my ($client, $norm, $d, $sd) = @_;
	my $hs    = $sd->{health_state} || 'offline';
	my $label = cstring($client, 'PLUGIN_TRMCAST_HEALTH_OFFLINE');
	if ($hs eq 'ready') {
		$label = sprintf(cstring($client, 'PLUGIN_TRMCAST_HEALTH_READY'), int($sd->{port} || 8009));
	} elsif ($hs eq 'port_wedged') {
		$label = cstring($client, 'PLUGIN_TRMCAST_HEALTH_WEDGED');
	}
	return {
		norm          => $norm,
		udn           => $d->{udn},
		name          => $d->{name} || $d->{friendly_name} || $d->{udn},
		friendly_name => $d->{friendly_name} || $sd->{friendly_name} || '',
		model         => $sd->{model} || $d->{model} || '',
		mac           => $d->{mac} || $sd->{mac} || '',
		ip_port       => $sd->{ip} ? ($sd->{ip} . ':' . ($sd->{port} || 8009)) : '-',
		enabled       => $d->{enabled} ? 1 : 0,
		audio_mode    => _normalizeAudioMode($d->{audio_mode} // $sd->{audio_mode}),
		health_state  => $hs,
		health_label  => $label,
		tls_active    => $sd->{tls_active} ? 1 : 0,
		cast_state    => $sd->{cast_state} || 'IDLE',
		has_screen    => $sd->{has_screen} ? 1 : 0,
		follow        => lc($d->{follow} // ''),
	};
}

# The audio format is stored in <mode> ("mp3:320,r:-48000", "flc:5,r:-48000", "thru"), with
# <codecs> and <sample_rate> as further limits. A device without a value of its own uses <common>.
sub _detectCastBridgeAudioMode {
	my ($blk, $common) = @_;
	my %v;
	for my $tag (qw(mode codecs sample_rate)) {
		for my $src ($blk, $common) {
			next if defined $v{$tag} && length $v{$tag};
			($v{$tag}) = ($src // '') =~ m{<$tag>\s*([^<]*?)\s*</$tag>}i;
		}
		$v{$tag} //= '';
	}

	my $mp3Only = $v{codecs} =~ /\bmp3\b/i && $v{codecs} !~ /\bflc\b/i;
	return ('mp3', 48000) if $v{mode} =~ /^mp3\b/i || $mp3Only;

	my @rates = grep { $_ > 0 } ($v{mode} =~ /\br:-?(\d+)/i, $v{sample_rate} =~ /^(\d+)/);
	return ('flac48', 48000) if grep { $_ <= 48000 } @rates;
	return ('auto', 96000);
}

sub _xmlUnescape {
	my ($s) = @_;
	return $s unless defined $s;
	my %named = (lt => '<', gt => '>', quot => '"', apos => "'", amp => '&');
	$s =~ s/&(?:#x([0-9a-f]+)|#(\d+)|(lt|gt|quot|apos|amp));/defined $1 ? chr(hex $1) : defined $2 ? chr($2) : $named{lc $3}/gie;
	return $s;
}

# Only import MAC/name/audio_mode for devices actually discovered live on Wi-Fi now — never drag in dead ghost duplicates!
sub _importLiveMacsFromCastBridgeXML {
	my ($cfg, $statusByNorm, $ignoredSet) = @_;
	my $file = catfile(Slim::Utils::OSDetect::dirsFor('prefs'), 'castbridge.xml');
	return 0 unless -f $file;
	open my $fh, '<:encoding(UTF-8)', $file or return 0;
	local $/;
	my $raw = <$fh>;
	close $fh;

	my ($common) = $raw =~ m{<common>(.*?)</common>}s;

	my %existing;
	for my $d (@{ $cfg->{devices} || [] }) {
		$existing{ _normalizeUDN($d->{udn}) } = $d if ref($d) eq 'HASH' && $d->{udn};
	}

	my $matched = 0;
	while ($raw =~ m{<device>(.*?)</device>}sg) {
		my $blk = $1;
		my ($udn)  = $blk =~ m{<udn>([^<]+)</udn>};
		my ($mac)  = $blk =~ m{<mac>([^<]+)</mac>};
		my ($name) = $blk =~ m{<name>([^<]+)</name>};
		my ($fn)   = $blk =~ m{<friendly_name>([^<]+)</friendly_name>};
		next unless $udn;
		$_ = _xmlUnescape($_) for $name, $fn;
		my $n = _normalizeUDN($udn);
		next if $ignoredSet->{$n};
		my $live = $statusByNorm->{$n};
		next unless $live; # Skip dead/reset ghost entries from castbridge.xml!

		my ($audioMode, $maxSR) = _detectCastBridgeAudioMode($blk, $common);

		if ($existing{$n}) {
			$existing{$n}{mac}             = lc($mac) if $mac;
			$existing{$n}{name}            = $name    if $name;
			$existing{$n}{audio_mode}      = $audioMode;
			$existing{$n}{max_sample_rate} = $maxSR;
		} else {
			push @{ $cfg->{devices} }, {
				udn             => $live->{udn} || $udn,
				name            => $name || $live->{friendly_name} || $fn || $udn,
				friendly_name   => $live->{friendly_name} || $fn || $name || $udn,
				model           => $live->{model} || '',
				mac             => lc($mac || $live->{mac} || ''),
				last_ip         => $live->{ip} || '',
				last_port       => int($live->{port} || 8009),
				enabled         => JSON::XS::false,
				audio_mode      => $audioMode,
				max_sample_rate => $maxSR,
			};
			$existing{$n} = $cfg->{devices}[-1];
		}
		$matched++;
	}
	return $matched;
}

1;
