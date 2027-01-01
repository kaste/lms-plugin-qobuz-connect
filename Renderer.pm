package Plugins::QobuzConnect::Renderer;

# One LMS player as a Qobuz Connect device. It joins the Qobuz Connect
# session of the account the Qobuz plugin assigns to the player; when an app
# picks it, the Connect queue is copied into the player's playlist, in play
# order, and LMS plays it like any other Qobuz playlist. App commands become
# LMS commands, and we report whichever queue item LMS is playing.
#
# LMS has controls of its own. When they put other Qobuz tracks into the
# playlist, those become the Connect queue, and the apps follow. Once LMS
# plays anything else, the player steps back, as a receiver switched to
# another source does: the apps get the queue where LMS left it and play it
# on themselves, until someone picks the player again. Until that something
# else plays, the apps show the queue paused; playing in an app, or loading
# something there, brings the queue back.
#
# Being picked doesn't change what we hear: LMS playing plays on, and only
# play in an app then brings the queue; otherwise the queue comes over, as
# it was on the device the app played on. See _activate.

use strict;

use Digest::MD5 qw(md5);
use JSON::XS::VersionOneAndTwo;
use Scalar::Util qw(weaken);
use Time::HiRes;

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::QobuzConnect::Messages;
use Plugins::QobuzConnect::WebSocket;

use constant M => 'Plugins::QobuzConnect::Messages';

use constant API_URL => 'https://www.qobuz.com/api.json/0.2/';

# seconds between connection attempts; a connection that lasted starts over
use constant BACKOFF => (0.1, 0.2, 0.5, 1, 2, 5, 10, 20);
use constant STABLE  => 40;
use constant REJECTED_RETRY => 300;
# seconds the cloud has to add the player to the session once the socket is open
use constant JOIN_TIMEOUT => 15;

# Controllers extrapolate the position, so a steady state needs few reports.
use constant REPORT_EVERY => 5;
# LMS needs a moment to start a track; until then it still shows the old one.
use constant LOAD_GRACE => 3;
use constant TRACKS_PER_REQUEST => 50;

# Mapping between the Qobuz plugin audio quality settings and the
# settings for Qobuz Connect.
use constant AUDIO_QUALITY_MAP => {
	5  => QUALITY_MP3,
	6  => QUALITY_CD,
	7  => QUALITY_HIRES_LEVEL1,
	27 => QUALITY_HIRES_LEVEL3,
};

my $log = logger('plugin.qobuzconnect');
my $prefs = preferences('plugin.qobuzconnect');
my $serverPrefs = preferences('server');

sub new {
	my ($class, $client, $userId, $version) = @_;

	my $self = bless {
		client  => $client,
		userId  => $userId,
		version => $version,
		status  => 'connecting',
		attempt => 0,
		frameId => 0,
		batchId => 0,
		# Qobuz track id => LMS url, '' if the track can't be played
		urls    => {},
		tasks   => [],
	}, $class;
	weaken($self->{client});

	$self->_resetQueue;
	$self->_connect;

	return $self;
}

sub stop {
	my ($self) = @_;

	$self->{stopped} = 1;
	Slim::Utils::Timers::killTimers($self, \&_connect);
	Slim::Utils::Timers::killTimers($self, \&_joinTimeout);
	Slim::Utils::Timers::killTimers($self, \&_poll);
	$self->{ws}->close if $self->{ws};
	delete $self->{ws};
	$self->{tasks} = [];
}

# connecting, ready (visible in the apps), active (an app plays on it),
# or rejected (Qobuz refused the account, or it is gone)
sub status { $_[0]->{status} }

sub userId { $_[0]->{userId} }

# Why the last try to join failed, while it still tries; undef once it is in.
sub lastError { $_[0]->{lastError} }

# Tells the apps what changed about the device, e.g. its volume control. The
# player stays in the session, and an app playing on it plays on.
sub reportDeviceInfo {
	my ($self) = @_;
	$self->_report(MSG_RNDR_DEVICE_INFO_UPDATED, { device_info => $self->_deviceInfo });
}

sub _name {
	my ($self) = @_;
	return $self->{client} ? $self->{client}->name : '?';
}


# ---- the connection ----

# The Qobuz API mints a Connect token for the player's account before every
# connection; the cloud serves one socket per token.
sub _connect {
	my ($self) = @_;

	return if $self->{stopped} || !$self->{client};

	my ($appId, $token) = Plugins::QobuzConnect::Plugin::credentials($self->{userId});
	if (!$token) {
		$self->{status} = 'rejected';
		return $self->_retry(REJECTED_RETRY);
	}

	my $weak = $self;
	weaken($weak);

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			return unless $weak && !$weak->{stopped};

			my $result = eval { from_json($http->content) };
			my $qws = $result && $result->{jwt_qws};

			if (!$qws || !$qws->{jwt} || !$qws->{endpoint}) {
				$log->warn($weak->_name . ': unexpected Qobuz Connect token response');
				$weak->{lastError} = 'unexpected Qobuz Connect token response';
				return $weak->_retry;
			}

			$weak->_open($qws->{endpoint}, $qws->{jwt});
		},
		sub {
			my ($http, $error) = @_;
			return unless $weak && !$weak->{stopped};

			$log->warn($weak->_name . ": no Qobuz Connect token: $error");
			$weak->{lastError} = "no Qobuz Connect token: $error";

			if ($error =~ /^40[13]\b/) {
				$weak->{status} = 'rejected';
				return $weak->_retry(REJECTED_RETRY);
			}
			$weak->_retry;
		},
		{ timeout => 15 },
	)->post(
		API_URL . 'qws/createToken',
		'X-App-Id'          => $appId,
		'X-User-Auth-Token' => $token,
		'Content-Type'      => 'application/x-www-form-urlencoded',
		'jwt=jwt_qws',
	);
}

sub _open {
	my ($self, $endpoint, $jwt) = @_;

	my $weak = $self;
	weaken($weak);

	$self->{ws} = Plugins::QobuzConnect::WebSocket->new(
		url       => $endpoint,
		onOpen    => sub { $weak && $weak->_opened($jwt) },
		onMessage => sub { $weak && $weak->_receive(shift) },
		onClose   => sub { $weak && $weak->_closed(shift) },
	);
}

sub _opened {
	my ($self, $jwt) = @_;

	$self->{openedAt} = time();
	$self->{ws}->send(M->encodeFrames(
		M->authenticate(++$self->{frameId}, $jwt),
		M->subscribe(++$self->{frameId}),
	));

	# Without a session: the cloud puts us into the account's. Naming the
	# one we were in before gets "join a known session is not implemented
	# yet" (error 10002), and we would never be added again.
	$self->_send(M->message(MSG_JOIN_SESSION, {
		device_info => $self->_deviceInfo,
	}));

	# The socket stays open on keepalives alone: without this, a join the
	# cloud never answers would leave the player connecting for good.
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + JOIN_TIMEOUT, \&_joinTimeout);
}

# The cloud didn't add the player to the session: try again, as after a
# lost connection.
sub _joinTimeout {
	my ($self) = @_;

	return if $self->{stopped} || defined $self->{rendererId} || !$self->{ws};

	my $reason = 'Qobuz did not add the player to the session within ' . JOIN_TIMEOUT . ' seconds';
	$reason .= " (Qobuz said: $self->{joinError})" if $self->{joinError};

	$self->{ws}->close;
	$self->_closed($reason);
}

sub _closed {
	my ($self, $reason, $delay) = @_;

	delete $self->{ws};
	Slim::Utils::Timers::killTimers($self, \&_joinTimeout);
	return if $self->{stopped};

	$log->warn($self->_name . ": Qobuz Connect connection lost: $reason");
	$self->{lastError} = $reason;
	$self->{joinError} = undef;

	$self->_deactivate;
	$self->{rendererId} = undef;
	$self->{status} = 'connecting';
	$self->{tasks} = [];
	$self->{attempt} = 0 if $self->{openedAt} && time() - $self->{openedAt} >= STABLE;
	$self->{openedAt} = undef;

	$self->_retry($delay);
}

sub _retry {
	my ($self, $delay) = @_;

	return if $self->{stopped};

	my @backoff = BACKOFF;
	$delay //= $backoff[ $self->{attempt} < @backoff ? $self->{attempt} : -1 ];
	$self->{attempt}++;

	Slim::Utils::Timers::killTimers($self, \&_connect);
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + $delay, \&_connect);
}

sub _send {
	my ($self, @messages) = @_;

	return unless $self->{ws} && $self->{ws}->isOpen;
	$self->{ws}->send(M->encodeFrames(M->payload(++$self->{frameId}, ++$self->{batchId}, @messages)));
}

sub _receive {
	my ($self, $bytes) = @_;

	my @frames = eval { M->decodeFrames($bytes) };
	if ($@) {
		$log->warn($self->_name . ": dropping an undecodable message: $@");
		return;
	}

	for my $frame (@frames) {
		my ($kind, $body) = @$frame;

		if ($kind == FRAME_PAYLOAD) {
			my @messages = eval { M->messages($body) };
			$log->warn($self->_name . ": dropping an undecodable payload: $@") if $@;
			$self->_handle($_) for @messages;
		}
		elsif ($kind == FRAME_DISCONNECT) {
			$self->{ws}->close if $self->{ws};
			return $self->_closed('the server disconnected us', $body->{reconnect} ? undef : REJECTED_RETRY);
		}
		elsif ($kind == FRAME_ERROR) {
			$log->warn($self->_name . ': the Qobuz Connect server reported an error');
		}

		return if !$self->{ws} || $self->{stopped};
	}
}

sub _handle {
	my ($self, $message) = @_;

	my $type = $message->{message_type} || 0;
	my $body = M->body($message) || {};

	if (main::DEBUGLOG && $log->is_debug) {
		# every renderer's state comes every few seconds: only its changes
		if ($type == MSG_RENDERER_STATE_UPDATED) {
			$self->_logRendererState($body);
		}
		else {
			$log->debug($self->_name . ": message $type " . Data::Dump::dump($body));
		}
	}

	if ($type == MSG_ADD_RENDERER) {
		my $info = $body->{device_info} || {};
		if (($info->{device_uuid} || '') eq $self->_deviceUuid) {
			$self->{rendererId} = $body->{renderer_id};
			$self->{status} = 'ready';
			$self->{lastError} = undef;
			$self->{joinError} = undef;
			Slim::Utils::Timers::killTimers($self, \&_joinTimeout);
			# No fresh start for the backoff yet: only a connection that
			# lasted gets one, see _closed. Dropped again right away, it
			# would otherwise come back ten times a second.
			main::INFOLOG && $log->is_info && $log->info($self->_name . ": registered as renderer $body->{renderer_id}");
		}
	}
	elsif ($type == MSG_SESSION_STATE) {
		$self->{queueVersion} = $body->{queue_version};
		$self->{activeRenderer} = $body->{active_renderer_id};
		$self->_askQueueState;
	}
	elsif ($type == MSG_ACTIVE_RENDERER_CHANGED) {
		# another device took over
		$self->_deactivate if ($body->{value} // -1) != ($self->{rendererId} // -2);
		$self->{activeRenderer} = $body->{value};
	}
	elsif ($type == MSG_RENDERER_STATE_UPDATED) {
		$self->{playback}->{ $body->{renderer_id} // -1 } = { state => $body->{player_state} || {}, at => Time::HiRes::time() };
	}
	elsif ($type == MSG_ERROR) {
		$log->warn($self->_name . ": Qobuz Connect error $body->{code}: $body->{message}");
		# likely why the cloud doesn't add us, see _joinTimeout
		$self->{joinError} = "$body->{code}: $body->{message}" unless defined $self->{rendererId};
	}
	elsif ($type == MSG_QUEUE_STATE) {
		$self->{queueVersion} = $body->{queue_version} if $body->{queue_version};
		$self->_enqueue(sub { $self->_queueState($body, @_) });
	}
	elsif ($type == MSG_QUEUE_TRACKS_LOADED) {
		$self->{queueVersion} = $body->{queue_version} if $body->{queue_version};
		# the LMS playlist we sent, now the Connect queue
		return $self->_enqueue(sub { $self->_adopt($body, @_) }) if $self->_isPushed($body);
		# Something new to play: the renderer is expected to start it at
		# queue_position on its own, once it has the new queue.
		my $start = ($body->{tracks} || [])->[ $body->{queue_position} || 0 ];
		$self->{startAt} = $start;
		$self->_askQueueState;
	}
	elsif (M->isQueueChange($type)) {
		# every other queue change is easier to take from a fresh full queue
		$self->{queueVersion} = $body->{queue_version} if $body->{queue_version};
		$self->_askQueueState;
	}
	elsif ($type >= MSG_SET_STATE && $type <= MSG_MUTE_VOLUME) {
		$self->{queueVersion} = $body->{queue_version} if $type == MSG_SET_STATE && $body->{queue_version};
		# now, while the device we take over from is still the active one
		$self->{handover} = $self->_handover if $type == MSG_SET_ACTIVE && $body->{active} && !$self->{active};
		$self->_enqueue(sub { $self->_command($type, $body, @_) });
	}
}

# Debug log: what the cloud tells controllers about a renderer, when it changed
sub _logRendererState {
	my ($self, $body) = @_;

	my $id     = $body->{renderer_id} // -1;
	my $state  = $body->{player_state} || {};
	my $status = ('unknown', 'active', 'active but disconnected', 'inactive')[ $body->{status} || 0 ] // $body->{status};
	my $line   = sprintf('%s, playing state %s, item %s at %.1fs', $status, $state->{playing_state} // '-',
		$state->{current_queue_item_id} // '-', (($state->{current_position} || {})->{value} || 0) / 1000);

	my $seen = $self->{rendererStates} ||= {};
	return if ($seen->{$id} // '') eq $line;
	$seen->{$id} = $line;

	$log->debug($self->_name . ": renderer $id is $line");
}

# Commands and queue states are handled one at a time, as loading tracks
# into LMS waits for their metadata.
sub _enqueue {
	my ($self, $task) = @_;
	push @{ $self->{tasks} }, $task;
	$self->_runTasks;
}

sub _runTasks {
	my ($self) = @_;

	return if $self->{busy};
	my $task = shift @{ $self->{tasks} } or return;

	$self->{busy} = 1;

	my $weak = $self;
	weaken($weak);

	eval {
		$task->(sub {
			return unless $weak;
			$weak->{busy} = 0;
			$weak->_runTasks;
		});
	};

	if ($@) {
		$log->error($self->_name . ": $@");
		$self->{busy} = 0;
		$self->_runTasks;
	}
}

sub _askQueueState {
	my ($self) = @_;

	$self->_send(M->message(MSG_ASK_FOR_QUEUE_STATE, {
		queue_version_ref => $self->{queueVersion},
		action_uuid       => _randomUuid(),
	}));
}

sub _report {
	my ($self, $type, $body) = @_;
	$self->_send(M->message($type, $body));
}


# ---- the bridge to the LMS player ----

sub _command {
	my ($self, $type, $body, $done) = @_;

	my $client = $self->{client} or return $done->();

	if ($type == MSG_SET_ACTIVE) {
		return $self->_activate($done) if $body->{active};
		# only if it plays for us, not for another account that took over,
		# nor what LMS was told to play instead
		if ($self->{active}) {
			my $ours = !$self->{detached};
			$self->_deactivate;
			$client->execute(['pause', 1]) if $ours && $self->_status->{playing} == PLAYING_PLAYING;
		}
		return $done->();
	}

	return $done->() unless $self->{active};

	if ($type == MSG_SET_STATE) {
		# The state that comes with the pick names where the queue was;
		# a pause or seek right after is the user's, see _keepPlaying.
		# When what LMS plays becomes the queue, the start of that one
		# follows, paused as the old one was: it's not the user's either.
		my $kept = $self->{pushed} ? $self->{keeping} : delete $self->{keeping};
		if ($kept && $body->{current_track} && Time::HiRes::time() - $kept < LOAD_GRACE) {
			# where the queue is, while LMS plays something else
			$self->_queuePlace($body->{current_track}, $body->{current_position})
				if $self->{detached} && $body->{current_track};
			$self->_reportState(1);
			return $done->();
		}
		return $self->_setState($self->_handoverState($body), sub {
			$self->_reportState(1);
			$done->();
		});
	}

	if ($type == MSG_SET_VOLUME) {
		if (defined $body->{volume}) {
			$client->execute(['mixer', 'volume', $body->{volume} > 100 ? 100 : $body->{volume}]);
		}
		elsif (defined $body->{volume_delta}) {
			$client->execute(['mixer', 'volume', sprintf('%+d', $body->{volume_delta})]);
		}
		$self->_reportVolume;
	}
	elsif ($type == MSG_MUTE_VOLUME) {
		$client->execute(['mixer', 'muting', $body->{value} ? 1 : 0]);
		$self->_report(MSG_RNDR_VOLUME_MUTED, { value => $body->{value} ? 1 : 0 });
	}
	elsif ($type == MSG_SET_LOOP_MODE) {
		my $mode = $body->{value} || 0;
		my $repeat = $mode == LOOP_REPEAT_ONE ? 1 : $mode == LOOP_REPEAT_ALL ? 2 : 0;
		$client->execute(['playlist', 'repeat', $repeat]);
	}
	elsif ($type == MSG_SET_SHUFFLE_MODE) {
		$self->_askQueueState;
	}

	$done->();
}

sub _activate {
	my ($self, $done) = @_;

	$self->{active} = 1;
	$self->{status} = 'active';
	main::INFOLOG && $log->is_info && $log->info($self->_name . ': picked in a Qobuz app');

	# streams and play history go to the account that picked the player
	Plugins::QobuzConnect::Plugin::activated($self->{client}, $self);

	$self->_reportVolume;
	$self->_report(MSG_RNDR_VOLUME_MUTED, { value => 0 });
	$self->_report(MSG_RNDR_MAX_AUDIO_QUALITY_CHANGED, {
		max_audio_quality => _maxAudioQuality(),
		network_type      => NETWORK_WIFI,
	});

	my $finish = sub {
		$self->_reportState(1);
		$self->_poll;
		$done->();
	};

	# Being picked doesn't change what we hear: while LMS plays, it plays
	# on, see _keepPlaying. Another device playing too is a tie: LMS wins
	# (the player is the speaker in the room) unless the settings say the
	# app does.
	my $handover = delete $self->{handover};
	my $appPlays = $handover && $handover->{playing} == PLAYING_PLAYING;
	if ($self->_status->{playing} == PLAYING_PLAYING && !($appPlays && ($prefs->get('whenBothPlay') || '') eq 'app')) {
		return $self->_keepPlaying($handover, $finish);
	}

	# Otherwise the queue comes over, where another device plays or is
	# paused, and as it was there: the cloud may not say where, or only
	# the track, paused, without a position. See _handover.
	$self->{takingOver} = $appPlays && { %$handover, pickedAt => Time::HiRes::time() };

	my $bring = sub {
		$self->_mirror(sub {
			return $self->_takeOver($handover, $finish) if $handover && !$self->{current};
			$finish->();
		});
	};
	return $bring->() if $handover;

	# No device has it, e.g. after we lost the connection: if LMS still
	# holds the queue, where it is in there is the only place we know.
	$self->_holdsQueue(sub {
		my ($holds) = @_;
		return $bring->() unless $holds;
		$self->_follow($self->_status);
		$finish->();
	});
}

# Picked while LMS plays: what it plays becomes the apps' queue, at the
# track LMS plays, as when someone changes the playlist in LMS, see
# _checkPlaylist. Is it the queue already (e.g. after the player joined
# again), maybe without tracks LMS can't play, the apps are just told
# where LMS is. Not Qobuz tracks: the apps
# get the queue paused where it was, see _detach, and play in an app
# brings it back, see _retake.
sub _keepPlaying {
	my ($self, $handover, $cb) = @_;

	my $client = $self->{client};
	my @ids = _playlistTrackIds($client);

	main::INFOLOG && $log->is_info && $log->info($self->_name . ': picked while LMS plays, LMS plays on');

	# The state the cloud sends along is where the queue was before: what
	# LMS plays wins, see _command. It comes once we are done here.
	my $done = sub {
		$self->{keeping} = Time::HiRes::time();
		$cb->();
	};

	if (grep { !$_ } @ids) {
		if ($handover) {
			my ($track) = grep { ($_->{queue_item_id} // 0) == $handover->{item} } @{ $self->{order} };
			$self->_queuePlace($track, _handoverPosition($handover)) if $track;
			# without one, the apps show the position as 0:00
			$self->{duration} = $handover->{duration} if $handover->{duration};
		}
		$self->_detach;
		# what LMS played when picked: no reason to step back, see _poll
		$self->{kept} = 1;
		return $done->();
	}

	$self->_holdsQueue(sub {
		my ($holds) = @_;
		$self->_pushPlaylist(\@ids) unless $holds;
		$done->();
	});
}

# Calls back with whether LMS already holds the queue, and if so, takes its
# playlist for what we put there.
sub _holdsQueue {
	my ($self, $cb) = @_;

	# which tracks of the queue LMS can play, as _mirror puts them in LMS
	$self->_resolve([ map { $_->{track_id} } @{ $self->{order} } ], sub {
		my $client = $self->{client} or return $cb->(0);
		my @ids  = _playlistTrackIds($client);
		my @held = grep { $self->{urls}->{ $_->{track_id} } } @{ $self->{order} };

		return $cb->(0) unless @held && @held == @ids;
		return $cb->(0) if grep { !$ids[$_] || $ids[$_] != $held[$_]->{track_id} } 0 .. $#ids;

		$self->{urls}->{ $ids[$_] } = Slim::Player::Playlist::url($client, $_) for 0 .. $#ids;
		$self->{mirrored} = \@held;
		$cb->(1);
	});
}

# Where the device we take over from was, if it played or was paused: its
# last state, as the cloud passes it on to controllers. Paused, the cloud
# says nothing more (seen with the web player), and the apps would show
# the queue from its start.
sub _handover {
	my ($self) = @_;

	my $id = $self->{activeRenderer} // return;
	return if $id == ($self->{rendererId} // -2);

	my $last = ($self->{playback} || {})->{$id} or return;
	my $state = $last->{state};
	my $playing = $state->{playing_state} || 0;
	return unless $playing == PLAYING_PLAYING || $playing == PLAYING_PAUSED;

	return {
		playing  => $playing,
		item     => $state->{current_queue_item_id} // 0,
		position => ($state->{current_position} || {})->{value} || 0,
		duration => $state->{duration} || 0,
		at       => $last->{at},
	};
}

# where the device would be by now, in ms
sub _handoverPosition {
	my ($handover) = @_;
	return $handover->{position} if $handover->{playing} != PLAYING_PLAYING;
	return $handover->{position} + int((Time::HiRes::time() - $handover->{at}) * 1000);
}

# Continues where the other device was, at once, playing or paused as it
# was; should the cloud say where after all, see _handoverState.
sub _takeOver {
	my ($self, $handover, $cb) = @_;

	my $order = $self->{order};
	my ($track) = grep { ($_->{queue_item_id} // 0) == $handover->{item} } @$order;
	return $cb->() unless $track;

	main::INFOLOG && $log->is_info && $log->info($self->_name . ': continues where the other device '
		. ($handover->{playing} == PLAYING_PLAYING ? 'played' : 'paused'));

	# paused, LMS may not know it before it plays, see _reportState
	$self->{duration} = $handover->{duration} if $handover->{duration};

	$self->_applyState({
		playing_state    => $handover->{playing},
		current_track    => $track,
		next_track       => $order->[ _indexOf($order, $track) + 1 ],
		current_position => _handoverPosition($handover),
	}, $cb);
}

# The cloud's first state right after we were picked: when it names the
# track the other device played but no position, it comes paused, while
# that device played on until the switch. That is where the music is.
sub _handoverState {
	my ($self, $state) = @_;

	my $handover = delete $self->{takingOver} or return $state;
	my $current = $state->{current_track} or return $state;

	return $state if defined $state->{current_position};
	return $state if ($current->{queue_item_id} // 0) != $handover->{item};
	return $state if ($state->{playing_state} || 0) == PLAYING_STOPPED;
	return $state if Time::HiRes::time() - $handover->{pickedAt} > LOAD_GRACE;

	return {
		%$state,
		playing_state    => PLAYING_PLAYING,
		current_position => _handoverPosition($handover),
	};
}

# Another account picked the player: we no longer play.
sub yield {
	my ($self) = @_;

	return unless $self->{active};

	main::INFOLOG && $log->is_info && $log->info($self->_name . ': another account took over');

	$self->_report(MSG_RNDR_STATE_UPDATED, { state => $self->_idleState(PLAYING_STOPPED, 0) });
	$self->_deactivate;
}

# The queue as it was, not playing here, at `position` (ms)
sub _idleState {
	my ($self, $playing, $position) = @_;

	return {
		playing_state    => $playing,
		buffer_state     => BUFFER_OK,
		current_position => { timestamp => M->nowMs, value => $position || 0 },
		duration         => $position ? $self->{duration} || 0 : 0,
		queue_version    => $self->{queueVersion},
		current_queue_item_id => $self->{current} ? $self->{current}->{queue_item_id} : -1,
		next_queue_item_id    => -1,
	};
}

sub _deactivate {
	my ($self) = @_;

	return unless $self->{active};

	$self->{active} = 0;
	$self->{status} = 'ready' if $self->{status} eq 'active';
	Slim::Utils::Timers::killTimers($self, \&_poll);
	# The queue stays: the cloud keeps us up to date with it, and when we
	# are picked again, it may not send it before what to play.
	$self->_resetPlayback;
}

sub _resetQueue {
	my ($self) = @_;

	$self->{queue}    = [];
	$self->{autoplay} = [];
	$self->{autoplayReached} = 0;
	$self->{order}    = [];
	$self->_resetPlayback;
}

sub _resetPlayback {
	my ($self) = @_;

	$self->{takingOver} = undef;
	$self->{keeping}    = undef;
	$self->{kept}       = undef;
	$self->{cued}       = undef;
	$self->{startedAt}  = undef;
	$self->{mirrored} = undef;
	$self->{current}  = undef;
	$self->{next}     = undef;
	$self->{startAt}  = undef;
	$self->{reported} = undef;
	$self->{reportedFileQuality} = undef;
	$self->{loadedAt} = undef;

	# LMS plays something else, see _checkPlaylist
	$self->{detached} = 0;
	# where the current track was when LMS last played it for us, in ms
	$self->{position} = 0;
	$self->{duration} = 0;
	# the LMS playlist as we last saw it, and when we last changed it
	$self->{playlist}  = undef;
	$self->{stamp}     = undef;
	$self->{touchedAt} = undef;
	# a playlist of LMS sent to the apps as their queue
	$self->{pushed} = undef;
}

sub _queueState {
	my ($self, $state, $done) = @_;

	($self->{queue}, $self->{autoplay}) = _playOrder($state);
	$self->{autoplayReached} = 0;

	# A new queue numbers its items from 0 again: forget tracks of the old
	# one, even if their item ids still exist.
	my @all = (@{ $self->{queue} }, @{ $self->{autoplay} });
	for my $key ('current', 'next') {
		my $track = $self->{$key} or next;
		$self->{$key} = undef unless grep { _same($_, $track) } @all;
	}
	$self->_reach($_) for grep { $_ } $self->{current}, $self->{next};
	$self->_updateOrder;

	main::INFOLOG && $log->is_info && $log->info(sprintf('%s: queue of %d tracks, %d autoplay',
		$self->_name, scalar @{ $self->{queue} }, scalar @{ $self->{autoplay} }));

	return $done->() unless $self->{active};

	# While LMS plays something else, a queue an app just loaded takes the
	# player back; other changes wait until an app plays again.
	if ($self->{detached}) {
		return $done->() unless $self->{startAt};
		$self->_attach('an app loaded new tracks');
	}

	$self->_mirror(sub {
		$self->_startLoaded;
		$done->();
	});
}

# A track means jump to it; otherwise the position is a seek and the playing
# state a play or pause. A negative queue item id means stop.
sub _setState {
	my ($self, $state, $done) = @_;

	my $current = $state->{current_track};
	my $next    = $state->{next_track};

	$self->{startAt} = undef if $current;

	return $self->_retake($state, $done) if $self->{detached};

	# Moving on into autoplay tracks brings them into LMS.
	my $before = @{ $self->{order} };
	$self->_reach($_) for grep { $_ } $current, $next;
	$self->_updateOrder;

	my $apply = sub { $self->_applyState($state, $done) };

	if (@{ $self->{order} } != $before && $self->{mirrored}) {
		return $self->_mirror($apply);
	}
	$apply->();
}

# An app's command while LMS plays something else: playing, or picking a
# track, brings the Connect queue back into LMS and plays it from where it
# was. A pause, stop or seek leaves LMS alone.
sub _retake {
	my ($self, $state, $done) = @_;

	my $current = $state->{current_track};
	my $playing = $state->{playing_state} || 0;
	my $picked  = $current && !($self->{current} && _same($self->{current}, $current));

	if ($playing != PLAYING_PLAYING && !$picked) {
		# The cloud corrects the next track until we report the one it has.
		$self->{next} = $state->{next_track} if $state->{next_track};
		return $done->();
	}

	my $track = $current || $self->{current};
	return $done->() unless $track;

	$self->_attach('an app plays again');
	$self->_reach($track);
	$self->_updateOrder;

	my $position = $state->{current_position};
	$position //= $picked ? 0 : $self->{position};

	# no current track: _applyState then starts this one, at the position
	$self->{current} = undef;
	$self->_mirror(sub {
		$self->_applyState({
			%$state,
			current_track    => $track,
			current_position => $position,
			playing_state    => $playing || PLAYING_PLAYING,
		}, $done);
	});
}

sub _applyState {
	my ($self, $state, $done) = @_;

	my $client  = $self->{client} or return $done->();
	my $current = $state->{current_track};
	my $next    = $state->{next_track};
	my $playing = $state->{playing_state} || 0;

	if ($current && $current->{queue_item_id} < 0) {
		$client->execute(['stop']);
		$self->{current} = $self->{next} = undef;
		return $done->();
	}

	if ($current && !($self->{current} && _same($self->{current}, $current))) {
		my $position = $state->{current_position};
		my $started = sub {
			$self->{current}   = $current;
			$self->{next}      = $next;
			$self->{loadedAt}  = Time::HiRes::time();
			$self->{startedAt} = $position || 0;
			$done->();
		};

		my $index = $self->_mirroredIndex($current);
		if (defined $index) {
			$playing == PLAYING_PAUSED ? $self->_cue($index) : $self->_jump($index, $position);
			return $started->();
		}

		# not in LMS yet: play it with the next track behind, until the queue arrives
		return $self->_loadPair($current, $next, $position, sub {
			$client->execute(['pause', 1]) if $playing == PLAYING_PAUSED;
			$self->_askQueueState;
			$started->();
		});
	}

	my $rest = sub {
		my $mode = $self->_status->{playing};

		# Cued, see _cue: a seek moves where it starts, and play starts it there.
		if ($self->{cued} && $mode == PLAYING_STOPPED) {
			$self->{startedAt} = $state->{current_position} // $self->{startedAt};
			if ($playing == PLAYING_PLAYING) {
				$self->{loadedAt} = Time::HiRes::time();
				$self->_jump($self->_status->{index}, $self->{startedAt});
			}
			$self->{cued} = 0 if $playing == PLAYING_STOPPED;
			return $done->();
		}

		$self->_seek($state->{current_position}) if defined $state->{current_position};

		if ($playing == PLAYING_PLAYING && $mode != PLAYING_PLAYING) {
			$client->execute($mode == PLAYING_PAUSED ? ['pause', 0] : ['play']);
		}
		elsif ($playing == PLAYING_PAUSED && $mode == PLAYING_PLAYING) {
			$client->execute(['pause', 1]);
		}
		elsif ($playing == PLAYING_STOPPED && $mode != PLAYING_STOPPED) {
			$client->execute(['stop']);
		}
		$done->();
	};

	return $self->_setNext($next, $rest) if $next && !$self->{mirrored};
	$rest->();
}

# Seeks unless LMS is there already: apps send the position with every
# play and pause.
sub _seek {
	my ($self, $ms) = @_;

	my $seconds = $ms / 1000;
	my $now = Slim::Player::Source::songTime($self->{client}) || 0;
	return if abs($now - $seconds) < 1.5;

	$self->{client}->execute(['time', $seconds]);
}

# Makes the LMS playlist a copy of the playable tracks in `order`. A track
# LMS is playing for us stays where it is, so playback isn't interrupted.
sub _mirror {
	my ($self, $cb) = @_;

	my @order = @{ $self->{order} };
	return $cb->() unless @order && $self->{client};

	$self->_resolve([ map { $_->{track_id} } @order ], sub {
		my $client = $self->{client} or return $cb->();

		my @want = grep { $self->{urls}->{ $_->{track_id} } } @order;
		my $mirrored = $self->{mirrored};

		return $cb->() if $mirrored && _key($mirrored) eq _key(\@want);

		$self->_touched;
		$client->execute(['playlist', 'shuffle', 0]) if $serverPrefs->client($client)->get('shuffle');

		my @urls = map { $self->{urls}->{ $_->{track_id} } } @want;
		my $keep = $self->{current} && _indexOf(\@want, $self->{current});

		if ($mirrored && @$mirrored && @$mirrored <= @want && _key($mirrored) eq _key([ @want[0 .. $#$mirrored] ])) {
			_add($client, [ @urls[scalar @$mirrored .. $#urls] ]);
		}
		elsif (defined $keep && $self->_isPlaying($urls[$keep])) {
			_rebuildAround($client, \@urls, $keep);
		}
		else {
			$client->execute(['playlist', 'clear']);
			_add($client, \@urls);
		}

		main::INFOLOG && $log->is_info && $log->info(sprintf('%s: %d tracks in the playlist', $self->_name, scalar @want));
		$self->{mirrored} = \@want;
		$cb->();
	});
}

# Starts a queue an app just loaded, once LMS holds it.
sub _startLoaded {
	my ($self) = @_;

	my $start = $self->{startAt} or return;
	return unless $self->{mirrored} && $self->{client};

	$self->{startAt} = undef;

	my $index = _indexOf($self->{mirrored}, $start);
	return unless defined $index;

	$self->_jump($index);
	$self->{current}   = $self->{mirrored}->[$index];
	$self->{next}      = $self->{mirrored}->[$index + 1];
	$self->{loadedAt}  = Time::HiRes::time();
	$self->{startedAt} = 0;
	$self->_reportState(1);
}

# Until the queue arrives: play `track` from `position` (ms), with `next`
# queued behind it.
sub _loadPair {
	my ($self, $track, $next, $position, $cb) = @_;

	my @tracks = grep { $_ } $track, $next;

	$self->_resolve([ map { $_->{track_id} } @tracks ], sub {
		my $client = $self->{client} or return $cb->();
		my ($url, $nextUrl) = map { $self->{urls}->{ $_->{track_id} } } @tracks;

		$self->_touched;
		if ($url) {
			$client->execute(['playlist', 'clear']);
			$client->execute(['playlist', 'add', $_]) for grep { $_ } $url, $nextUrl;
			$self->_jump(0, $position);
		}
		$self->{mirrored} = undef;
		$cb->();
	});
}

# Paused at a track that isn't LMS's: starting it and pausing at once
# isn't reliable (LMS plays on while the stream opens), and LMS can only
# wait at a track, stopped, not at a position in it. So it waits there,
# stopped, and the apps hear "paused at the position"; play then starts
# it there, see _applyState.
sub _cue {
	my ($self, $index) = @_;

	my $client = $self->{client};
	$client->execute(['stop']);
	$client->execute(['playlist', 'index', $index, undef, 1]);
	$self->{cued} = 1;
}

# Plays the track at `index` of the LMS playlist, from `position` (ms). LMS
# starts the stream there: a seek right after the jump would be lost, or
# compared against the old track's time.
sub _jump {
	my ($self, $index, $position) = @_;

	my $seconds = ($position || 0) / 1000;
	$self->{client}->execute(['playlist', 'index', $index, undef, undef, $seconds ? { timeOffset => $seconds } : undef]);
}

# Replaces whatever follows the current track in the LMS playlist.
sub _setNext {
	my ($self, $next, $cb) = @_;

	return $cb->() if $self->{next} && _same($self->{next}, $next);

	$self->_resolve([ $next->{track_id} ], sub {
		my $client = $self->{client} or return $cb->();
		my $url = $self->{urls}->{ $next->{track_id} };

		my $status = $self->_status;
		$self->_touched;
		$client->execute(['playlist', 'delete', $_]) for reverse($status->{index} + 1 .. $status->{count} - 1);
		$client->execute(['playlist', 'add', $url]) if $url;
		$self->{next} = $next;
		$cb->();
	});
}

# Notes that the apps moved on to `track`; if it is an autoplay track, it and
# the ones before it belong into LMS now. Adding all of them would turn every
# album into fifty tracks.
sub _reach {
	my ($self, $track) = @_;

	my $at = _indexOf($self->{autoplay}, $track);
	$self->{autoplayReached} = $at + 1 if defined $at && $at + 1 > $self->{autoplayReached};
}

sub _updateOrder {
	my ($self) = @_;

	my @reached = @{ $self->{autoplay} }[0 .. $self->{autoplayReached} - 1];
	$self->{order} = [ @{ $self->{queue} }, @reached ];
}

sub _poll {
	my ($self) = @_;

	Slim::Utils::Timers::killTimers($self, \&_poll);
	return unless $self->{active};

	if (!$self->{busy}) {
		return $self->_stepBack if $self->_playsSomethingElse;
		$self->_checkPlaylist;
		$self->_reportState(0);
	}
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + 1, \&_poll);
}

# Reports the player's state when it changed, and every few seconds while
# playing. Follows LMS when it moves on, or when someone picks another
# track of the queue in LMS.
sub _reportState {
	my ($self, $force) = @_;

	return unless $self->{client};

	my $status = $self->_status;
	$self->_follow($status);

	my $current  = $self->{current};
	my $detached = $self->{detached};
	my $loading  = $self->{loadedAt} && Time::HiRes::time() - $self->{loadedAt} < LOAD_GRACE;
	my $ours     = !$detached && defined $status->{trackId} && $current && $status->{trackId} == $current->{track_id};

	# This is independent of the periodic state report: file metadata can
	# arrive after the track state, and a fallback can change its quality.
	$self->_reportFileQuality($status) if $ours;

	my $playing = $ours || $loading ? $status->{playing} : PLAYING_STOPPED;
	$playing = PLAYING_PAUSED if $detached && $current;

	# waiting at the track, see _cue
	$self->{cued} = 0 if $status->{playing} != PLAYING_STOPPED;
	if ($ours && $self->{cued}) {
		$playing = PLAYING_PAUSED;
		$self->{position} = $self->{startedAt};
		# without one, the apps show the position as 0:00
		$self->{duration} = int($status->{duration} * 1000) if $status->{duration};
	}
	elsif ($ours) {
		$self->{position} = int($status->{time} * 1000);
		$self->{duration} = int($status->{duration} * 1000);
	}
	my $position = $ours || $detached ? $self->{position} : 0;
	# Right after a jump, LMS shows 0 until the stream opens, or for a moment
	# some other time: where we started the track is closer.
	if ($loading && defined $self->{startedAt}
		&& ($position < $self->{startedAt} || $position > $self->{startedAt} + LOAD_GRACE * 1000))
	{
		$position = $self->{startedAt};
	}
	my $duration = $ours || $detached ? $self->{duration} : 0;

	if (($self->{volume} // -1) != $status->{volume}) {
		$self->_reportVolume($status->{volume});
	}

	my $last = $self->{reported};
	my $currentId = $current ? $current->{queue_item_id} : -1;
	my $due = !$last
		|| $last->{playing} != $playing
		|| $last->{current} != $currentId
		|| ($playing == PLAYING_PLAYING && Time::HiRes::time() - $last->{at} >= REPORT_EVERY);

	return unless $force || $due;

	$self->_report(MSG_RNDR_STATE_UPDATED, { state => {
		playing_state    => $playing,
		buffer_state     => $loading && !$ours ? BUFFER_BUFFERING : BUFFER_OK,
		current_position => { timestamp => M->nowMs, value => $position },
		duration         => $duration,
		queue_version    => $self->{queueVersion},
		current_queue_item_id => $currentId,
		next_queue_item_id    => $self->{next} ? $self->{next}->{queue_item_id} : -1,
	} });

	$self->{reported} = { playing => $playing, current => $currentId, at => Time::HiRes::time() };
}

# Works out which queue item LMS is playing.
sub _follow {
	my ($self, $status) = @_;

	return if $self->{detached};
	return if $self->{loadedAt} && Time::HiRes::time() - $self->{loadedAt} < LOAD_GRACE;

	my $trackId = $status->{trackId} // return;

	if (my $mirrored = $self->{mirrored}) {
		my $at = $mirrored->[ $status->{index} ] && $mirrored->[ $status->{index} ]->{track_id} == $trackId
			? $status->{index}
			: (grep { $mirrored->[$_]->{track_id} == $trackId } 0 .. $#$mirrored)[0];

		if (defined $at) {
			$self->{current} = $mirrored->[$at];
			$self->{next}    = $mirrored->[$at + 1];
		}
	}
	elsif ($self->{next} && $self->{next}->{track_id} == $trackId
		&& !($self->{current} && $self->{current}->{track_id} == $trackId))
	{
		$self->{current} = delete $self->{next};
	}
}

# LMS plays something other than Qobuz: radio, local files, another
# service. Our own loads don't count, LMS may still play the old track.
sub _playsSomethingElse {
	my ($self) = @_;

	my $status = $self->_status;
	return 0 if $status->{playing} != PLAYING_PLAYING || defined $status->{trackId};
	return 0 if $self->{touchedAt} && Time::HiRes::time() - $self->{touchedAt} < LOAD_GRACE;
	# what it played when picked, see _keepPlaying
	return 0 if $self->{kept};
	return 1;
}

# Like a receiver switched to another source: the apps get the queue paused
# where LMS left it (stopped, they dropped it), and with no device active,
# each plays it on itself from there.
# We let go before the cloud tells us we are no longer active, which would
# pause LMS. Only picking the player in an app, and play there while LMS
# plays on, brings it back; see _activate.
sub _stepBack {
	my ($self) = @_;

	main::INFOLOG && $log->is_info && $log->info($self->_name . ': LMS plays something else, the apps take the queue');

	$self->_report(MSG_RNDR_STATE_UPDATED, { state => $self->_idleState(PLAYING_PAUSED, $self->{position}) });
	$self->_deactivate;
	$self->_report(MSG_SET_ACTIVE_RENDERER, { renderer_id => -1 });
}

# Notices when the LMS playlist changed other than through us, e.g. in the
# LMS web UI. A playlist of Qobuz tracks becomes the Connect queue, so the
# apps keep showing what plays; with anything else in it, we step aside
# until LMS plays it, see _stepBack.
sub _checkPlaylist {
	my ($self) = @_;

	my $client = $self->{client} or return;

	my $stamp = $client->currentPlaylistUpdateTime || 0;
	return if defined $self->{stamp} && $self->{stamp} == $stamp;
	$self->{stamp} = $stamp;

	my @ids = _playlistTrackIds($client);
	my $playlist = join ',', @ids;

	# The first look only notes what LMS holds: until the app's queue comes,
	# that is what LMS had before the app picked the player.
	my $first = !defined $self->{playlist};
	my $known = !$first && $self->{playlist} eq $playlist;
	my $ours  = $self->{touchedAt} && Time::HiRes::time() - $self->{touchedAt} < LOAD_GRACE;
	$self->{playlist} = $playlist;
	return if $first || $known || $ours;

	if (@ids && !grep { !$_ } @ids) {
		return $self->_pushPlaylist(\@ids);
	}
	$self->_detach;
}

# LMS holds something that can't be a Connect queue: the apps show the queue
# paused where it was. See _retake for what brings it back.
sub _detach {
	my ($self) = @_;

	if (!$self->{detached}) {
		main::INFOLOG && $log->is_info && $log->info($self->_name . ': LMS holds something else, the apps pause');
	}

	$self->{detached} = 1;
	$self->{kept}     = undef;
	$self->{mirrored} = undef;
	$self->{pushed}   = undef;
	$self->{loadedAt} = undef;
	$self->_reportState(1);
}

# Where the queue is while LMS plays something else: shown paused there,
# and play in an app starts it there, see _retake.
sub _queuePlace {
	my ($self, $track, $position) = @_;

	$self->{current}  = $track;
	$self->{position} = $position || 0;
}

sub _attach {
	my ($self, $why) = @_;

	main::INFOLOG && $log->is_info && $log->info($self->_name . ": $why, the Connect queue comes back");
	# the queue replaces what LMS holds: not a change made in LMS, see _checkPlaylist
	$self->{playlist} = undef;
	$self->{detached} = 0;
	$self->{mirrored} = undef;
}

# Sends the LMS playlist to the apps as their queue, at the track LMS plays.
# Until the queue comes back, see _adopt, the apps show it paused.
sub _pushPlaylist {
	my ($self, $ids) = @_;

	my $client = $self->{client};
	my $index  = $self->_status->{index};

	# the urls LMS has, as these tracks will be in the queue
	for my $at (0 .. $#$ids) {
		$self->{urls}->{ $ids->[$at] } = Slim::Player::Playlist::url($client, $at);
	}

	$self->_detach;
	$self->{pushed} = { uuid => _randomUuid(), ids => join(',', @$ids) };

	main::INFOLOG && $log->is_info && $log->info(sprintf('%s: LMS plays %d other Qobuz tracks, sending them to the apps',
		$self->_name, scalar @$ids));

	$self->_send(M->message(MSG_QUEUE_LOAD_TRACKS, {
		queue_version_ref => $self->{queueVersion},
		action_uuid       => $self->{pushed}->{uuid},
		track_ids         => [ map { $_ + 0 } @$ids ],
		queue_position    => $index,
		shuffle_mode      => 0,
		context_uuid      => _randomUuid(),
		autoplay_reset    => 1,
		autoplay_loading  => 0,
	}));
}

sub _isPushed {
	my ($self, $loaded) = @_;

	my $pushed = $self->{pushed} or return;
	return 1 if ($loaded->{action_uuid} // '') eq $pushed->{uuid};
	return join(',', map { $_->{track_id} } @{ $loaded->{tracks} || [] }) eq $pushed->{ids};
}

# The queue the apps made of the LMS playlist: LMS holds it already.
sub _adopt {
	my ($self, $loaded, $done) = @_;

	$self->{pushed}   = undef;
	$self->{detached} = 0;
	$self->{queue}    = $loaded->{tracks} || [];
	$self->{autoplay} = [];
	$self->{autoplayReached} = 0;
	$self->_updateOrder;

	$self->{mirrored} = [ grep { $self->{urls}->{ $_->{track_id} } } @{ $self->{queue} } ];
	$self->{current}  = undef;
	$self->{next}     = undef;
	$self->_follow($self->_status);

	main::INFOLOG && $log->is_info && $log->info($self->_name . ': the apps follow LMS');

	$self->_reportState(1);
	$self->_askQueueState;
	$done->();
}

sub _reportVolume {
	my ($self, $volume) = @_;

	$volume //= $self->_status->{volume};
	$self->{volume} = $volume;
	$self->_report(MSG_RNDR_VOLUME_CHANGED, { volume => $volume });
}

# Report the quality of the stream LMS actually opened, not the configured
# maximum. The Qobuz plugin stores fallback-aware values in the playing
# song's plugin data. Cached file info is only a format hint when it describes
# that same stream; it is never a substitute for the player's metadata.
sub _reportFileQuality {
	my ($self, $status) = @_;

	return unless $self->{active};
	my $trackId = $status->{trackId} or return;
	my $client = $self->{client} or return;
	my $song = $client->can('playingSong') ? $client->playingSong : undef;
	return unless $song;

	# Do not use metadata left over from another track while LMS loads.
	my $track = $song->can('currentTrack') ? $song->currentTrack : undef;
	return unless $track && $track->can('url');
	my ($songTrackId) = ($track->url || '') =~ m{^qobuz://(\d+)};
	return unless defined $songTrackId && $songTrackId == $trackId;
	return unless $song->can('pluginData');

	my $pluginData = $song->pluginData;
	my $data = ref $pluginData eq 'HASH' ? $pluginData : {};
	return unless $data->{mime} || $data->{samplerate} || $data->{samplesize};
	return if ($status->{playing} // PLAYING_STOPPED) == PLAYING_STOPPED;

	my $info = eval { Plugins::Qobuz::API->getCachedFileInfo($trackId) };
	$info = {} unless ref $info eq 'HASH';

	my $url = $status->{url} || '';
	my ($urlFormat) = $url =~ m{\.(mp3|flac)(?:$|\?)};
	my $mime = $data->{mime} || $info->{mime_type} || $urlFormat || '';

	# Wait for actual values instead of inventing a rate, depth or channel
	# count. MP3 does not necessarily have a bit depth; FLAC needs one below
	# to distinguish its quality levels.
	my $rate = $data->{samplerate};
	my $bits = $data->{samplesize};
	return unless $rate;

	# Qobuz returns kHz, while LMS track metadata can contain Hz.
	$rate *= 1000 if $rate < 1000;
	$rate = int($rate);
	$bits = int($bits) if $bits;

	my $infoRate = $info->{sampling_rate} || 0;
	$infoRate *= 1000 if $infoRate && $infoRate < 1000;
	my $infoMime = $info->{mime_type} || '';
	my $sameMime = !$infoMime
		|| ($mime =~ /mp3|mpeg/i && $infoMime =~ /mp3|mpeg/i)
		|| ($mime =~ /flac|flc/i && $infoMime =~ /flac|flc/i);
	my $matches = $info->{format_id} && $bits && $infoRate == $rate
		&& ($info->{bit_depth} || 0) == $bits && $sameMime;
	my $quality = $matches ? AUDIO_QUALITY_MAP->{ $info->{format_id} } : undef;

	if ($mime =~ /mp3|mpeg/i) {
		$quality = QUALITY_MP3;
	}
	elsif ($mime =~ /flac|flc/i && !$quality) {
		return unless $bits;
		$quality = $rate > 96_000 ? QUALITY_HIRES_LEVEL3
			: $bits > 16 || $rate >= 96_000 ? QUALITY_HIRES_LEVEL1
			: QUALITY_CD;
	}

	return unless $quality;

	my $channels = $data->{channels};
	if (!$channels && $track->can('channels')) {
		# The FLAC header scanner fills this on the matching track.
		$channels = $track->channels;
	}
	if ($matches) {
		$channels ||= $info->{nb_channels} || $info->{channels} || $info->{channel_count};
	}

	my $body = {
		sampling_rate => $rate,
		audio_quality => $quality,
	};
	$body->{bit_depth} = $bits if $bits;
	$body->{nb_channels} = int($channels) if $channels;

	# Include the track: the app may need the same quality repeated for a new
	# file. A changed fallback stream also produces a new signature.
	my $signature = join ':', $trackId,
		map { $body->{$_} // 0 } qw(sampling_rate bit_depth nb_channels audio_quality);
	return if ($self->{reportedFileQuality} || '') eq $signature;

	$self->_report(MSG_RNDR_FILE_AUDIO_QUALITY_CHANGED, $body);
	$self->{reportedFileQuality} = $signature;
}

sub _status {
	my ($self) = @_;

	my $client = $self->{client};
	my $index  = Slim::Player::Source::playingSongIndex($client) || 0;
	my $url    = Slim::Player::Playlist::url($client, $index) || '';
	my $mode   = Slim::Player::Source::playmode($client) || 'stop';
	my $volume = $serverPrefs->client($client)->get('volume') || 0;

	my ($trackId) = $url =~ m{^qobuz://(\d+)};

	return {
		playing  => $mode eq 'play' ? PLAYING_PLAYING : $mode eq 'pause' ? PLAYING_PAUSED : PLAYING_STOPPED,
		time     => Slim::Player::Source::songTime($client) || 0,
		duration => $client->controller->playingSongDuration || 0,
		trackId  => $trackId,
		url      => $url,
		index    => $index,
		count    => Slim::Player::Playlist::count($client),
		volume   => abs(int($volume)),
	};
}

sub _touched {
	my ($self) = @_;
	$self->{touchedAt} = Time::HiRes::time();
}

sub _isPlaying {
	my ($self, $url) = @_;
	my $client = $self->{client};
	return (Slim::Player::Playlist::url($client, Slim::Player::Source::playingSongIndex($client)) || '') eq $url;
}

sub _mirroredIndex {
	my ($self, $track) = @_;
	return unless $self->{mirrored};
	return _indexOf($self->{mirrored}, $track);
}

# Looks up the LMS urls of tracks, and has the Qobuz plugin cache their
# metadata, which is where the playlist gets titles and covers from.
sub _resolve {
	my ($self, $trackIds, $cb) = @_;

	my %seen;
	my @missing = grep { !exists $self->{urls}->{$_} && !$seen{$_}++ } @$trackIds;
	return $cb->() unless @missing;

	my @chunk = splice @missing, 0, TRACKS_PER_REQUEST;
	my ($appId, $token) = Plugins::QobuzConnect::Plugin::credentials($self->{userId});

	my $weak = $self;
	weaken($weak);

	my $fallback = sub {
		return unless $weak;
		# without metadata, but still playable
		$weak->{urls}->{$_} //= "qobuz://$_.flac" for @chunk;
		$weak->_resolve($trackIds, $cb);
	};

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			return unless $weak;

			my $result = eval { from_json($http->content) };
			my $items = $result && $result->{tracks} && $result->{tracks}->{items};
			if (!$items) {
				$log->warn($weak->_name . ': track/getList failed: ' . ($@ || $http->code));
				return $fallback->();
			}

			my $playable = Plugins::Qobuz::API::Common::_precacheTracks($items);
			$weak->{urls}->{$_} = '' for @chunk;
			$weak->{urls}->{ $_->{id} } = Plugins::Qobuz::API::Common->getUrl($weak->{client}, $_) for @$playable;

			$weak->_resolve($trackIds, $cb);
		},
		sub {
			$log->warn('track/getList failed: ' . $_[1]);
			$fallback->();
		},
		{ timeout => 15 },
	)->post(
		API_URL . "track/getList?app_id=$appId",
		'Content-Type'      => 'application/json',
		'X-App-Id'          => $appId,
		'X-User-Auth-Token' => $token,
		to_json({ tracks_id => [ map { $_ + 0 } @chunk ] }),
	);
}

sub _deviceInfo {
	my ($self) = @_;

	my $client = $self->{client};

	return {
		device_uuid   => $self->_deviceUuid,
		friendly_name => $client->name,
		brand         => 'Lyrion',
		model         => $client->modelName || 'Music Server player',
		serial_number => '',
		type          => M->deviceType($prefs->client($client)->get('deviceType')),
		capabilities  => {
			min_audio_quality     => QUALITY_MP3,
			max_audio_quality     => _maxAudioQuality(),
			# with a fixed volume, the apps show no slider that does nothing
			volume_remote_control => $serverPrefs->client($client)->get('digitalVolumeControl') // 1
				? VOLUME_REMOTE_CONTROL_ALLOWED : VOLUME_REMOTE_CONTROL_NOT_ALLOWED,
		},
		software_version => $self->{version},
	};
}

# Stable per player, so the apps recognise the device after a restart.
sub _deviceUuid {
	my ($self) = @_;
	return md5('qobuz-connect-lms:' . ($self->{client} ? $self->{client}->id : ''));
}

sub _randomUuid {
	return pack(q(C*), map { int(rand(256)) } 1 .. 16);
}

# The Qobuz track id of each track in the LMS playlist, in play order; ''
# for a track from elsewhere.
sub _playlistTrackIds {
	my ($client) = @_;

	return map {
		my ($id) = (Slim::Player::Playlist::url($client, $_) || '') =~ m{^qobuz://(\d+)};
		$id // '';
	} 0 .. Slim::Player::Playlist::count($client) - 1;
}

sub _add {
	my ($client, $urls) = @_;
	$client->execute(['playlist', 'addtracks', 'listref', $urls]) if @$urls;
}

sub _rebuildAround {
	my ($client, $urls, $keep) = @_;

	my $current = Slim::Player::Source::playingSongIndex($client);
	my $count   = Slim::Player::Playlist::count($client);

	$client->execute(['playlist', 'delete', $_]) for reverse($current + 1 .. $count - 1);
	$client->execute(['playlist', 'delete', $_]) for reverse(0 .. $current - 1);

	_add($client, [ @$urls[$keep + 1 .. $#$urls] ]);

	# tracks before the playing one: append each, then move it into place
	my $length = @$urls - $keep;
	for my $index (0 .. $keep - 1) {
		_add($client, [ $urls->[$index] ]);
		$client->execute(['playlist', 'move', $length + $index, $index]);
	}
}

# The queue as it plays (in shuffle order if shuffle is on), and the tracks
# autoplay picked to follow it.
sub _playOrder {
	my ($state) = @_;

	my $tracks   = $state->{tracks} || [];
	my $shuffled = $state->{shuffled_track_indexes} || [];

	my $queue = $state->{shuffle_mode} && @$shuffled == @$tracks
		? [ grep { $_ } map { $tracks->[$_] } @$shuffled ]
		: $tracks;

	return ($queue, $state->{autoplay_tracks} || []);
}

# The same item of the same queue: item ids alone repeat across queues.
sub _same {
	my ($a, $b) = @_;
	return ($a->{queue_item_id} // 0) == ($b->{queue_item_id} // 0) && $a->{track_id} == $b->{track_id};
}

sub _indexOf {
	my ($tracks, $track) = @_;
	for my $index (0 .. $#$tracks) {
		return $index if _same($tracks->[$index], $track);
	}
	return;
}

sub _key {
	my ($tracks) = @_;
	return join ',', map { ($_->{queue_item_id} // 0) . ':' . $_->{track_id} } @$tracks;
}

sub _maxAudioQuality {
	return AUDIO_QUALITY_MAP->{preferences('plugin.qobuz')->get('preferredFormat') // 27};
}

1;
