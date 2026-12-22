package Plugins::Bilderamme::Album;

# Leser et delt Google Photos-album. Ingen Lyrion-avhengigheter, så den kan prøves på PC.
# Googles side er ikke et offisielt grensesnitt og kan endre seg.

use strict;
use warnings;

my $J = eval { require JSON::XS; JSON::XS->new->utf8->allow_nonref }
	|| do { require JSON::PP; JSON::PP->new->utf8->allow_nonref };

# den indre teksten er alt tegn, ikke byte (viktig for æ, ø og å)
my $T = ref($J)->new->allow_nonref;

my $VIDEO = '76647426';    # finnes bare på video (og levende bilder)

our $RPC = 'https://photos.google.com/u/0/_/PhotosUi/data/batchexecute';

sub validUrl {
	my $u = shift;
	return defined $u && $u =~ m{^https://(?:photos\.app\.goo\.gl/[A-Za-z0-9_-]+(?:\?[A-Za-z0-9_=&%-]*)?|photos\.google\.com/share/[A-Za-z0-9_-]+\?(?:[A-Za-z0-9_=&%-]*&)?key=[A-Za-z0-9_-]+(?:&[A-Za-z0-9_=&%-]*)?)$};
}

# (albumnøkkel, tilgangsnøkkel)
sub albumKeys {
	my ($html, $finalUrl) = @_;
	$html //= '';
	if ($html =~ /snAcKc[^}]*?request:\s*\[\s*"([A-Za-z0-9_-]+)"\s*,\s*null\s*,\s*null\s*,\s*"([A-Za-z0-9_-]+)"/s) {
		return ($1, $2);
	}
	if ($html =~ /"snAcKc"\s*,\s*"\[\s*\\?"([A-Za-z0-9_-]+)\\?"\s*,\s*null\s*,\s*null\s*,\s*\\?"([A-Za-z0-9_-]+)\\?"/s) {
		return ($1, $2);
	}
	for my $cand ($finalUrl, $html) {
		next unless defined $cand && length $cand;
		if ($cand =~ m{photos\.google\.com/share/([A-Za-z0-9_-]+)\?(?:[^"'\s<>]*?(?:&|&amp;))?key=([A-Za-z0-9_-]+)}) {
			return ($1, $2);
		}
	}
	return ();
}

# (adresse, skjemainnhold) for én side
sub pageRequest {
	my ($album, $auth, $page) = @_;
	my $inner = $J->encode([$album, $page, undef, $auth]);
	my $env   = $J->encode([[['snAcKc', $inner, undef, 'generic']]]);
	$env =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord $1)/ge;
	return ("$RPC?rpcids=snAcKc&source-path=/share/$album", "f.req=$env");
}

# ([{id,url,w,h}, ...], neste side). Dør hvis svaret ikke kan leses.
sub parsePage {
	my $body = shift;
	utf8::encode($body) if utf8::is_utf8($body);
	$body =~ s/^\s*\)\]\}'\s*//;
	my @candidates;
	for my $chunk (split /(?:^|\r?\n)\d+\r?\n/, $body) {
		$chunk =~ s/^\s+|\s+$//g;
		push @candidates, $chunk if $chunk =~ /^\[\[/;
	}
	for my $line (split /\r?\n/, $body) {
		push @candidates, $line if $line =~ /^\s*\[\[/;
	}
	my ($e, $fallback);
	for my $cand (@candidates) {
		my $outer = eval { $J->decode($cand) };
		next unless ref($outer) eq 'ARRAY';
		for my $row (@$outer) {
			next unless ref($row) eq 'ARRAY' && ($row->[0] || '') eq 'wrb.fr';
			next unless defined $row->[2] && !ref $row->[2];
			if (($row->[1] || '') eq 'snAcKc') {
				$e = $row;
				last;
			}
			$fallback ||= $row;
		}
		last if $e;
	}
	$e ||= $fallback;
	die "ukjent svar\n" unless $e && defined $e->[2] && !ref $e->[2];
	my $d = $T->decode($e->[2]);
	die "ukjent innhold\n" unless ref $d eq 'ARRAY' && (!defined $d->[1] || ref $d->[1] eq 'ARRAY');

	my @items;
	for my $r (@{ $d->[1] || [] }) {
		next unless ref $r eq 'ARRAY' && ref $r->[1] eq 'ARRAY';
		next if _hasKey($r, 0);
		my ($url, $w, $h) = @{ $r->[1] };
		next unless defined $r->[0] && $r->[0] =~ /^[A-Za-z0-9_-]+$/;
		next unless defined $url && $url =~ m{^https://lh\d+\.(?:googleusercontent|ggpht)\.com/[A-Za-z0-9_/-]+$};
		push @items, { id => $r->[0], url => $url, w => $w || 0, h => $h || 0 };
	}
	my $next = $d->[2];
	return (\@items, defined $next && !ref $next && length $next ? $next : undef);
}

sub _hasKey {
	my ($n, $depth) = @_;
	return 0 if $depth > 6;
	if (ref $n eq 'HASH') {
		return 1 if exists $n->{$VIDEO};
		for (values %$n) { return 1 if _hasKey($_, $depth + 1) }
	}
	elsif (ref $n eq 'ARRAY') {
		for (@$n) { return 1 if _hasKey($_, $depth + 1) }
	}
	return 0;
}

# Liggende bilder fyller skjermen. Stående fyller halve, og vises to og to.
# For stående velger Google utsnittet (-p), så ansikter oftere blir med.
sub imageUrl {
	my $i = shift;
	return $i->{url} . ($i->{w} > $i->{h} ? '=w480-h272-c-rj' : '=w240-h272-p-rj');
}

1;
