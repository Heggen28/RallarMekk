package Plugins::TrmRettigheter::Plugin;

# English overview: TRM Permissions (Plugins::TrmRettigheter::Plugin)
# Role: Server-enforced household rules per player MAC (day/night volume caps, allowed hours,
#       menu lock flag, favorite locks, and vetted alarm-audio isolation + ring volume floor).
# Endpoints: Hooks favorites/mixer/power requests and Slim::Utils::Alarm::getPlaylists.
# Architecture: Enforced in LMS core so rules hold across Touch, Web UI, and mobile apps.

# TRM Rettigheter: låste rettigheter per spiller, satt av administrator i Lyrion.
# Håndheves på serveren, så de gjelder uansett om Touch-en, Orange Squeeze eller nettleseren styrer:
#  - maks volum dag og natt
#  - tidsvindu (utenfor vinduet stoppes avspillingen; en gruppert spiller tas ut av gruppen)
#  - vekkerklokka virker alltid, med maks volum 65
#  - sperre for nye favoritter (favorites add/addlevel og jivefavorites add avvises)
#  - begrensede vekkerlyder: bare vekkerklokkelydene og opptil 5 godkjente kilder, maks 30 min
# Menylås, skjult Innstillinger og hvilke apper som vises leses av Touch-en med «trm rights».
# Ukjente spillere får et nøytralt oppsett (ingen grenser, ingen låser).

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use Encode ();
use JSON::XS::VersionOneAndTwo;
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Utils::Alarm;
use Slim::Utils::Favorites;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.trmrettigheter',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_TRMRETTIGHETER',
});

my $prefs = preferences('plugin.trmrettigheter');

use constant ALARM_MAX => 65;
use constant TICK      => 30;
use constant ALARM_MAX_SEK  => 1800;
use constant ALARM_MAKS_ANT => 5;
# Vekkerklokkelydene på Pi-en er alltid tillatt når vekkerlydene er begrenset
use constant ALARM_MAPPE   => 'file:///mnt/mmcblk0p2/Vekkerklokkelyder/';
use constant ALARM_STANDARD => 'file:///mnt/mmcblk0p2/Vekkerklokkelyder/01%20Klassisk%20ringeklokke.mp3';
use constant ALARM_RESERVE => 'loop://html/slim-backup-alarm.mp3';   # Lyrions egen reservelyd

# Nøytralt oppsett: ingen grenser og ingen låser
sub neutral {
	return {
		max_vol_day   => 100,
		max_vol_night => 100,
		night_from    => '23:00',
		night_to      => '06:30',
		window_on     => 0,
		window_from   => '07:00',
		window_to     => '20:00',
		lock_menu     => 0,
		hide_settings => 0,
		block_favs    => 0,
		app_nrkradio    => 1,
		app_storytel    => 1,
		app_pocketcasts => 1,
		alarm_restrict  => 0,
		alarm_allowed   => [],   # opptil 5 × { url, title }
	};
}

my @FIELDS = keys %{ neutral() };

# Spillere der vekkerklokka ringer akkurat nå (mac => 1)
my %alarming;

sub getDisplayName { 'PLUGIN_TRMRETTIGHETER' }

sub initPlugin {
	my $class = shift;
	$prefs->init({ rights => {} });

	if (main::WEBUI) {
		require Plugins::TrmRettigheter::Settings;
		Plugins::TrmRettigheter::Settings->new;
	}

	Slim::Control::Request::addDispatch(['trm', 'rights'],      [1, 1, 0, \&rightsQuery]);
	# «trm rights ?» havner i en egen spørreplass i Lyrions tabell; uten denne ga den ikke svar
	Slim::Control::Request::addDispatch(['trm', 'rights', '?'], [1, 1, 0, \&rightsQuery]);
	Slim::Control::Request::addDispatch(['trm', 'rights_all'],  [0, 1, 0, \&rightsAllQuery]);
	Slim::Control::Request::addDispatch(['trm', 'rights_save'], [0, 0, 1, \&rightsSaveCmd]);
	Slim::Control::Request::addDispatch(['trm', 'rights_copy'], [0, 0, 1, \&rightsCopyCmd]);

	Slim::Control::Request::subscribe(\&_onVolume, [['mixer'], ['volume']]);
	Slim::Control::Request::subscribe(\&_onPlay,   [['playlist'], ['newsong']]);
	Slim::Control::Request::subscribe(\&_onAlarm,  [['alarm'], ['sound', 'end', 'snooze', 'snooze_end']]);
	# «alarm add/update» har underkommandoen som parameter (_cmd), så forespørselen heter bare «alarm»
	Slim::Control::Request::subscribe(\&_onAlarmEndret, [['alarm']]);

	Slim::Utils::Timers::setTimer(undef, time() + TICK, \&_tick);

	$class->SUPER::initPlugin(@_);
}

# Favorittsperre: pakk inn kommandoene som legger til favoritter. Gjøres etter at alle
# plugins er startet, så Favorites-pluginens egne kommandoer finnes. Originalen kalles
# når sperren ikke gjelder.
my %origFav;
my $origGetPlaylists;

sub postinitPlugin {
	$origFav{add}      = Slim::Control::Request::addDispatch(['favorites', 'add'],      [0, 0, 1, \&_favAdd]);
	$origFav{addlevel} = Slim::Control::Request::addDispatch(['favorites', 'addlevel'], [0, 0, 1, \&_favAdd]);
	$origFav{jive}     = Slim::Control::Request::addDispatch(['jivefavorites', '_cmd'], [1, 0, 1, \&_jiveFav]);

	# Lydvalget for alarmen: Lyrion bygger lista i Slim::Utils::Alarm->getPlaylists, som brukes av
	# «alarm playlists» (Touch, Orange Squeeze) og nettleserens alarmside. Filtreres for begrensede spillere.
	if (!$origGetPlaylists && defined &Slim::Utils::Alarm::getPlaylists) {
		$origGetPlaylists = \&Slim::Utils::Alarm::getPlaylists;
		no warnings 'redefine';
		*Slim::Utils::Alarm::getPlaylists = \&_alarmPlaylists;
	}
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onVolume);
	Slim::Control::Request::unsubscribe(\&_onPlay);
	Slim::Control::Request::unsubscribe(\&_onAlarm);
	Slim::Control::Request::unsubscribe(\&_onAlarmEndret);
	Slim::Utils::Timers::killTimers(undef, \&_tick);
	if ($origGetPlaylists) {
		no warnings 'redefine';
		*Slim::Utils::Alarm::getPlaylists = $origGetPlaylists;
		$origGetPlaylists = undef;
	}
	Slim::Control::Request::addDispatch(['favorites', 'add'],      [0, 0, 1, $origFav{add}])      if $origFav{add};
	Slim::Control::Request::addDispatch(['favorites', 'addlevel'], [0, 0, 1, $origFav{addlevel}]) if $origFav{addlevel};
	Slim::Control::Request::addDispatch(['jivefavorites', '_cmd'], [1, 0, 1, $origFav{jive}])     if $origFav{jive};
}

# ---------- favorittsperre ----------

use constant FAV_BLOCKED => 'Nye favoritter er sperret på denne spilleren';

sub _favBlocked {
	my ($client) = @_;
	return 0 unless $client;
	return get($client->id)->{block_favs} ? 1 : 0;
}

sub _favAdd {
	my $request = shift;
	my $client  = $request->client;
	my $which   = $request->getRequest(1) || 'add';
	if (_favBlocked($client)) {
		$log->warn('TRM: ' . $client->name . ": favorites $which avvist (sperret)");
		$request->addResult('error', FAV_BLOCKED);
		$request->addResult('count', 0);
		eval { $client->showBriefly({ line => [FAV_BLOCKED], jive => { type => 'popupplay', text => [FAV_BLOCKED] } }) };
		return $request->setStatusDone();
	}
	my $orig = $origFav{$which eq 'addlevel' ? 'addlevel' : 'add'}
		or return $request->setStatusBadDispatch();
	return $orig->($request, @_);
}

sub _jiveFav {
	my $request = shift;
	my $client  = $request->client;
	my $cmd     = $request->getParam('_cmd') || '';
	if ($cmd eq 'add' && _favBlocked($client)) {
		$log->warn('TRM: ' . $client->name . ': jivefavorites add avvist (sperret)');
		$request->addResult('offset', 0);
		$request->addResult('count', 1);
		$request->addResult('item_loop', [{ text => FAV_BLOCKED, style => 'itemNoAction', action => 'none' }]);
		return $request->setStatusDone();
	}
	my $orig = $origFav{jive} or return $request->setStatusBadDispatch();
	return $orig->($request, @_);
}

# ---------- oppsett ----------

sub _clean {
	my ($r) = @_;
	my $n = neutral();
	$r = {} unless ref($r) eq 'HASH';
	my %out;
	for my $k (@FIELDS) {
		my $v = defined $r->{$k} ? $r->{$k} : $n->{$k};
		if ($k =~ /^max_vol/) {
			$v = int($v || 0);
			$v = 0   if $v < 0;
			$v = 100 if $v > 100;
		} elsif ($k eq 'alarm_allowed') {
			my @l;
			for my $a (ref($v) eq 'ARRAY' ? @$v : ()) {
				next unless ref($a) eq 'HASH' && defined $a->{url} && !ref($a->{url}) && length $a->{url};
				push @l, { url => "$a->{url}", title => defined $a->{title} ? "$a->{title}" : "$a->{url}" };
				last if @l >= ALARM_MAKS_ANT;
			}
			$v = \@l;
		} elsif ($k =~ /_(from|to)$/) {
			$v = ($v =~ /^([01]?\d|2[0-3]):([0-5]\d)$/) ? sprintf('%02d:%02d', $1, $2) : $n->{$k};
		} else {
			$v = $v ? 1 : 0;
		}
		$out{$k} = $v;
	}
	return \%out;
}

sub get {
	my ($mac) = @_;
	my $all = $prefs->get('rights') || {};
	return _clean($all->{ lc($mac || '') });
}

sub _set {
	my ($mac, $r) = @_;
	$mac = lc($mac || '') or return;
	my $all = { %{ $prefs->get('rights') || {} } };
	$all->{$mac} = _clean($r);
	$prefs->set('rights', $all);
}

# ---------- tid ----------

sub _mins {
	my ($hhmm) = @_;
	my ($h, $m) = split /:/, $hhmm;
	return $h * 60 + $m;
}

# Er klokka nå innenfor [from, to)? Tåler vinduer over midnatt.
sub _inside {
	my ($from, $to, $now) = @_;
	my ($f, $t) = (_mins($from), _mins($to));
	return 1 if $f == $t;
	return $f < $t ? ($now >= $f && $now < $t) : ($now >= $f || $now < $t);
}

sub _now {
	my @t = localtime();
	return $t[2] * 60 + $t[1];
}

sub isNight {
	my ($r) = @_;
	return _inside($r->{night_from}, $r->{night_to}, _now());
}

sub insideWindow {
	my ($r) = @_;
	return 1 unless $r->{window_on};
	return _inside($r->{window_from}, $r->{window_to}, _now());
}

sub _alarmActive {
	my ($client) = @_;
	return 1 if $alarming{ lc($client->id) };
	# En slumrende alarm er fortsatt «gjeldende» i Lyrion, men skal ikke oppheve tidsvindu og nattvolum
	my $a = eval { Slim::Utils::Alarm->getCurrentAlarm($client) };
	return ($a && !eval { $a->snoozeActive }) ? 1 : 0;
}

sub capFor {
	my ($client) = @_;
	my $r = get($client->id);
	return ALARM_MAX if _alarmActive($client);
	return isNight($r) ? $r->{max_vol_night} : $r->{max_vol_day};
}

# ---------- håndheving ----------

sub _clamp {
	my ($client) = @_;
	return unless $client;
	my $cap = capFor($client);
	my $vol = $client->volume;
	return unless defined $vol;
	if (abs($vol) > $cap) {
		$log->info(sprintf('TRM: %s volum %d > %d, settes ned', $client->name, $vol, $cap));
		$client->execute(['mixer', 'volume', $vol < 0 ? -$cap : $cap]);
	}
}

sub _onVolume {
	my $request = shift;
	_clamp($request->client);
}

sub _stopOutsideWindow {
	my ($client) = @_;
	return unless $client && $client->isPlaying;
	return if _alarmActive($client);
	return if insideWindow(get($client->id));
	$log->warn('TRM: ' . $client->name . ' er utenfor tidsvinduet, avspillingen stoppes');
	if ($client->isSynced) {
		$client->execute(['sync', '-']);    # resten av gruppen spiller videre
	}
	$client->execute(['stop']);
}

sub _onPlay {
	my $request = shift;
	my $client  = $request->client or return;
	_stopOutsideWindow($client);
	_clamp($client);
}

sub _onAlarm {
	my $request = shift;
	my $client  = $request->client or return;
	my $what    = $request->getRequest(1) || '';
	if ($what eq 'sound') {
		# Varselet sendes før alarmen spiller, så en ikke godkjent kilde rekkes å byttes ut her
		_sjekkAlarmer($client);
		_startAlarmMaks($client);
	}
	if ($what eq 'sound' || $what eq 'snooze_end') {
		$alarming{ lc($client->id) } = 1;
	} elsif ($what eq 'snooze') {
		delete $alarming{ lc($client->id) };          # settes igjen ved snooze_end
	} elsif ($what eq 'end') {
		delete $alarming{ lc($client->id) };
		Slim::Utils::Timers::killTimers($client, \&_alarmMaks);
		_stopOutsideWindow($client);
	}
	_clamp($client);
}

sub _tick {
	# Lyrion registrerer «jivefavorites» etter at pluginene er startet; pakk den inn når det har skjedd
	my $prev = Slim::Control::Request::addDispatch(['jivefavorites', '_cmd'], [1, 0, 1, \&_jiveFav]);
	$origFav{jive} = $prev if $prev && $prev != \&_jiveFav;
	for my $client (Slim::Player::Client::clients()) {
		eval { _stopOutsideWindow($client); _clamp($client); _sjekkAlarmer($client); 1 } or $log->error("TRM: $@");
	}
	Slim::Utils::Timers::setTimer(undef, time() + TICK, \&_tick);
}

# ---------- begrensede vekkerlyder ----------

sub _alarmBegrenset {
	my ($client) = @_;
	return $client && get($client->id)->{alarm_restrict} ? 1 : 0;
}

sub _alarmTillatt {
	my ($r, $url) = @_;
	return 0 unless defined $url && length $url;           # «gjeldende spilleliste» er ikke tillatt
	return 1 if index($url, ALARM_MAPPE) == 0 || $url eq ALARM_RESERVE;
	return scalar grep { $_->{url} eq $url } @{ $r->{alarm_allowed} || [] };
}

# Vekkerklokkelydene i favorittene (mappen «Vekkerklokkelyder»), i favorittrekkefølge
sub _vekkerlyder {
	my ($client) = @_;
	my @l;
	eval {
		my $f = Slim::Utils::Favorites->new($client);
		@l = map { +{ title => $_->{title}, url => $_->{url} } }
		     grep { defined $_->{url} && index($_->{url}, ALARM_MAPPE) == 0 } @{ $f->all || [] };
		1;
	};
	return \@l;
}

# Standard vekkerlyd: den lokale fila når den finnes på disken, ellers Lyrions egen reservelyd
sub _reserveLyd {
	my $fil = eval { Slim::Utils::Misc::pathFromFileURL(ALARM_STANDARD) };
	return (ALARM_STANDARD, 'Klassisk ringeklokke') if $fil && -f $fil;
	return (ALARM_RESERVE, 'Lyrions reservelyd');
}

sub _standardLyd {
	my ($client) = @_;
	my $l = _vekkerlyder($client);
	return @$l ? ($l->[0]{url}, $l->[0]{title}) : _reserveLyd();
}

# Bytt kilden på alarmer som ikke er godkjent til standard vekkerlyd (bare begrensede spillere)
sub _sjekkAlarmer {
	my ($client) = @_;
	return unless $client;
	# Alle spillere: alarmvolumet lagres aldri over 65, så alarmen starter på 65 og ikke høyere
	# (vekkerklokka har uansett maks 65; uten dette ble volumet først satt høyt og så klemt ned)
	# Lyrion bruker standard alarmvolum for de fleste alarmer; er det over 65, får alarmen eget volum 65
	for my $alarm (Slim::Utils::Alarm->getAlarms($client)) {
		my $v = $alarm->volume;
		next unless defined $v && $v > ALARM_MAX;
		$log->warn(sprintf('TRM: %s alarm %s: volum %d satt ned til %d', $client->name, $alarm->id, $v, ALARM_MAX));
		$alarm->volume(ALARM_MAX);
		$alarm->save(0);
	}
	return unless _alarmBegrenset($client);
	my $r = get($client->id);
	for my $alarm (Slim::Utils::Alarm->getAlarms($client)) {
		next if _alarmTillatt($r, $alarm->playlist);
		my ($url, $tittel) = _standardLyd($client);
		$log->warn(sprintf('TRM: %s alarm %s: kilden %s er ikke godkjent, bruker %s',
			$client->name, $alarm->id, (defined $alarm->playlist ? $alarm->playlist : 'gjeldende spilleliste'), $url));
		$alarm->playlist($url);
		$alarm->title($tittel);
		$alarm->save(0);
	}
}

sub _onAlarmEndret {
	my $request = shift;
	my $client  = $request->client or return;
	my $cmd     = $request->getParam('_cmd') || '';
	return unless $cmd eq 'add' || $cmd eq 'update';
	_sjekkAlarmer($client);
}

# En alarm på en begrenset spiller spiller i høyst 30 minutter
sub _startAlarmMaks {
	my ($client) = @_;
	Slim::Utils::Timers::killTimers($client, \&_alarmMaks);
	return unless _alarmBegrenset($client);
	Slim::Utils::Timers::setTimer($client, time() + ALARM_MAX_SEK, \&_alarmMaks);
}

sub _alarmMaks {
	my ($client) = @_;
	my $alarm = eval { Slim::Utils::Alarm->getCurrentAlarm($client) } or return;
	$log->warn('TRM: ' . $client->name . ': alarmen har spilt i 30 minutter, stoppes');
	# Lyrions egen tidsavbrudd-rutine: pauser og avslutter alarmen. TrmVekker ser den som
	# «ingen trykket» og starter ikke musikken fra før igjen.
	if ($alarm->can('_timeout')) {
		$alarm->_timeout;
	} else {
		$client->execute(['pause', 1]);
		$alarm->stop;
	}
	delete $alarming{ lc($client->id) };
}

# Lydvalget for alarmen. Uendret for spillere uten begrensning.
sub _alarmPlaylists {
	my ($class, $client) = @_;
	return $origGetPlaylists->(@_) unless _alarmBegrenset($client);
	my $r = get($client->id);
	my @typer = ({ type => 'Vekkerklokkelyder', items => _vekkerlyder($client) });
	if (!@{ $typer[0]{items} }) {
		my ($url, $tittel) = _reserveLyd();
		$typer[0]{items} = [ { title => $tittel, url => $url } ];
	}
	if (@{ $r->{alarm_allowed} || [] }) {
		push @typer, { type => 'Godkjent av administrator',
		               items => [ map { +{ title => $_->{title}, url => $_->{url} } } @{ $r->{alarm_allowed} } ] };
	}
	return \@typer;
}

# Alle alarmkilder Lyrion tilbyr (for innstillingssiden), uten filtrering
sub alarmChoices {
	my ($client) = @_;
	my @c;
	my $pl = eval { ($origGetPlaylists || \&Slim::Utils::Alarm::getPlaylists)->('Slim::Utils::Alarm', $client) } || [];
	my %sett;
	for my $t (@$pl) {
		for my $i (@{ $t->{items} || [] }) {
			next unless defined $i->{url} && length $i->{url} && !$sett{ $i->{url} }++;
			push @c, { url => $i->{url}, title => $i->{title}, label => "$t->{type}: $i->{title}" };
		}
	}
	return \@c;
}

# ---------- kommandoer ----------

sub _serverId {
	return preferences('server')->get('server_uuid') || '';
}

sub rightsQuery {
	my $request = shift;
	my $client  = $request->client or do { $request->setStatusBadDispatch(); return };
	my $r = get($client->id);
	$request->addResult($_, $r->{$_}) for sort keys %$r;
	$request->addResult('cap',       capFor($client));
	$request->addResult('night',     isNight($r) ? 1 : 0);
	$request->addResult('inside',    insideWindow($r) ? 1 : 0);
	$request->addResult('alarm_max', ALARM_MAX);
	$request->addResult('server_id', _serverId());
	$request->setStatusDone();
}

sub rightsAllQuery {
	my $request = shift;
	my @players;
	for my $c (sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients()) {
		push @players, { mac => lc($c->id), name => $c->name, model => $c->model, rights => get($c->id) };
	}
	$request->addResult('players',   \@players);
	$request->addResult('neutral',   neutral());
	$request->addResult('server_id', _serverId());
	$request->setStatusDone();
}

sub rightsSaveCmd {
	my $request = shift;
	my $mac = lc($request->getParam('mac') || '');
	my $raw = $request->getParam('json') || '';
	my $r   = eval { from_json($raw) };
	# from_json venter UTF-8-bytes, men JSON-RPC har allerede gjort teksten om til tegn: æøå i en
	# vekkerlyd-tittel ga «Mangler mac eller gyldig json». Prøv da på nytt med teksten som UTF-8 (1.2.3).
	$r = eval { from_json(Encode::encode('UTF-8', $raw)) } unless ref($r) eq 'HASH';
	unless ($mac && ref($r) eq 'HASH') {
		$request->addResult('error', 'Mangler mac eller gyldig json');
		return $request->setStatusDone();
	}
	_set($mac, $r);
	_clamp(Slim::Player::Client::getClient($mac));
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

# Kopier rettigheter og flisbrett fra én spiller til en annen
sub copySetup {
	my ($from, $to) = (lc($_[0] || ''), lc($_[1] || ''));
	return 'Velg to forskjellige spillere' unless $from && $to && $from ne $to;
	_set($to, get($from));

	my $st = Slim::Control::Request::executeRequest(undef, ['can', 'trm', 'admin_state', '?']);
	if ($st && $st->getResult('_can')) {
		my $state  = Slim::Control::Request::executeRequest(undef, ['trm', 'admin_state']);
		my $boards = $state ? ($state->getResult('boards') || {}) : {};
		if (ref($boards->{$from}) eq 'HASH') {
			# Pocket Casts er personlig og kopieres aldri; Storytel følger med. Har målspilleren
			# allerede egne kontoer, beholdes de (som på layoutsiden)
			my $mal   = ref($boards->{$to}) eq 'HASH' ? $boards->{$to} : {};
			my $board = { %{ $boards->{$from} }, pocket_acc => ($mal->{pocket_acc} || '') };
			$board->{storytel_acc} = $mal->{storytel_acc} if $mal->{storytel_acc};
			Slim::Control::Request::executeRequest(undef,
				['trm', 'admin_save_board', "mac:$to", 'json:' . to_json($board)]);
		}
	}
	_clamp(Slim::Player::Client::getClient($to));
	return '';
}

sub rightsCopyCmd {
	my $request = shift;
	my $err = copySetup($request->getParam('from'), $request->getParam('to'));
	$request->addResult($err ? ('error', $err) : ('ok', 1));
	$request->setStatusDone();
}

1;
