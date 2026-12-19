package Plugins::TrmPocketCasts::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.trmpocketcasts');

sub name { 'PLUGIN_TRMPOCKETCASTS' }
sub page { 'plugins/TrmPocketCasts/settings/basic.html' }

sub handler {
	my ($class, $client, $params) = @_;
	my $all = $prefs->get('accounts_pocketcasts') || {};
	$params->{accounts} = [ map { { id => $_, label => $all->{$_}{label} || $_, email => $all->{$_}{email} || '' } } sort keys %$all ];
	return $class->SUPER::handler($client, $params);
}

1;
