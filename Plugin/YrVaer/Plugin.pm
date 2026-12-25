package Plugins::YrVaer::Plugin;

# English overview: TRM Yr Weather (Plugins::YrVaer::Plugin)
# Role: Caches MET Norway / Yr location forecasts and OpenStreetMap Nominatim place lookups
#       centrally on LMS so Squeezebox players never make direct HTTPS/TLS calls.
# Endpoints: CLI/JSON-RPC [yrvaer weather|search|places].
# Architecture: Standalone LMS weather cache serving the YrWeather SqueezePlay applet.

# Værvarsel fra MET Norway / Yr for Squeezebox Touch:  yrvaer weather
#   yrvaer weather sted:<1-3>   varselet for ett av stedene (uten sted: det første)
#   yrvaer search q:<tekst>    finn steder etter navn, postnummer eller land (OpenStreetMap)
#   yrvaer places               stedene som er fylt ut
# Steder og hentetid velges under Innstillinger > Avansert > Yr-vær.

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

use HTTP::Date ();
use JSON::XS::VersionOneAndTwo;
use Slim::Control::Request;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;
use URI::Escape qw(uri_escape_utf8);

my $log = Slim::Utils::Log->addLogCategory({
	category => 'plugin.yrvaer', defaultLevel => 'ERROR', description => 'PLUGIN_YRVAER',
});

my $prefs = preferences('plugin.yrvaer');
my @UA = (
	'User-Agent'      => 'RallarMekk-Vaer/1.4 (+https://github.com/Heggen28/RallarMekk)',
	'Accept-Encoding' => 'identity',
);
my %cache;
my %funnet;       # søketekst => treff
my $sisteSok = 0;

sub initPlugin {
	my $class = shift;

	$prefs->init({ place => 'Oslo', lat => '59.91', lon => '10.75', minutes => 60 });
	$prefs->init({ map { ("place$_" => '', "lat$_" => '', "lon$_" => '') } 2, 3 });

	if (main::WEBUI) {
		require Plugins::YrVaer::Settings;
		Plugins::YrVaer::Settings->new;
	}

	Slim::Control::Request::addDispatch(['yrvaer', 'weather'], [0, 1, 1, \&weatherQuery]);
	Slim::Control::Request::addDispatch(['yrvaer', 'search'],  [0, 1, 1, \&searchQuery]);
	Slim::Control::Request::addDispatch(['yrvaer', 'places'],  [0, 1, 0, \&placesQuery]);
	$prefs->setChange(\&_refresh, 'place', 'lat', 'lon', 'place2', 'lat2', 'lon2', 'place3', 'lat3', 'lon3', 'minutes');
	$class->SUPER::initPlugin(@_);

	# ha varselet klart før noen spør
	Slim::Utils::Timers::setTimer(undef, time() + 5, \&_refresh);
}

sub shutdownPlugin {
	Slim::Utils::Timers::killTimers(undef, \&_refresh);
}

sub getDisplayName { 'PLUGIN_YRVAER' }

sub _tr {
	my ($client, $tok, @args) = @_;
	my $s = $client ? cstring($client, $tok) : string($tok);
	return @args ? sprintf($s, @args) : $s;
}

sub _refresh {
	Slim::Utils::Timers::killTimers(undef, \&_refresh);
	Slim::Utils::Timers::setTimer(undef, time() + 60 * ($prefs->get('minutes') || 60), \&_refresh);
	for my $n (1 .. 3) {
		next unless _where($n);
		_fetch($n, sub {}, sub { $log->error($_[0]) });
	}
}

# sted 1 heter lat/lon/place, sted 2 og 3 har tallet bak
sub _p { my ($navn, $n) = @_; return $prefs->get($n > 1 ? "$navn$n" : $navn) }

sub _where {
	my $n = shift;
	my ($lat, $lon) = (_p('lat', $n), _p('lon', $n));
	for my $v ($lat, $lon) {
		return unless defined $v && $v =~ /^-?\d{1,3}(?:\.\d{1,4})?$/;
	}
	return ($lat, $lon);
}

# $ok->($cache) eller $fail->($melding)
sub _fetch {
	my ($n, $ok, $fail, $client) = @_;
	my ($lat, $lon) = _where($n) or return $fail->(_tr($client, 'PLUGIN_YRVAER_ERR_INVALID_PLACE'));
	my $key = "$lat,$lon";
	my $c   = $cache{$key};
	return $ok->($c) if $c && time() < $c->{expires};

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $rows = eval { _rows(from_json($http->content)) };
			return $fail->(_tr($client, 'PLUGIN_YRVAER_ERR_READ_FORECAST')) unless $rows && @$rows;
			my $exp = HTTP::Date::str2time($http->headers->header('Expires') || '') || 0;
			my $min = time() + 600;
			$exp = $min if $exp < $min;
			$cache{$key} = { rows => $rows, expires => $exp, fetched => time() };
			$ok->($cache{$key});
		},
		sub {
			my ($http, $err) = @_;
			# gammelt varsel er bedre enn ingenting, men ikke mer enn 12 timer
			return $ok->($c) if $c && time() - $c->{fetched} < 12 * 3600;
			$fail->("MET: $err");
		},
		{ timeout => 25 },
	)->get("https://api.met.no/weatherapi/locationforecast/2.0/compact?lat=$lat&lon=$lon", @UA);
}

sub weatherQuery {
	my $request = shift;
	my $client  = $request->client();
	my $n = $request->getParam('sted') || 1;
	$n = 1 unless $n =~ /^[123]$/;
	$request->setStatusProcessing();
	_fetch($n,
		sub {
			my $c = shift;
			$request->addResult('place', _p('place', $n));
			$request->addResult('fetched', $c->{fetched});
			$request->addResult('refresh', 60 * ($prefs->get('minutes') || 60));
			my $i = 0;
			for my $r (@{ $c->{rows} }) {
				$request->addResultLoop('rows_loop', $i, $_, $r->{$_}) for keys %$r;
				$i++;
			}
			$request->addResult('count', $i);
			$request->setStatusDone();
		},
		sub {
			$log->error($_[0]);
			$request->addResult('error', $_[0]);
			$request->setStatusDone();
		},
		$client,
	);
}

# et postnummer får stedet med seg: 0150 Oslo
sub _stedsnavn {
	my @del = split /\s*,\s*/, $_[0]->{display_name};
	my $navn = $_[0]->{name} || $del[0];
	return $navn =~ /^\d/ && @del > 1 ? "$navn $del[1]" : $navn;
}

# Nominatim ber om høyst ett søk i sekundet, og at svar huskes
sub searchQuery {
	my $request = shift;
	my $client  = $request->client();
	my $q = $request->getParam('q') // '';
	utf8::decode($q) unless utf8::is_utf8($q);
	$q =~ s/^\s+|\s+$//g;
	my $svar = sub {
		my $treff = shift;
		my $i = 0;
		for my $t (@$treff) {
			$request->addResultLoop('hits_loop', $i, $_, $t->{$_}) for qw(name full lat lon);
			$i++;
		}
		$request->addResult('count', $i);
		$request->setStatusDone();
	};
	my $feil = sub {
		$request->addResult('error', $_[0]);
		$request->setStatusDone();
	};
	return $feil->(_tr($client, 'PLUGIN_YRVAER_ERR_MIN_CHARS')) if length $q < 2 || length $q > 100;
	return $svar->($funnet{lc $q}) if $funnet{lc $q};
	return $feil->(_tr($client, 'PLUGIN_YRVAER_ERR_RATE_LIMIT')) if time() - $sisteSok < 2;
	$sisteSok = time();
	(my $lang = lc Slim::Utils::Strings::getLanguage()) =~ s/_.*//;
	$lang = 'nb' if $lang eq 'no';

	$request->setStatusProcessing();
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $d = eval { from_json($_[0]->content) };
			return $feil->(_tr($client, 'PLUGIN_YRVAER_ERR_BAD_RESPONSE')) unless ref $d eq 'ARRAY';
			# byer og postnummer før hele kommuner og land
			my @t = sort { (($a->{type} // '') eq 'administrative') <=> (($b->{type} // '') eq 'administrative') }
				grep { ref($_) eq 'HASH' && $_->{lat} && $_->{lon} && $_->{display_name} } @$d;
			my @ut = map { {
				name => _stedsnavn($_),
				full => $_->{display_name},
				lat  => sprintf('%.4f', $_->{lat}),
				lon  => sprintf('%.4f', $_->{lon}),
			} } @t;
			%funnet = () if keys %funnet > 200;
			$funnet{lc $q} = \@ut;
			$svar->(\@ut);
		},
		sub { $feil->(_tr($client, 'PLUGIN_YRVAER_ERR_NO_ANSWER', $_[1])) },
		{ timeout => 15 },
	)->get('https://nominatim.openstreetmap.org/search?format=jsonv2&limit=8&accept-language=' . $lang . '&q=' . uri_escape_utf8($q), @UA);
}

sub placesQuery {
	my $request = shift;
	my $client  = $request->client();
	my $i = 0;
	for my $n (1 .. 3) {
		next unless _where($n);
		$request->addResultLoop('places_loop', $i, 'sted', $n);
		$request->addResultLoop('places_loop', $i, 'name', _p('place', $n) || _tr($client, 'PLUGIN_YRVAER_PLACE_N', $n));
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}

sub _rows {
	my $d = shift;
	return undef unless ref($d) eq 'HASH' && ref($d->{properties}) eq 'HASH' && ref($d->{properties}{timeseries}) eq 'ARRAY';
	my @rows;
	for my $e (@{ $d->{properties}{timeseries} }) {
		next unless ref($e) eq 'HASH' && ref($e->{data}) eq 'HASH';
		my $dt = $e->{data};
		my ($n1, $n6, $n12) = @$dt{qw(next_1_hours next_6_hours next_12_hours)};
		push @rows, {
			t    => HTTP::Date::str2time($e->{time}),
			temp => $dt->{instant}{details}{air_temperature},
			wind => $dt->{instant}{details}{wind_speed},
			s1   => ($n1 || $n6 || $n12 || {})->{summary}{symbol_code} || '',
			s6   => ($n6 || $n12 || $n1 || {})->{summary}{symbol_code} || '',
			($n1 ? (m1 => $n1->{details}{precipitation_amount} || 0) : ()),
			($n6 ? (m6 => $n6->{details}{precipitation_amount} || 0) : ()),
		};
	}
	return \@rows;
}

1;
