package Plugins::TrmTouchBoard::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;
use Slim::Control::Request;

my $prefs = preferences('plugin.trmtouchboard');

sub name  { 'PLUGIN_TRMTOUCHBOARD' }
sub page  { 'plugins/TrmTouchBoard/settings/basic.html' }
sub prefs { return ($prefs, qw(roon_ip)) }

sub handler {
	my ($class, $client, $params) = @_;
	my %can;
	for my $c (qw(nrk_live st_books pc_list)) {
		my $r = Slim::Control::Request::executeRequest(undef, ['can', 'trm', $c, '?']);
		$can{$c} = ($r && $r->getResult('_can')) ? 1 : 0;
	}
	$params->{svc} = \%can;
	$params->{board_count} = scalar keys %{ $prefs->get('boards') || {} };
	return $class->SUPER::handler($client, $params);
}

1;
