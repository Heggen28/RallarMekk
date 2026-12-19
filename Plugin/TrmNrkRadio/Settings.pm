package Plugins::TrmNrkRadio::Settings;

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.trmnrkradio');
my $SLOTS = 20;

sub name  { 'PLUGIN_TRMNRKRADIO' }
sub page  { 'plugins/TrmNrkRadio/settings/basic.html' }
sub prefs { return ($prefs, qw(use_icecast)) }

# Hvert felt sender «type|id|navn», der type er nrk_live (kanal) eller nrk_pod (podkast, serie har id «serie:<id>»).
sub handler {
	my ($class, $client, $params) = @_;
	if ($params->{saveSettings}) {
		$params->{pref_use_icecast} = $params->{pref_use_icecast} ? 1 : 0;
		my (@favs, %seen);
		for my $n (1 .. $SLOTS) {
			my $v = $params->{"fav_$n"} // '';
			my ($kind, $ref, $name) = split /\|/, $v, 3;
			next unless $kind && ($kind eq 'nrk_live' || $kind eq 'nrk_pod') && defined $ref && $ref ne '';
			next if $seen{"$kind|$ref"}++;
			push @favs, { kind => $kind, ref => $ref, name => (defined $name && $name ne '' ? $name : $ref) };
		}
		$prefs->set('favorites', \@favs);
	}
	my @favs = grep { ref($_) eq 'HASH' && $_->{ref} } @{ $prefs->get('favorites') || [] };
	$params->{fav_slots} = [ map { my $f = $favs[$_ - 1]; { n => $_, value => ($f ? "$f->{kind}|$f->{ref}|$f->{name}" : '') } } 1 .. $SLOTS ];
	$params->{fav_channels} = [ map { { value => "nrk_live|$_->{id}|$_->{name}", name => $_->{name} } } @{ Plugins::TrmNrkRadio::Api::channels_static() } ];
	$params->{fav_pods} = [ map { { value => "$_->{kind}|$_->{ref}|$_->{name}", name => $_->{name} . ($_->{ref} =~ /^serie:/ ? ' (serie)' : ' (podkast)') } } grep { $_->{kind} eq 'nrk_pod' } @favs ];
	return $class->SUPER::handler($client, $params);
}

1;
