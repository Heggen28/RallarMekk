package Plugins::Bilderamme::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);
use Slim::Utils::Prefs;

my $prefs = preferences('plugin.bilderamme');
$prefs->setValidate({ validator => 'intlimit', low => 5,  high => 7200 }, 'seconds');
$prefs->setValidate({ validator => 'intlimit', low => 1,  high => 168 },  'hours');
$prefs->setValidate({ validator => 'intlimit', low => 10, high => 2000 }, 'max');

sub name  { 'PLUGIN_BILDERAMME' }
sub page  { 'plugins/Bilderamme/settings/basic.html' }
sub prefs { return ($prefs, qw(albums seconds hours max)) }

sub handler {
	my ($class, $client, $params, @rest) = @_;
	if ($params->{saveSettings} && defined $params->{pref_albums}) {
		my @all = grep { length } split /[\s,]+/, $params->{pref_albums};
		$params->{pref_albums} = join "\n", @all;
		$params->{badalbums} = [grep { !Plugins::Bilderamme::Album::validUrl($_) } @all];
	}
	my $r = $class->SUPER::handler($client, $params, @rest);
	return $r;
}

sub beforeRender {
	my ($class, $params) = @_;
	$params->{bilderamme_ferdig} = $Plugins::Bilderamme::Plugin::ferdig;
	$params->{bilderamme_totalt} = $Plugins::Bilderamme::Plugin::totalt;
	$params->{bilderamme_status} = $Plugins::Bilderamme::Plugin::status;
}

1;
