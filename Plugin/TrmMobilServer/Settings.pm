package Plugins::TrmMobilServer::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub name { 'PLUGIN_TRMMOBILSERVER' }
sub page { 'plugins/TrmMobilServer/settings/basic.html' }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $P = 'Plugins::TrmMobilServer::Plugin';

	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !$P->can('_isValidLocalHostHeader')->($req)) {
		$params->{mobil_feil} = _tr($client, 'PLUGIN_TRMMOBILSERVER_ERR_INVALID_HOST_WEB');
		$params->{er_lan_klient} = 0;
		$params->{har_admin_pin} = $P->can('harAdminPin')->();
		$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();
		$params->{qr_prefs} = {};
		$params->{qr_ute_text} = '';
		$params->{mobil_rows} = [];
		return $class->SUPER::handler($client, $params, @rest);
	}

	my $peer = defined $httpClient ? $P->can('_extractHttpPeerIp')->($httpClient) : '';
	my $erLan = $P->can('_isLanPeer')->($peer) ? 1 : 0;
	my $erPost = (defined $req && uc($req->method // '') eq 'POST') ? 1 : 0;

	$params->{er_lan_klient} = $erLan;
	$params->{har_admin_pin} = $P->can('harAdminPin')->();
	$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();

	my $mobilListe = $P->can('mobilEnheter')->();
	my $deviceActionKey;
	for my $d (@$mobilListe) {
		my $k = $d->{key};
		for my $act (qw(sperr tillat modus_9000 modus_3483 tilgang_fri tilgang_begrenset slett)) {
			if ($params->{"m_${k}_${act}"}) {
				$deviceActionKey = [$d, $act];
				last;
			}
		}
		last if $deviceActionKey;
	}

	my $wantsMutation = (
		$params->{sett_admin_pin}
		|| $params->{fjern_admin_pin}
		|| $params->{lag_qr}
		|| ($params->{qr_form_seen} && $params->{saveSettings})
		|| defined $deviceActionKey
	) ? 1 : 0;

	my $mutationAllowed = 1;
	if ($wantsMutation) {
		if (!$erPost) {
			$params->{mobil_feil} = _tr($client, 'PLUGIN_TRMMOBILSERVER_ERR_ACTION_POST');
			$mutationAllowed = 0;
		} elsif (!$erLan) {
			$params->{mobil_feil} = _tr($client, 'PLUGIN_TRMMOBILSERVER_ERR_SECURITY_LAN_ONLY');
			$mutationAllowed = 0;
		} elsif (!$P->can('verifiserCsrfToken')->($params->{trm_csrf})) {
			$params->{mobil_feil} = _tr($client, 'PLUGIN_TRMMOBILSERVER_ERR_CSRF_INVALID');
			$mutationAllowed = 0;
		}
	}

	if ($wantsMutation && $mutationAllowed) {
		if ($params->{sett_admin_pin}) {
			my $feil = $P->can('settAdminPin')->(
				$peer,
				$params->{ny_admin_pin},
				$params->{gjenta_admin_pin},
				$params->{trm_admin_pin},
			);
			if ($feil) {
				$params->{mobil_feil} = $feil;
			} else {
				$params->{mobil_melding} = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_PIN_SAVED');
			}
			$params->{har_admin_pin} = $P->can('harAdminPin')->();
			$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();
		} elsif ($params->{fjern_admin_pin}) {
			my $feil = $P->can('fjernAdminPin')->($peer, $params->{trm_admin_pin});
			if ($feil) {
				$params->{mobil_feil} = $feil;
			} else {
				$params->{mobil_melding} = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_PIN_REMOVED');
			}
			$params->{har_admin_pin} = $P->can('harAdminPin')->();
			$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();
		}

		if (!$params->{sett_admin_pin} && !$params->{fjern_admin_pin}) {
			my $pinOk = 1;
			if ($P->can('kreverAdminPin')->()) {
				my ($ok, $pinFeil) = $P->can('verifiserAdminPin')->($peer, $params->{trm_admin_pin});
				if (!$ok) {
					$params->{mobil_feil} = $pinFeil;
					$pinOk = 0;
				}
			}

			if ($pinOk) {
				# --- 1. Andre enheter (Mobil / PC): lagre QR-parametre og enhetsgrupper ---
				if ($params->{qr_form_seen} && ($params->{saveSettings} || $params->{lag_qr} || defined $deviceActionKey)) {
					my %gmap;
					for my $d (@$mobilListe) {
						my $k = $d->{key};
						next unless defined $params->{"m_${k}_gseen"};
						$gmap{$d->{mac}} = $params->{"m_${k}_group"};
					}
					$P->can('lagreMobilGrupper')->(\%gmap) if %gmap;
				}
				if ($params->{qr_form_seen} && ($params->{saveSettings} || $params->{lag_qr})) {
					$P->can('lagreQrPrefs')->({
						lan_host      => $params->{qr_lan_host},
						lan_http_port => $params->{qr_lan_http_port},
						lan_slim_port => $params->{qr_lan_slim_port},
						lan_ssh_port  => $params->{qr_lan_ssh_port},
						ute           => $params->{qr_ute},
						server_key    => $params->{qr_server_key},
					});
					$params->{mobil_melding} = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_QR_PREFS_SAVED') if $params->{saveSettings};
				}

				# --- 2. Enhetshandlinger (Sperr / Tillat / Bytt modus / Tilgang / Slett) ---
				if ($deviceActionKey) {
					my ($d, $act) = @$deviceActionKey;
					my $mac = $d->{mac};
					my $label = "$d->{name} ($d->{sshUser})";
					my ($feil, $okTekst);
					if ($act eq 'sperr') {
						$feil = $P->can('sperrMobil')->($mac);
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_KEY_BLOCKED', $label);
					} elsif ($act eq 'tillat') {
						$feil = $P->can('tillatMobil')->($mac);
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_KEY_UNBLOCKED', $label);
					} elsif ($act eq 'modus_9000') {
						$feil = $P->can('byttMobilModus')->($mac, '9000');
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_MODE_9000', $label);
					} elsif ($act eq 'modus_3483') {
						$feil = $P->can('byttMobilModus')->($mac, '3483+9000');
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_MODE_3483', $label);
					} elsif ($act eq 'tilgang_fri') {
						$feil = $P->can('byttMobilTilgang')->($mac, 'free');
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_ACCESS_FREE', $label);
					} elsif ($act eq 'tilgang_begrenset') {
						$feil = $P->can('byttMobilTilgang')->($mac, 'restricted');
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_ACCESS_RESTRICTED', $label);
					} elsif ($act eq 'slett') {
						$feil = $P->can('slettMobil')->($mac);
						$okTekst = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_DEVICE_DELETED', $label);
					}
					if ($feil) {
						$params->{mobil_feil} = $feil;
					} elsif ($okTekst) {
						$params->{mobil_melding} = $okTekst;
					}
				}

				# --- 3. Lag ny QR-kode (5 min) ---
				my $qrMode   = ($params->{qr_mode} // '') eq '3483+9000' ? '3483+9000' : '9000';
				my $qrAccess = ($params->{qr_access} // '') eq 'restricted' ? 'restricted' : 'free';
				my $qrGroup  = $P->can('_cleanGroup')->($params->{qr_group});
				$params->{qr_mode_sel}   = $qrMode;
				$params->{qr_access_sel} = $qrAccess;
				$params->{qr_group_val}  = $qrGroup;

				if ($params->{lag_qr}) {
					my $checkPrefs = $P->can('hentQrPrefs')->();
					my $serverUuid = preferences('server')->get('server_uuid') || '';
					my @mangler;
					push @mangler, _tr($client, 'PLUGIN_TRMMOBILSERVER_MISSING_EXT_ADDR') unless @{ $checkPrefs->{ute} || [] };
					push @mangler, _tr($client, 'PLUGIN_TRMMOBILSERVER_MISSING_HOST_KEY') unless ($checkPrefs->{effective_key} // '') =~ /^ssh-ed25519\s+[A-Za-z0-9+\/=]+/;
					push @mangler, _tr($client, 'PLUGIN_TRMMOBILSERVER_MISSING_SERVER_UUID') unless length($serverUuid) > 0;

					if (@mangler) {
						$params->{mobil_feil} = _tr($client, 'PLUGIN_TRMMOBILSERVER_ERR_QR_MISSING', join(', ', @mangler));
					} else {
						my ($token, $expires) = $P->can('opprettQrToken')->($qrMode, $qrAccess, $qrGroup);
						$params->{qr_json}        = $P->can('qrJson')->($token);
						$params->{qr_mode_used}   = $qrMode;
						$params->{qr_access_used} = $qrAccess;
						$params->{qr_expires_in}  = $expires - time();
						$params->{mobil_melding}  = _tr($client, 'PLUGIN_TRMMOBILSERVER_MSG_QR_READY');
					}
				}
			}
		}
	}

	my $qrMode   = ($params->{qr_mode} // '') eq '3483+9000' ? '3483+9000' : '9000';
	my $qrAccess = ($params->{qr_access} // '') eq 'restricted' ? 'restricted' : 'free';
	$params->{qr_mode_sel}   //= $qrMode;
	$params->{qr_access_sel} //= $qrAccess;
	$params->{qr_group_val}  //= $P->can('_cleanGroup')->($params->{qr_group});
	$params->{trm_csrf} = $erLan ? $P->can('hentCsrfToken')->() : '';

	my $qrPrefs = $P->can('hentQrPrefs')->();
	$params->{qr_prefs}      = $qrPrefs;
	$params->{qr_ute_text}   = join("\n", @{ $qrPrefs->{ute} || [] });
	$params->{mobil_rows}    = $P->can('mobilEnheter')->();

	return $class->SUPER::handler($client, $params, @rest);
}

1;
