#!/usr/bin/perl
# The renderer against a fake LMS player, whose playlist it drives, and
# messages from the Qobuz cloud made up here: what happens when someone uses
# the LMS controls while an app plays on the player (issue #1).
#
#   prove t/

use strict;
use warnings;

use FindBin;
use Test::More;

BEGIN {
	my $root = "$FindBin::Bin/..";

	# Plugins::QobuzConnect::* from this checkout
	unshift @INC, sub {
		my (undef, $file) = @_;
		return unless $file =~ m{^Plugins/QobuzConnect/(\w+\.pm)$};
		open my $fh, '<', "$root/$1" or return;
		return $fh;
	};

	no strict 'refs';
	*{'main::INFOLOG'}  = sub () { 0 };
	*{'main::DEBUGLOG'} = sub () { 0 };

	# modules that only exist inside LMS
	for my $module (qw(JSON::XS::VersionOneAndTwo Slim::Networking::SimpleAsyncHTTP
	                   Slim::Utils::Log Slim::Utils::Prefs Slim::Utils::Timers
	                   Plugins::QobuzConnect::WebSocket)) {
		(my $file = "$module.pm") =~ s{::}{/}g;
		$INC{$file} = __FILE__;
	}
}

# A clock the tests move on.
my $now = 1_000_000;
{
	no warnings 'redefine';
	*Time::HiRes::time = sub () { $now };
}

package JSON::XS::VersionOneAndTwo;
sub import { no strict 'refs'; my $c = caller; *{"${c}::from_json"} = sub { die }; *{"${c}::to_json"} = sub { '{}' }; }

package Slim::Utils::Log;
sub import { no strict 'refs'; *{ caller() . '::logger' } = sub { bless {}, 'FakeLog' }; }

package FakeLog;
sub is_info  { 0 }
sub is_debug { 0 }
sub info  { }
sub debug { }
sub warn  { }
sub error { Test::More::diag("error: $_[1]") }

package Slim::Utils::Prefs;
sub import { no strict 'refs'; *{ caller() . '::preferences' } = sub { bless {}, 'FakePrefs' }; }

package FakePrefs;
our ($deviceType, $digitalVolumeControl, $whenBothPlay);
sub client { $_[0] }
sub get    {
	$_[1] eq 'volume'                 ? 50
	: $_[1] eq 'deviceType'           ? $deviceType
	: $_[1] eq 'digitalVolumeControl' ? $digitalVolumeControl
	: $_[1] eq 'whenBothPlay'         ? $whenBothPlay
	: 0
}

package Slim::Utils::Timers;
# [when, code] of every timer set
our @set;
sub setTimer   { push @set, [ $_[1], $_[2] ] }
sub killTimers { }

package Plugins::QobuzConnect::Plugin;
sub credentials { return ('appid', undef) }
sub activated   { }

package Plugins::Qobuz::API;
our $fileInfo;
sub getCachedFileInfo { return $fileInfo }

# ---- a fake LMS player: a playlist, an index and a play mode ----

package FakePlayer;

sub new {
	bless { playlist => [], index => 0, mode => 'stop', time => 0, updated => 0, commands => [] }, shift;
}

sub name { 'Kitchen' }
sub id   { 'aa:bb:cc:dd:ee:ff' }
sub modelName { 'squeezelite' }
sub controller { $_[0] }
sub playingSongDuration { 240 }
sub currentPlaylistUpdateTime { $_[0]->{updated} }

sub execute {
	my ($self, $cmd) = @_;
	my @c = @$cmd;
	push @{ $self->{commands} }, join(' ', map { ref $_ eq 'HASH' ? '{' . join(' ', %$_) . '}' : ref $_ ? '[' . join(' ', @$_) . ']' : $_ // 'undef' } @c);

	my $pl = $self->{playlist};
	if ($c[0] eq 'playlist') {
		my $op = $c[1];
		$self->{updated}++ if $op =~ /^(?:clear|addtracks|add|play|delete|move|shuffle)$/;

		if    ($op eq 'clear')     { @$pl = (); $self->{index} = 0; $self->{mode} = 'stop' }
		elsif ($op eq 'addtracks') { push @$pl, @{ $c[3] } }
		elsif ($op eq 'add')       { push @$pl, $c[2] }
		elsif ($op eq 'play')      { @$pl = ($c[2]); $self->{index} = 0; $self->{mode} = 'play'; $self->{time} = 0 }
		# as LMS: no play (`noplay`) only from stopped, and then no position
		elsif ($op eq 'index' && $c[4] && $self->{mode} eq 'stop') { $self->{index} = $c[2]; $self->{time} = 0 }
		elsif ($op eq 'index')     { $self->{index} = $c[2]; $self->{mode} = 'play'; $self->{time} = $c[5] ? $c[5]->{timeOffset} : 0 }
		elsif ($op eq 'delete')    { splice @$pl, $c[2], 1; $self->{index}-- if $c[2] < $self->{index} }
		elsif ($op eq 'move') {
			my ($from, $to) = @c[2, 3];
			my ($t) = splice @$pl, $from, 1;
			splice @$pl, $to, 0, $t;
			# the playing track stays the playing one
			my $i = $self->{index};
			$self->{index} = $from == $i ? $to : $from < $i && $to >= $i ? $i - 1 : $from > $i && $to <= $i ? $i + 1 : $i;
		}
	}
	elsif ($c[0] eq 'pause') { $self->{mode} = $c[1] ? 'pause' : 'play' if $self->{mode} ne 'stop' }
	elsif ($c[0] eq 'play')  { $self->{mode} = 'play' }
	elsif ($c[0] eq 'stop')  { $self->{mode} = 'stop' }
	elsif ($c[0] eq 'time')  { $self->{time} = $c[1] }
}

# what someone does with the LMS controls, which the renderer doesn't see
sub playInLms {
	my ($self, @urls) = @_;
	$self->{playlist} = [@urls];
	$self->{index} = 0;
	$self->{mode} = 'play';
	$self->{time} = 0;
	$self->{updated}++;
}

# ... or only puts in the playlist
sub loadInLms {
	my ($self, @urls) = @_;
	$self->playInLms(@urls);
	$self->{mode} = 'stop';
}

sub url { $_[0]->{playlist}->[ $_[0]->{index} ] }
sub playingSong { $_[0]->{song} }

package FakeTrack;
sub new { bless { url => $_[1], channels => $_[2] }, $_[0] }
sub url { $_[0]->{url} }
sub channels { $_[0]->{channels} }

package FakeSong;
sub new { bless { track => $_[1], data => $_[2] }, $_[0] }
sub currentTrack { $_[0]->{track} }
sub pluginData { $_[0]->{data} }

package Slim::Player::Source;
sub playingSongIndex { $_[0]->{index} }
sub playmode         { $_[0]->{mode} }
sub songTime         { $_[0]->{time} }

package Slim::Player::Playlist;
sub url   { $_[0]->{playlist}->[ $_[1] ] }
sub count { scalar @{ $_[0]->{playlist} } }

# ---- the tests ----

package main;

require Plugins::QobuzConnect::Renderer;
Plugins::QobuzConnect::Messages->import;

my $VERSION = { major => 1, minor => 0 };

# the album an app plays: three tracks
my @ALBUM = map { { queue_item_id => $_ - 1, track_id => 1000 + $_ } } 1 .. 3;
my @ALBUM_URLS = map { "qobuz://$_->{track_id}.flac" } @ALBUM;

my @LOCAL = ('file:///music/local/01.flac', 'file:///music/local/02.flac');
my @OTHER = ('qobuz://2001.flac', 'qobuz://2002.flac', 'qobuz://2003.flac');

# A player an app plays the album on, at its second track, 30 s in. Our own
# changes to the LMS playlist are long done.
sub setup {
	my $t = joined();
	my $player = $t->{player};

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_position => 30_000,
	                            current_track => $ALBUM[1], next_track => $ALBUM[2], queue_version => $VERSION });
	later($t);
	$player->{time} = 45;
	later($t);

	@{ $t->{sent} } = ();
	$player->{commands} = [];
	return $t;
}

# A player in the session as renderer 14, which knows the queue; no app
# plays on it.
sub joined {
	my $player = FakePlayer->new;
	my $renderer = Plugins::QobuzConnect::Renderer->new($player, 1234, '0.1.1');
	$renderer->{urls}->{ $_->{track_id} } = "qobuz://$_->{track_id}.flac" for @ALBUM;
	$renderer->{rendererId} = 14;

	my @sent;
	{
		no warnings 'redefine';
		*Plugins::QobuzConnect::Renderer::_send = sub { shift; push @sent, @_ };
	}

	my $t = { player => $player, renderer => $renderer, sent => \@sent };

	app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@ALBUM });
	return $t;
}

# Another device, renderer 13, plays item `item` of the queue, at `ms`, and
# is the active one.
sub playsElsewhere {
	my ($t, $playing, $item, $ms) = @_;
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 13 });
	app($t, MSG_RENDERER_STATE_UPDATED(), { renderer_id => 13, status => 1, player_state => {
		playing_state => $playing, current_position => { timestamp => 0, value => $ms }, duration => 200_000,
		# proto3 leaves out item 0
		$item ? (current_queue_item_id => $item) : (),
	} });
}

sub app {
	my ($t, $type, $body) = @_;
	$t->{renderer}->_handle(Plugins::QobuzConnect::Messages->message($type, $body));
}

# a few seconds on, and the renderer's look at the player
sub later {
	my ($t) = @_;
	$now += 5;
	$t->{renderer}->_poll;
}

sub reported {
	my ($t) = @_;
	my ($state) = map { $_->{rndr_srvr_state_updated}->{state} }
		grep { $_->{message_type} == MSG_RNDR_STATE_UPDATED() } reverse @{ $t->{sent} };
	return $state;
}

sub sentOfType {
	my ($t, $type) = @_;
	return grep { $_->{message_type} == $type } @{ $t->{sent} };
}

sub fileQualities {
	my ($t) = @_;
	return map { $_->{rndr_srvr_file_audio_quality_changed} }
		sentOfType($t, MSG_RNDR_FILE_AUDIO_QUALITY_CHANGED());
}

# The player stepped back: told the apps where the queue stopped, then made
# no device the active one, so each app plays on itself from there.
sub steppedBack {
	my ($t, $name) = @_;

	my ($leave) = map { $_->{ctrl_srvr_set_active_renderer} } sentOfType($t, MSG_SET_ACTIVE_RENDERER());
	is_deeply($leave, { renderer_id => -1 }, "$name: no device is the active one any more");

	my $state = reported($t);
	is($state->{playing_state}, PLAYING_PAUSED(), "$name: the queue is reported paused");
	is($state->{current_queue_item_id}, 1, "$name: at the track it played");
	is($state->{current_position}->{value}, 45_000, "$name: where it was");
	ok(!$t->{renderer}->{active}, "$name: the player no longer plays for the apps");
}

subtest 'the app plays on the player' => sub {
	my $t = setup();
	is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
	is($t->{player}->url, $ALBUM_URLS[1], 'at the second track');

	later($t);
	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [], 'our own changes are not sent back as a new queue');
	is_deeply([ sentOfType($t, MSG_SET_ACTIVE_RENDERER()) ], [], 'nor do they make the player step back');
	is_deeply($t->{player}->{commands}, [], 'nor do they change LMS');
};

subtest 'LMS plays something else: the player steps back' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	steppedBack($t, 'local tracks');
	is($t->{player}->url, $LOCAL[0], 'LMS plays on');
	is_deeply($t->{player}->{commands}, [], 'untouched');
};

subtest 'the cloud then tells the player it is no longer active: LMS plays on' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	app($t, MSG_SET_ACTIVE(), {});
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => -1 });

	is($t->{player}->{mode}, 'play', 'still playing');
	is_deeply($t->{player}->{commands}, [], 'untouched');
};

subtest 'after stepping back, the apps\' commands are not the player\'s' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_track => $ALBUM[1], queue_version => $VERSION });

	is_deeply($t->{player}->{commands}, [], 'no LMS commands');
	is($t->{player}->url, $LOCAL[0], 'LMS plays on');
};

subtest 'after stepping back, Qobuz tracks in LMS stay in LMS' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);
	$t->{sent} = [];
	$t->{player}->playInLms(@OTHER);
	later($t);

	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [], 'nothing is sent to the apps');
};

# Being picked doesn't change what we hear: LMS plays on, and play in the
# app brings the queue back.
subtest 'picking the player in an app again, then play there, brings the queue back' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	# in the order the cloud sends them
	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_position => 45_000,
	                            current_track => $ALBUM[1], next_track => $ALBUM[2], queue_version => $VERSION });
	app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@ALBUM });

	is_deeply($t->{player}->{playlist}, \@LOCAL, 'LMS plays on');
	is($t->{player}->{mode}, 'play', 'playing');

	later($t);
	ok($t->{renderer}->{active}, 'the player stays picked');
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app shows the queue paused');
	is(reported($t)->{current_queue_item_id}, 1, 'at its track');
	is(reported($t)->{current_position}->{value}, 45_000, 'and position');

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING() });

	is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, 'play in the app: LMS holds the queue again');
	is($t->{player}->url, $ALBUM_URLS[1], 'at the track it played');
	is($t->{player}->{time}, 45, 'where it was');
	is($t->{player}->{mode}, 'play', 'playing');

	later($t);
	is(reported($t)->{playing_state}, PLAYING_PLAYING(), 'the app is told');
};

subtest 'switching away while the queue plays pauses it, as before' => sub {
	my $t = setup();
	app($t, MSG_SET_ACTIVE(), { active => 0 });
	is($t->{player}->{mode}, 'pause', 'paused');
};

subtest 'other Qobuz tracks in LMS become the app\'s queue' => sub {
	my $t = setup();
	$t->{player}->playInLms(@OTHER);
	$t->{player}->{index} = 1;
	later($t);

	my ($load) = map { $_->{ctrl_srvr_queue_load_tracks} } sentOfType($t, MSG_QUEUE_LOAD_TRACKS());
	ok($load, 'the playlist is sent to the apps');
	is_deeply($load->{track_ids}, [ 2001, 2002, 2003 ], 'its tracks');
	is($load->{queue_position}, 1, 'at the track LMS plays');
	is_deeply([ sentOfType($t, MSG_SET_ACTIVE_RENDERER()) ], [], 'the player stays the active one');

	# the cloud loads it, for every app and for us
	my @queue = map { { queue_item_id => $_ + 10, track_id => 2001 + $_ } } 0 .. 2;
	app($t, MSG_QUEUE_TRACKS_LOADED(), { queue_version => $VERSION, tracks => \@queue,
	                                      queue_position => 1, action_uuid => $load->{action_uuid} });
	app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@queue });

	is_deeply($t->{player}->{commands}, [], 'LMS is left as it is');
	my $state = reported($t);
	is($state->{playing_state}, PLAYING_PLAYING(), 'the app shows it playing');
	is($state->{current_queue_item_id}, 11, 'the track LMS plays');

	later($t);
	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [ { message_type => MSG_QUEUE_LOAD_TRACKS(), ctrl_srvr_queue_load_tracks => $load } ],
		'sent once');

	# and from there on, the app controls it as any queue
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_track => $queue[2], queue_version => $VERSION });
	is($t->{player}->url, 'qobuz://2003.flac', 'picking a track in the app plays it in LMS');
	is_deeply($t->{player}->{playlist}, \@OTHER, 'from the same playlist');
};

# Something else in LMS that doesn't play yet: the apps show the queue
# paused, and the player steps back only once LMS plays it.

subtest 'something else in LMS, not playing yet: the app shows the queue paused' => sub {
	my $t = setup();
	$t->{player}->loadInLms(@LOCAL);
	later($t);

	my $state = reported($t);
	is($state->{playing_state}, PLAYING_PAUSED(), 'paused');
	is($state->{current_queue_item_id}, 1, 'at the track it played');
	is($state->{current_position}->{value}, 45_000, 'where it was');
	is_deeply([ sentOfType($t, MSG_SET_ACTIVE_RENDERER()) ], [], 'the player stays the active one');

	$t->{player}->{mode} = 'play';
	later($t);
	steppedBack($t, 'once LMS plays it');
};

subtest 'an emptied playlist that gets Qobuz tracks: the app follows' => sub {
	my $t = setup();
	$t->{player}->loadInLms();
	later($t);
	$t->{player}->playInLms(@OTHER);
	later($t);

	my ($load) = map { $_->{ctrl_srvr_queue_load_tracks} } sentOfType($t, MSG_QUEUE_LOAD_TRACKS());
	is_deeply($load && $load->{track_ids}, [ 2001, 2002, 2003 ], 'the Qobuz tracks are sent to the apps');
	is_deeply([ sentOfType($t, MSG_SET_ACTIVE_RENDERER()) ], [], 'the player stays the active one');
};

subtest 'play in the app before LMS plays the other tracks brings the queue back (issue #1)' => sub {
	for my $play (
		[ 'just play', { playing_state => PLAYING_PLAYING() } ],
		[ 'play with the track', { playing_state => PLAYING_PLAYING(), current_track => $ALBUM[1], next_track => $ALBUM[2] } ],
	) {
		my ($name, $body) = @$play;
		my $t = setup();
		$t->{player}->loadInLms(@LOCAL);
		later($t);

		app($t, MSG_SET_STATE(), { %$body, queue_version => $VERSION });

		is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, "$name: LMS holds the queue again");
		is($t->{player}->url, $ALBUM_URLS[1], "$name: at the track it played");
		is($t->{player}->{time}, 45, "$name: where it was");
		is($t->{player}->{mode}, 'play', "$name: playing");
		is(reported($t)->{playing_state}, PLAYING_PLAYING(), "$name: the app is told");

		later($t);
		is($t->{player}->url, $ALBUM_URLS[1], "$name: and that is not taken for another change in LMS");
	}
};

subtest 'a playlist with other tracks among the Qobuz ones: the player steps back once LMS plays them' => sub {
	my $t = setup();
	$t->{player}->playInLms($OTHER[0], $LOCAL[0]);
	later($t);

	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [], 'nothing is sent to the apps');
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app shows the queue paused');
	is_deeply([ sentOfType($t, MSG_SET_ACTIVE_RENDERER()) ], [], 'while LMS plays a Qobuz track');

	$t->{player}->{index} = 1;
	later($t);
	is_deeply([ map { $_->{ctrl_srvr_set_active_renderer} } sentOfType($t, MSG_SET_ACTIVE_RENDERER()) ],
		[ { renderer_id => -1 } ], 'it steps back at the other track');
};

# Picking the player while another device plays: the cloud doesn't always
# say where (seen with the web player); the player continues from that
# device's last state.

subtest 'picked while another device plays, the cloud says nothing: it continues there' => sub {
	for my $case ([ 'second track', 1, $ALBUM_URLS[1] ], [ 'first track, item 0', 0, $ALBUM_URLS[0] ]) {
		my ($name, $item, $url) = @$case;
		my $t = joined();
		playsElsewhere($t, PLAYING_PLAYING(), $item, 20_000);
		$now += 3;

		# in the order the cloud sends them
		app($t, MSG_SET_ACTIVE(), { active => 1 });
		app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

		is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, "$name: LMS holds the queue");
		is($t->{player}->url, $url, "$name: at the track the device played");
		is($t->{player}->{time}, 23, "$name: where it is by now");
		is($t->{player}->{mode}, 'play', "$name: playing");

		later($t);
		is(reported($t)->{playing_state}, PLAYING_PLAYING(), "$name: the app is told");
		is(reported($t)->{current_queue_item_id}, $item, "$name: that track");
	}
};

subtest 'picked while another device plays, the cloud says where: that wins' => sub {
	my $t = joined();
	playsElsewhere($t, PLAYING_PLAYING(), 1, 20_000);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_position => 5_000,
	                            current_track => $ALBUM[2], queue_version => $VERSION });

	is($t->{player}->url, $ALBUM_URLS[2], 'its track');
	isnt($t->{player}->{mode}, 'play', 'not playing');
	later($t);
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app is told: paused');
	is(reported($t)->{current_position}->{value}, 5_000, 'at its position');
};

subtest 'picked while another device plays, the cloud says the track, paused, no position: it plays on' => sub {
	my $t = joined();
	playsElsewhere($t, PLAYING_PLAYING(), 1, 20_000);
	$now += 3;

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_track => $ALBUM[1],
	                            next_track => $ALBUM[2], queue_version => $VERSION });

	is($t->{player}->url, $ALBUM_URLS[1], 'the track the device played');
	is($t->{player}->{time}, 23, 'where it is by now');
	is($t->{player}->{mode}, 'play', 'playing');

	# later, a pause is a pause
	$now += 10;
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });
	is($t->{player}->{mode}, 'pause', 'paused later on');
};

subtest 'switched away and picked again while the other device plays: it continues there' => sub {
	my $t = setup();
	app($t, MSG_SET_ACTIVE(), {});
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 13 });
	is($t->{player}->{mode}, 'pause', 'paused when switched away');

	playsElsewhere($t, PLAYING_PLAYING(), 1, 46_000);
	$now += 2;
	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

	is($t->{player}->url, $ALBUM_URLS[1], 'the track the device played');
	is($t->{player}->{time}, 48, 'where it is by now');
	is($t->{player}->{mode}, 'play', 'playing');
	is(reported($t)->{current_position}->{value}, 48_000, 'the app is told where, even before the stream opens');
};

# The web player, paused, then the player picked: the cloud says nothing
# more, and the apps showed the queue from its start.
subtest 'picked while another device is paused, the cloud says nothing: it waits there, paused' => sub {
	my $t = joined();
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);
	$now += 3;

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

	is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
	is($t->{player}->url, $ALBUM_URLS[1], 'at the track the device was paused at');
	is($t->{player}->{mode}, 'stop', 'waiting there, not a sound');
	ok(!grep({ /^playlist index .* undef$/ || /^pause/ } @{ $t->{player}->{commands} }), 'never started');

	later($t);
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app is told: paused');
	is(reported($t)->{current_queue_item_id}, 1, 'at that track');
	is(reported($t)->{current_position}->{value}, 20_000, 'where it was paused, not later');
	is(reported($t)->{duration}, 240_000, 'with its duration, or the apps show 0:00');

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING() });
	is($t->{player}->url, $ALBUM_URLS[1], 'play in the app: that track');
	is($t->{player}->{time}, 20, 'from where it was paused');
	is($t->{player}->{mode}, 'play', 'plays');
};

subtest 'cued, then another track played: a stop in LMS later is a stop' => sub {
	my $t = joined();
	my $player = $t->{player};
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);
	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_track => $ALBUM[2],
	                            current_position => 0, queue_version => $VERSION });
	is($player->url, $ALBUM_URLS[2], 'the track picked in the app');
	is($player->{mode}, 'play', 'plays');
	later($t);

	$player->{mode} = 'stop';
	later($t);
	is(reported($t)->{playing_state}, PLAYING_STOPPED(), 'the app is told: stopped, not paused where it waited');
};

subtest 'cued, a seek in the app moves where play starts' => sub {
	my $t = joined();
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);
	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

	app($t, MSG_SET_STATE(), { current_position => 90_000 });
	is($t->{player}->{mode}, 'stop', 'still waiting');
	later($t);
	is(reported($t)->{current_position}->{value}, 90_000, 'the app is told the new position');

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING() });
	is($t->{player}->{time}, 90, 'play starts there');
};

# Being picked doesn't change what we hear.

# LMS plays the album the apps have as their queue, e.g. after the player
# joined again: the cloud sends where the queue was before.
subtest 'picked while LMS plays the queue: it plays on, where it is' => sub {
	my $t = joined();
	my $player = $t->{player};
	$player->playInLms(@ALBUM_URLS);
	$player->{index} = 2;
	$player->{time}  = 50;
	$player->{commands} = [];

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_position => 72_000,
	                            current_track => $ALBUM[1], next_track => $ALBUM[2], queue_version => $VERSION });

	is($player->url, $ALBUM_URLS[2], 'the track LMS plays');
	is($player->{time}, 50, 'where it is');
	is($player->{mode}, 'play', 'playing');
	is_deeply($player->{commands}, [], 'LMS untouched');
	ok(!sentOfType($t, MSG_QUEUE_LOAD_TRACKS()), 'the queue stays');

	later($t);
	is(reported($t)->{playing_state}, PLAYING_PLAYING(), 'the app is told: playing');
	is(reported($t)->{current_queue_item_id}, 2, 'that track');
	is(reported($t)->{current_position}->{value}, 50_000, 'where LMS is');

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });
	is($player->{mode}, 'pause', 'later on, a pause in the app pauses');
};

# LMS holds only the tracks it can play.
subtest 'picked while LMS plays the queue without a track it can\'t play: it is the queue' => sub {
	my $t = joined();
	my $player = $t->{player};
	$t->{renderer}->{urls}->{ $ALBUM[1]->{track_id} } = '';
	$player->playInLms(@ALBUM_URLS[0, 2]);
	$player->{index} = 1;

	app($t, MSG_SET_ACTIVE(), { active => 1 });

	ok(!sentOfType($t, MSG_QUEUE_LOAD_TRACKS()), 'the queue stays');
	is_deeply($player->{playlist}, [ @ALBUM_URLS[0, 2] ], 'LMS untouched');
	later($t);
	is(reported($t)->{current_queue_item_id}, 2, 'the app is told the track LMS plays');
};

# The cloud doesn't always send its old state with the pick.
subtest 'picked while LMS plays the queue, then paused in the app at once: it pauses' => sub {
	my $t = joined();
	my $player = $t->{player};
	$player->playInLms(@ALBUM_URLS);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	$now += 1;
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });

	is($player->{mode}, 'pause', 'paused');
};

for my $other ([ 'paused', PLAYING_PAUSED() ], [ 'playing too', PLAYING_PLAYING() ]) {
	my ($name, $playing) = @$other;
	subtest "picked while LMS plays other Qobuz tracks, the other device $name: LMS plays on, they become the queue" => sub {
		my $t = joined();
		my $player = $t->{player};
		playsElsewhere($t, $playing, 1, 20_000);
		$player->playInLms(@OTHER);
		$player->{index} = 1;
		$player->{time}  = 12;

		app($t, MSG_SET_ACTIVE(), { active => 1 });
		app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

		is_deeply($player->{playlist}, \@OTHER, 'LMS keeps its playlist');
		is($player->url, $OTHER[1], 'and track');
		is($player->{time}, 12, 'and position');
		is($player->{mode}, 'play', 'playing');

		my ($load) = map { $_->{ctrl_srvr_queue_load_tracks} } sentOfType($t, MSG_QUEUE_LOAD_TRACKS());
		is_deeply($load->{track_ids}, [ 2001, 2002, 2003 ], 'the apps get it as their queue');
		is($load->{queue_position}, 1, 'at the track LMS plays');
	};
}

# What the cloud sends, in this order: the old queue's place, maybe twice,
# the new queue, its start, paused as the old one was, and no track at all.
subtest 'picked while LMS plays other Qobuz tracks: it plays on, as the new queue' => sub {
	for my $places (1, 2) {
		my $t = joined();
		my $player = $t->{player};
		$player->playInLms(@OTHER);
		$player->{time} = 15;

		app($t, MSG_SET_ACTIVE(), { active => 1 });
		app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_position => 0, current_track => $ALBUM[0],
		                            next_track => $ALBUM[1], queue_version => $VERSION }) for 1 .. $places;

		my ($load) = map { $_->{ctrl_srvr_queue_load_tracks} } sentOfType($t, MSG_QUEUE_LOAD_TRACKS());
		my @queue = map { { queue_item_id => $_, track_id => 2001 + $_ } } 0 .. 2;
		app($t, MSG_QUEUE_TRACKS_LOADED(), { queue_version => $VERSION, tracks => \@queue, action_uuid => $load->{action_uuid} });
		app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_track => $queue[0], next_track => $queue[1], queue_version => $VERSION });
		app($t, MSG_SET_STATE(), { next_track => $queue[1], queue_version => $VERSION });
		app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@queue });

		is_deeply($player->{commands}, [], "LMS is left as it is ($places)");
		is($player->{mode}, 'play', 'it plays on');
		is(reported($t)->{playing_state}, PLAYING_PLAYING(), 'the app shows it playing');

		app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });
		is($player->{mode}, 'pause', 'a pause in the app right after still counts');
	}
};

subtest 'picked while both play, the settings say the app wins: its music moves over' => sub {
	local $FakePrefs::whenBothPlay = 'app';
	my $t = joined();
	my $player = $t->{player};
	playsElsewhere($t, PLAYING_PLAYING(), 1, 20_000);
	$player->playInLms(@OTHER);
	$now += 3;

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

	is_deeply($player->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
	is($player->url, $ALBUM_URLS[1], 'the track the device played');
	is($player->{time}, 23, 'where it is by now');
	is($player->{mode}, 'play', 'playing');
	ok(!sentOfType($t, MSG_QUEUE_LOAD_TRACKS()), 'the queue stays');
};

subtest 'the app winning is about a tie: with the app paused, LMS plays on' => sub {
	local $FakePrefs::whenBothPlay = 'app';
	my $t = joined();
	my $player = $t->{player};
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);
	$player->playInLms(@OTHER);

	app($t, MSG_SET_ACTIVE(), { active => 1 });

	is_deeply($player->{playlist}, \@OTHER, 'LMS keeps its playlist');
	is($player->{mode}, 'play', 'playing');
};

# LMS plugins also stamp the playlist when a track's details arrive (the
# Deezer plugin does when a track starts): not a change of the playlist.
subtest 'picked while LMS plays something else, its tracks moving on: the player stays picked' => sub {
	my $t = joined();
	my $player = $t->{player};
	$player->playInLms(@LOCAL);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	later($t);
	$player->{index} = 1;
	$player->{updated}++;
	later($t);

	ok($t->{renderer}->{active}, 'still picked');
	ok(!sentOfType($t, MSG_SET_ACTIVE_RENDERER()), 'no stepping back');
	is($player->{mode}, 'play', 'LMS plays on');
};

subtest 'picked while LMS plays something else: the app shows its queue paused where it was' => sub {
	my $t = joined();
	$t->{player}->playInLms(@LOCAL);
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	later($t);

	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'paused');
	is(reported($t)->{current_queue_item_id}, 1, 'at the track the device was at');
	is(reported($t)->{current_position}->{value}, 20_000, 'and position');
	is(reported($t)->{duration}, 200_000, 'with its duration, or the apps show 0:00');
};

# The cloud repeats the next track at each report without it: dozens of
# messages a second, for as long as the player was picked.
subtest 'picked while LMS plays something else, the cloud names the next track: the player reports it' => sub {
	my $t = joined();
	$t->{player}->playInLms(@LOCAL);
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { next_track => $ALBUM[2], queue_version => $VERSION });

	is(reported($t)->{next_queue_item_id}, 2, 'the next track');
	is(reported($t)->{current_queue_item_id}, 1, 'still at the track the device was at');
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'paused');
	is($t->{player}->{mode}, 'play', 'LMS plays on');
};

subtest 'picked while LMS plays something else: it plays on' => sub {
	my $t = joined();
	my $player = $t->{player};
	$player->playInLms(@LOCAL);

	app($t, MSG_SET_ACTIVE(), { active => 1 });

	is_deeply($player->{playlist}, \@LOCAL, 'LMS keeps its playlist');
	is($player->{mode}, 'play', 'playing');
};

subtest 'picked while LMS is paused and another device plays: the music comes over' => sub {
	my $t = joined();
	my $player = $t->{player};
	$player->playInLms(@OTHER);
	$player->{mode} = 'pause';
	playsElsewhere($t, PLAYING_PLAYING(), 1, 20_000);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });

	is_deeply($player->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
	is($player->url, $ALBUM_URLS[1], 'the track the device played');
	is($player->{mode}, 'play', 'playing');
};

subtest 'picked while another device is paused, the cloud names the track, no position: it waits there' => sub {
	my $t = joined();
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_track => $ALBUM[1],
	                            next_track => $ALBUM[2], queue_version => $VERSION });

	is($t->{player}->url, $ALBUM_URLS[1], 'at the track the device was paused at');
	isnt($t->{player}->{mode}, 'play', 'not playing');
	later($t);
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app is told: paused');
	is(reported($t)->{current_position}->{value}, 20_000, 'where the device was');
};

subtest 'picked while another device is paused, the cloud says where: that wins' => sub {
	my $t = joined();
	playsElsewhere($t, PLAYING_PAUSED(), 1, 20_000);

	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED(), current_position => 5_000,
	                            current_track => $ALBUM[2], queue_version => $VERSION });

	is($t->{player}->url, $ALBUM_URLS[2], 'its track');
	isnt($t->{player}->{mode}, 'play', 'not playing');
	later($t);
	is(reported($t)->{current_position}->{value}, 5_000, 'the app is told its position');
};

subtest 'the apps show the icon picked in the settings' => sub {
	my $t = joined();
	is($t->{renderer}->_deviceInfo->{type}, 1, 'a speaker unless picked otherwise');

	local $FakePrefs::deviceType = 'HEADPHONES';
	is($t->{renderer}->_deviceInfo->{type}, 8, 'headphones when picked');

	local $FakePrefs::deviceType = 'GRAMOPHONE';
	is($t->{renderer}->_deviceInfo->{type}, 1, 'a speaker for an unknown icon');
};

subtest 'volume cannot be changed if player volume is fixed' => sub {
	my $t = joined();
	is($t->{renderer}->_deviceInfo->{capabilities}->{volume_remote_control}, 2, 'by default the volume can be changed');

	local $FakePrefs::digitalVolumeControl = '0';
	is($t->{renderer}->_deviceInfo->{capabilities}->{volume_remote_control}, 1, 'when volume is fixed, it cannot be changed via the Qobuz app');

	local $FakePrefs::digitalVolumeControl = '1';
	is($t->{renderer}->_deviceInfo->{capabilities}->{volume_remote_control}, 2, 'if the player volume can be changed, it can also be changed via the Qobuz app');
};

subtest 'the apps learn of a fixed volume while they play on the player' => sub {
	my $t = setup();

	local $FakePrefs::digitalVolumeControl = '0';
	$t->{renderer}->reportDeviceInfo;

	my ($update) = map { $_->{rndr_srvr_device_info_updated} } sentOfType($t, MSG_RNDR_DEVICE_INFO_UPDATED());
	is($update->{device_info}->{capabilities}->{volume_remote_control}, 1, 'the volume can no longer be changed');
	is($t->{renderer}->status, 'active', 'the app still plays on it');
	is_deeply($t->{player}->{commands}, [], 'nothing changes in LMS');
};

subtest 'the app gets the quality of the stream being played' => sub {
	my $t = setup();
	my $player = $t->{player};
	$player->{song} = FakeSong->new(FakeTrack->new($ALBUM_URLS[1], 2), {
		mime => 'audio/flac', samplerate => 96, samplesize => 24,
	});
	local $Plugins::Qobuz::API::fileInfo = {
		format_id => 7, sampling_rate => 96, bit_depth => 24,
		mime_type => 'audio/flac', channels => 2,
	};
	@{ $t->{sent} } = ();

	later($t);
	my @quality = fileQualities($t);
	is(scalar @quality, 1, 'one file-quality report');
	is_deeply($quality[0], {
		sampling_rate => 96_000, bit_depth => 24, nb_channels => 2,
		audio_quality => QUALITY_HIRES_LEVEL1(),
	}, 'the actual Hi-Res stream, in protocol units');

	later($t);
	my @again = fileQualities($t);
	is(scalar @again, 1, 'the same stream is not reported every second');
};

subtest 'MP3 quality does not require a bit depth' => sub {
	my $t = setup();
	$t->{player}->{song} = FakeSong->new(FakeTrack->new($ALBUM_URLS[1]), {
		mime => 'audio/mpeg', samplerate => 44.1, channels => 2,
	});
	local $Plugins::Qobuz::API::fileInfo = {
		format_id => 27, sampling_rate => 192, bit_depth => 24,
		mime_type => 'audio/flac', channels => 2,
	};
	@{ $t->{sent} } = ();

	later($t);
	my ($quality) = fileQualities($t);
	is_deeply($quality, {
		sampling_rate => 44_100, nb_channels => 2, audio_quality => QUALITY_MP3(),
	}, 'MP3 is reported without inventing a bit depth');
};

subtest 'a fallback stream is reported instead of the cached maximum' => sub {
	my $t = setup();
	$t->{player}->{song} = FakeSong->new(FakeTrack->new($ALBUM_URLS[1]), {
		mime => 'audio/flac', samplerate => 44.1, samplesize => 16, channels => 2,
	});
	local $Plugins::Qobuz::API::fileInfo = {
		format_id => 27, sampling_rate => 192, bit_depth => 24,
		mime_type => 'audio/flac', channels => 2,
	};
	@{ $t->{sent} } = ();

	later($t);
	my ($quality) = fileQualities($t);
	is_deeply($quality, {
		sampling_rate => 44_100, bit_depth => 16, nb_channels => 2,
		audio_quality => QUALITY_CD(),
	}, 'the lower stream wins over stale file info');

	# A retry of the same track can change quality without changing tracks.
	$t->{player}->{song}{data} = {
		mime => 'audio/flac', samplerate => 192, samplesize => 24, channels => 2,
	};
	later($t);
	my @quality = fileQualities($t);
	is(scalar @quality, 2, 'a same-track quality change is reported');
	is($quality[1]->{audio_quality}, QUALITY_HIRES_LEVEL3(), 'the new stream quality is sent');
};

subtest 'file quality waits for stream metadata and ignores another song' => sub {
	my $t = setup();
	local $Plugins::Qobuz::API::fileInfo = {
		format_id => 6, sampling_rate => 44.1, bit_depth => 16,
		mime_type => 'audio/flac', channels => 2,
	};

	# Cache alone is not proof of what LMS is playing.
	@{ $t->{sent} } = ();
	later($t);
	is_deeply([ fileQualities($t) ], [], 'cache alone does not produce a report');

	# A song which has not opened its stream yet must not use the cache either.
	$t->{player}->{song} = FakeSong->new(FakeTrack->new($ALBUM_URLS[1]), {});
	@{ $t->{sent} } = ();
	later($t);
	is_deeply([ fileQualities($t) ], [], 'an unopened stream does not report the cache maximum');

	$t->{player}->{song}{data} = {
		mime => 'audio/flac', samplerate => 44.1, samplesize => 16, channels => 2,
	};
	$t->{player}->{mode} = 'stop';
	@{ $t->{sent} } = ();
	later($t);
	is_deeply([ fileQualities($t) ], [], 'a stopped player does not report quality');

	# Once the actual stream metadata exists, the report is sent.
	$t->{player}->{mode} = 'play';
	@{ $t->{sent} } = ();
	later($t);
	my @quality = fileQualities($t);
	is(scalar @quality, 1, 'late stream metadata is reported');
	is($quality[0]->{audio_quality}, QUALITY_CD(), 'CD quality');

	$t->{player}->{song} = FakeSong->new(FakeTrack->new($ALBUM_URLS[2]), {
		mime => 'audio/flac', samplerate => 96, samplesize => 24, channels => 2,
	});
	@{ $t->{sent} } = ();
	later($t);
	is_deeply([ fileQualities($t) ], [], 'metadata for another track is ignored');
};

subtest 'file quality has the Connect protobuf shape' => sub {
	my $body = {
		sampling_rate => 96_000, bit_depth => 24, nb_channels => 2,
		audio_quality => QUALITY_HIRES_LEVEL1(),
	};
	my $message = Plugins::QobuzConnect::Messages->message(
		MSG_RNDR_FILE_AUDIO_QUALITY_CHANGED(), $body);
	my $frame = Plugins::QobuzConnect::Messages->payload(1, 1, $message);
	my $bytes = Plugins::QobuzConnect::Messages->encodeFrames($frame);
	my @frames = Plugins::QobuzConnect::Messages->decodeFrames($bytes);
	my @messages = Plugins::QobuzConnect::Messages->messages($frames[0][1]);
	is_deeply($messages[0]->{rndr_srvr_file_audio_quality_changed}, $body,
		'the type 26 body survives encoding and decoding');
};

# ---- the connection ----

# The cloud takes the player into the session, then drops it: after
# `lasted` seconds, each time. The seconds it then waits before each new try.
sub retriesAfterDrops {
	my ($lasted, $drops) = @_;

	my $t = joined();
	my $renderer = $t->{renderer};
	$renderer->{attempt} = 0;
	@Slim::Utils::Timers::set = ();

	for (1 .. $drops) {
		$renderer->{openedAt} = time() - $lasted;
		app($t, MSG_ADD_RENDERER(), { renderer_id => 14, device_info => { device_uuid => $renderer->_deviceUuid } });
		$renderer->_closed('the server disconnected us');
	}

	return map { sprintf '%.1f', $_->[0] - $now }
		grep { $_->[1] == \&Plugins::QobuzConnect::Renderer::_connect } @Slim::Utils::Timers::set;
}

subtest 'dropped right after it joined, the player waits longer each time' => sub {
	is_deeply([ retriesAfterDrops(1, 5) ], [ '0.1', '0.2', '0.5', '1.0', '2.0' ]);
};

subtest 'dropped after it was in the session for a while, the player is back at once' => sub {
	is_deeply([ retriesAfterDrops(60, 3) ], [ '0.1', '0.1', '0.1' ]);
};

# A player whose socket to the cloud just opened: it asked to join the
# session, and waits to be added.
sub joining {
	my $t = joined();
	my $renderer = $t->{renderer};
	$renderer->{rendererId} = undef;
	$renderer->{status} = 'connecting';
	$renderer->{ws} = $t->{ws} = bless {}, 'FakeSocket';
	@Slim::Utils::Timers::set = ();
	$renderer->_opened('jwt');
	return $t;
}

sub timersFor {
	my ($code) = @_;
	return grep { $_->[1] == $code } @Slim::Utils::Timers::set;
}

subtest 'the cloud never adds the player: it tries again, and says why' => sub {
	my $t = joining();
	my $renderer = $t->{renderer};

	my ($timeout) = timersFor(\&Plugins::QobuzConnect::Renderer::_joinTimeout);
	is($timeout && $timeout->[0] - $now, 15, 'it waits 15 seconds');

	app($t, MSG_ERROR(), { code => 'E42', message => 'no more devices' });
	$renderer->_joinTimeout;

	ok($t->{ws}->{closed}, 'the socket is closed');
	is($renderer->status, 'connecting', 'it is still connecting');
	is(scalar timersFor(\&Plugins::QobuzConnect::Renderer::_connect), 1, 'it tries again');
	like($renderer->lastError, qr/did not add the player.*15 seconds.*E42: no more devices/, 'the settings can say why');
};

subtest 'the cloud adds the player in time: it stays' => sub {
	my $t = joining();
	my $renderer = $t->{renderer};
	$renderer->{lastError} = 'connect failed: timeout';

	app($t, MSG_ADD_RENDERER(), { renderer_id => 14, device_info => { device_uuid => $renderer->_deviceUuid } });
	$renderer->_joinTimeout;

	ok(!$t->{ws}->{closed}, 'the socket stays open');
	is($renderer->status, 'ready', 'it is in the apps');
	is($renderer->lastError, undef, 'no error to show any more');
};

subtest 'connected again after a lost connection, the player joins as the first time' => sub {
	my $t = joining();
	my $renderer = $t->{renderer};

	app($t, MSG_SESSION_STATE(), { session_uuid => 'u' x 16, queue_version => $VERSION });
	app($t, MSG_ADD_RENDERER(), { renderer_id => 14, device_info => { device_uuid => $renderer->_deviceUuid } });
	$renderer->_closed('the server went silent');

	@{ $t->{sent} } = ();
	$renderer->{ws} = bless {}, 'FakeSocket';
	$renderer->_opened('jwt');

	my ($join) = map { $_->{ctrl_srvr_join_session} } sentOfType($t, MSG_JOIN_SESSION());
	ok($join, 'it asks to join');
	ok(!exists $join->{session_uuid}, 'without the session it was in: Qobuz refuses to join that one');
};

package FakeSocket;
sub send   { }
sub isOpen { 1 }
sub close  { $_[0]->{closed} = 1 }

package main;

# Being picked doesn't change what we hear: LMS plays on if it played, else
# the app's music comes over, playing or paused as it was. Every mix of the
# two, against a cloud that answers as the real one was seen to, see FakeCloud.
{
	my %lms = (
		'plays the queue'                  => sub { $_[0]->playInLms(@ALBUM_URLS); $_[0]->{index} = 1 },
		'plays another track of the queue' => sub { $_[0]->playInLms(@ALBUM_URLS); $_[0]->{index} = 2 },
		'plays other Qobuz tracks'         => sub { $_[0]->playInLms(@OTHER); $_[0]->{index} = 1 },
		'plays local files'                => sub { $_[0]->playInLms(@LOCAL) },
		'is paused in the queue'           => sub { $_[0]->playInLms(@ALBUM_URLS); $_[0]->{mode} = 'pause' },
		'is paused in other Qobuz tracks'  => sub { $_[0]->playInLms(@OTHER); $_[0]->{mode} = 'pause' },
		'is paused in local files'         => sub { $_[0]->playInLms(@LOCAL); $_[0]->{mode} = 'pause' },
		'is empty'                         => sub { },
	);
	my %app = ('plays' => PLAYING_PLAYING(), 'is paused' => PLAYING_PAUSED());

	for my $lms (sort keys %lms) {
		for my $app (sort keys %app) {
			for my $wins ('lms', 'app') {
				my $kept = $lms =~ /^plays/ && !($app eq 'plays' && $wins eq 'app');
				my @says = ('nothing', 'the track');
				# only seen with these
				push @says, 'the track and position' if $app eq 'is paused';
				push @says, 'the track twice' if $kept && $lms =~ /other Qobuz/;

				for my $says (@says) {
					subtest "picked while LMS $lms, the app $app, $wins wins a tie, the cloud says $says" => sub {
						local $FakePrefs::whenBothPlay = $wins;
						my $t = joined();
						my $player = $t->{player};
						$lms{$lms}->($player);
						$player->{time} = 15;
						playsElsewhere($t, $app{$app}, 1, 20_000);

						my $cloud = FakeCloud->new($t, $says);
						$cloud->pick;
						ok($cloud->{quiet}, 'the player and the cloud come to rest');

						my $state = reported($t);
						if ($kept) {
							is_deeply($player->{commands}, [], 'LMS is left as it is');
							is($player->{mode}, 'play', 'playing');
							is($state->{playing_state}, $lms =~ /local/ ? PLAYING_PAUSED() : PLAYING_PLAYING(), 'the app shows it');
							is($state->{current_queue_item_id}, $lms =~ /local/ ? 1 : $player->{index}, 'at the right track');
						}
						else {
							is_deeply($player->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
							is($player->url, $ALBUM_URLS[1], 'at the track of the app');
							$app eq 'plays' ? is($player->{mode}, 'play', 'playing') : isnt($player->{mode}, 'play', 'not playing');
							is($state->{playing_state}, $app{$app}, 'the app shows it');
							is($state->{current_position}->{value}, 20_000, 'where it was');
						}

						# from there on, the app controls it
						$now += 5;
						$cloud->say(MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });
						my $local = $kept && $lms =~ /local/;
						$local ? is($player->{mode}, 'play', 'a pause is for the queue, not for what LMS plays')
							: isnt($player->{mode}, 'play', 'pause pauses');
						$cloud->say(MSG_SET_STATE(), { playing_state => PLAYING_PLAYING() });
						is($player->{mode}, 'play', 'play plays');
						is($player->url, $ALBUM_URLS[1], 'the queue, where it was') if $local;

						my $track = $cloud->{queue}->[2];
						$cloud->say(MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_position => 0,
						                               current_track => $track, queue_version => $VERSION });
						is($player->url, "qobuz://$track->{track_id}.flac", 'a track picked in the app plays');
						ok($cloud->{quiet}, 'at rest again');
					};
				}
			}
		}
	}
}

# The cloud then has no active device: what LMS holds is the only place there is.
for my $mode ('play', 'pause') {
	for my $says ('nothing', 'the track', 'the track and position') {
		subtest "connection lost in LMS mode $mode, picked again, the cloud says $says: it goes on as it was" => sub {
			my $t = setup();
			my ($player, $renderer) = @$t{qw(player renderer)};
			$player->{mode} = $mode;
			later($t);

			$renderer->_closed('the server went silent');
			app($t, MSG_ADD_RENDERER(), { renderer_id => 14, device_info => { device_uuid => $renderer->_deviceUuid } });
			app($t, MSG_SESSION_STATE(), { active_renderer_id => -1, playing_state => PLAYING_PAUSED(), queue_version => $VERSION });
			app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@ALBUM });
			$now += 10;

			my $cloud = FakeCloud->new($t, $says);
			$cloud->{position} = 45_000;
			$cloud->pick;

			is_deeply($player->{playlist}, \@ALBUM_URLS, 'the queue');
			is($player->url, $ALBUM_URLS[1], 'at its track');
			is($player->{time}, 45, 'where it was');
			is($player->{mode}, $mode, $mode);
			my $state = reported($t);
			is($state->{playing_state}, $mode eq 'play' ? PLAYING_PLAYING() : PLAYING_PAUSED(), 'the app shows it');
			is($state->{current_queue_item_id}, 1, 'at its track');
			is($state->{current_position}->{value}, 45_000, 'where it was');
			ok($cloud->{quiet}, 'the player and the cloud come to rest');

			$now += 5;
			$cloud->say(MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });
			is($player->{mode}, 'pause', 'pause pauses');
			$cloud->say(MSG_SET_STATE(), { playing_state => PLAYING_PLAYING() });
			is($player->{mode}, 'play', 'play plays');
			is($player->url, $ALBUM_URLS[1], 'from there');
			is($player->{time}, 45, 'at the position');
		};
	}
}

subtest 'picked with no device active, LMS paused in something else: the queue comes, not playing' => sub {
	for my $held (\@OTHER, \@LOCAL) {
		my $t = joined();
		my $player = $t->{player};
		$player->playInLms(@$held);
		$player->{mode} = 'pause';
		app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => -1 });

		my $cloud = FakeCloud->new($t, 'the track');
		$cloud->pick;

		is_deeply($player->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
		is($player->url, $ALBUM_URLS[1], 'at the track the cloud says');
		isnt($player->{mode}, 'play', 'not playing');
	}
};

subtest 'picked with other Qobuz tracks, switched away, and picked again with others: it plays on each time' => sub {
	my $t = joined();
	my $player = $t->{player};
	my $cloud = FakeCloud->new($t, 'the track');

	for my $n (1 .. 3) {
		$player->playInLms(map { "qobuz://${n}00$_.flac" } 1 .. 3);
		$player->{commands} = [];
		$cloud->pick;

		is_deeply($player->{commands}, [], "LMS is left as it is ($n)");
		is(reported($t)->{playing_state}, PLAYING_PLAYING(), "the app shows it playing ($n)");
		is_deeply([ map { $_->{track_id} } @{ $cloud->{queue} } ], [ map { "${n}00$_" } 1 .. 3 ], "its tracks ($n)");

		later($t);
		app($t, MSG_SET_ACTIVE(), {});
		app($t, MSG_ACTIVE_RENDERER_CHANGED(), { value => 13 });
		is($player->{mode}, 'pause', "switching away pauses it ($n)");
	}
};

done_testing;

# The Qobuz cloud, as far as a pick goes, as recorded with the real one: it
# may name the place of its queue, paused, whatever the device before did; loads tracks for everyone and names their start, paused too; and
# corrects a player that reports another next track than it has.
package FakeCloud;

sub new {
	my ($class, $t, $says) = @_;
	return bless { t => $t, says => $says, queue => [@ALBUM], at => 1, position => 20_000, quiet => 1 }, $class;
}

sub pick {
	my ($self) = @_;

	@{ $self->{t}->{sent} } = ();
	$self->{seen} = 0;
	main::app($self->{t}, main::MSG_SET_ACTIVE(), { active => 1 });
	main::app($self->{t}, main::MSG_ACTIVE_RENDERER_CHANGED(), { value => 14 });
	my $says = $self->{says};
	$self->_place($says =~ /position/ ? (current_position => $self->{position}) : ()) if $says ne 'nothing';
	$self->_place if $says =~ /twice/;
	$self->_answer;
}

sub say {
	my ($self, $type, $body) = @_;
	main::app($self->{t}, $type, $body);
	$self->_answer;
}

sub _answer {
	my ($self) = @_;

	my $answers = 0;
	my $sent = $self->{t}->{sent};
	while ($self->{seen} < @$sent && $answers < 20) {
		my $message = $sent->[ $self->{seen}++ ];
		if (my $load = $message->{ctrl_srvr_queue_load_tracks}) {
			$self->_load($load);
			$answers++;
		}
		elsif (my $update = $message->{rndr_srvr_state_updated}) {
			$answers += $self->_correctNext($update->{state});
		}
	}
	$self->{quiet} = $answers < 20;
}

sub _load {
	my ($self, $load) = @_;

	my $i = 0;
	$self->{queue} = [ map { _track($i++, $_) } @{ $load->{track_ids} } ];
	$self->{at} = $load->{queue_position} || 0;

	main::app($self->{t}, main::MSG_QUEUE_TRACKS_LOADED(), { queue_version => $VERSION, tracks => $self->{queue},
		queue_position => $self->{at}, action_uuid => $load->{action_uuid} });
	$self->_place;
	main::app($self->{t}, main::MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => $self->{queue} });
}

sub _place {
	my ($self, @position) = @_;
	my ($current, $next) = @{ $self->{queue} }[ $self->{at}, $self->{at} + 1 ];
	main::app($self->{t}, main::MSG_SET_STATE(), { playing_state => main::PLAYING_PAUSED(), current_track => $current, @position,
		$next ? (next_track => $next) : (), queue_version => $VERSION });
}

sub _correctNext {
	my ($self, $state) = @_;

	my $queue = $self->{queue};
	my ($at) = grep { ($queue->[$_]->{queue_item_id} || 0) == ($state->{current_queue_item_id} || 0) } 0 .. $#$queue;
	my $next = defined $at && $queue->[ $at + 1 ] or return 0;
	return 0 if $next->{queue_item_id} == $state->{next_queue_item_id};

	main::app($self->{t}, main::MSG_SET_STATE(), { next_track => $next, queue_version => $VERSION });
	return 1;
}

# proto3 leaves out item 0
sub _track { return { $_[0] ? (queue_item_id => $_[0]) : (), track_id => $_[1] } }
