package Plugins::TrmMobilServer::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;

sub name { 'PLUGIN_TRMMOBILSERVER' }
sub page { 'plugins/TrmMobilServer/settings/basic.html' }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my ($callback, $httpClient, $response) = @rest;
	my $P = 'Plugins::TrmMobilServer::Plugin';

	my $req = defined $response ? eval { $response->request } : undef;
	if (defined $req && !$P->can('_isValidLocalHostHeader')->($req)) {
		$params->{mobil_feil} = 'Avvist ugyldig Host/Origin-header (DNS-rebinding-vern). Åpne Lyrion via serverens LAN-IP.';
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
		for my $act (qw(sperr tillat modus_9000 modus_3483 slett)) {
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
			$params->{mobil_feil} = 'Handling krever HTTP POST.';
			$mutationAllowed = 0;
		} elsif (!$erLan) {
			$params->{mobil_feil} = 'Sikkerhetssperre: QR-paring, innstillinger og nøkkelendring tillates kun direkte fra hjemme-LAN (ikke via tunnel).';
			$mutationAllowed = 0;
		} elsif (!$P->can('verifiserCsrfToken')->($params->{trm_csrf})) {
			$params->{mobil_feil} = 'Ugyldig eller utløpt CSRF-token. Last inn siden på nytt.';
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
				$params->{mobil_melding} = 'Admin-PIN er lagret. Den kreves nå for nye QR-koder og nøkkelendringer.';
			}
			$params->{har_admin_pin} = $P->can('harAdminPin')->();
			$params->{krever_admin_pin} = $P->can('kreverAdminPin')->();
		} elsif ($params->{fjern_admin_pin}) {
			my $feil = $P->can('fjernAdminPin')->($peer, $params->{trm_admin_pin});
			if ($feil) {
				$params->{mobil_feil} = $feil;
			} else {
				$params->{mobil_melding} = 'Admin-PIN er fjernet. Innstillinger på hjemme-LAN krever ikke lenger PIN.';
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
				# --- 1. Andre enheter (Mobil / PC): lagre QR-parametre ---
				if ($params->{qr_form_seen} && ($params->{saveSettings} || $params->{lag_qr})) {
					$P->can('lagreQrPrefs')->({
						lan_host      => $params->{qr_lan_host},
						lan_http_port => $params->{qr_lan_http_port},
						lan_slim_port => $params->{qr_lan_slim_port},
						lan_ssh_port  => $params->{qr_lan_ssh_port},
						ute           => $params->{qr_ute},
						server_key    => $params->{qr_server_key},
					});
					$params->{mobil_melding} = 'Server- og QR-parametre er lagret.' if $params->{saveSettings};
				}

				# --- 2. Enhetshandlinger (Sperr / Tillat / Bytt modus / Slett) ---
				if ($deviceActionKey) {
					my ($d, $act) = @$deviceActionKey;
					my $mac = $d->{mac};
					my $label = "$d->{name} ($d->{sshUser})";
					my ($feil, $okTekst);
					if ($act eq 'sperr') {
						$feil = $P->can('sperrMobil')->($mac);
						$okTekst = "$label: nøkkelen er sperret og aktive tunneler er brutt.";
					} elsif ($act eq 'tillat') {
						$feil = $P->can('tillatMobil')->($mac);
						$okTekst = "$label: nøkkelen er tillatt igjen.";
					} elsif ($act eq 'modus_9000') {
						$feil = $P->can('byttMobilModus')->($mac, '9000');
						$okTekst = "$label: endret til kun fjernkontroll (9000).";
					} elsif ($act eq 'modus_3483') {
						$feil = $P->can('byttMobilModus')->($mac, '3483+9000');
						$okTekst = "$label: endret til fjernkontroll + lokal spiller (3483+9000).";
					} elsif ($act eq 'slett') {
						$feil = $P->can('slettMobil')->($mac);
						$okTekst = "$label: enheten og nøkkelen er slettet.";
					}
					if ($feil) {
						$params->{mobil_feil} = $feil;
					} elsif ($okTekst) {
						$params->{mobil_melding} = $okTekst;
					}
				}

				# --- 3. Lag ny QR-kode (5 min) ---
				my $qrMode = ($params->{qr_mode} // '') eq '3483+9000' ? '3483+9000' : '9000';
				$params->{qr_mode_sel} = $qrMode;

				if ($params->{lag_qr}) {
					my $checkPrefs = $P->can('hentQrPrefs')->();
					my $serverUuid = preferences('server')->get('server_uuid') || '';
					my @mangler;
					push @mangler, 'minst én ute-adresse (vert:port)' unless @{ $checkPrefs->{ute} || [] };
					push @mangler, 'gyldig server-vertsnøkkel (ssh-ed25519)' unless ($checkPrefs->{effective_key} // '') =~ /^ssh-ed25519\s+[A-Za-z0-9+\/=]+/;
					push @mangler, 'server_uuid i Lyrion' unless length($serverUuid) > 0;

					if (@mangler) {
						$params->{mobil_feil} = 'Kan ikke lage QR-kode ennå – mangler: ' . join(', ', @mangler) . '.';
					} else {
						my ($token, $expires) = $P->can('opprettQrToken')->($qrMode);
						$params->{qr_json}       = $P->can('qrJson')->($token);
						$params->{qr_mode_used}  = $qrMode;
						$params->{qr_expires_in} = $expires - time();
						$params->{mobil_melding} = 'Ny QR-kode er klar (gyldig i 5 minutter for én registrering på hjemme-LAN).';
					}
				}
			}
		}
	}

	my $qrMode = ($params->{qr_mode} // '') eq '3483+9000' ? '3483+9000' : '9000';
	$params->{qr_mode_sel} //= $qrMode;
	$params->{trm_csrf} = $erLan ? $P->can('hentCsrfToken')->() : '';

	my $qrPrefs = $P->can('hentQrPrefs')->();
	$params->{qr_prefs}      = $qrPrefs;
	$params->{qr_ute_text}   = join("\n", @{ $qrPrefs->{ute} || [] });
	$params->{mobil_rows}    = $P->can('mobilEnheter')->();

	return $class->SUPER::handler($client, $params, @rest);
}

1;
