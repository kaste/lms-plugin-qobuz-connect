package Plugins::QobuzConnect::Messages;

# The parts of the Qobuz Connect protocol a renderer needs. The cloud socket
# carries frames: a varint kind, a varint length and a protobuf body. Payload
# frames carry a batch of Qobuz Connect messages.
#
# Field numbers follow the protocol description of the qobuz-connect crate
# (https://github.com/ciaens/qobuz-connect, MIT licensed).

use strict;

use Time::HiRes;

use Plugins::QobuzConnect::Protobuf;

use Exporter qw(import);

use constant {
	FRAME_AUTHENTICATE => 1,
	FRAME_SUBSCRIBE    => 2,
	FRAME_PAYLOAD      => 6,
	FRAME_ERROR        => 9,
	FRAME_DISCONNECT   => 10,

	PROTO_QCONNECT  => 1,
	BACKEND_CHANNEL => "\x02",
};

# Qobuz Connect message types
use constant {
	MSG_ERROR                         => 1,
	MSG_RNDR_DEVICE_INFO_UPDATED      => 22,
	MSG_RNDR_STATE_UPDATED            => 23,
	MSG_RNDR_VOLUME_CHANGED           => 25,
	MSG_RNDR_FILE_AUDIO_QUALITY_CHANGED => 26,
	MSG_RNDR_MAX_AUDIO_QUALITY_CHANGED => 28,
	MSG_RNDR_VOLUME_MUTED             => 29,
	MSG_SET_STATE                     => 41,
	MSG_SET_VOLUME                    => 42,
	MSG_SET_ACTIVE                    => 43,
	MSG_SET_MAX_AUDIO_QUALITY         => 44,
	MSG_SET_LOOP_MODE                 => 45,
	MSG_SET_SHUFFLE_MODE              => 46,
	MSG_MUTE_VOLUME                   => 47,
	MSG_JOIN_SESSION                  => 61,
	MSG_SET_ACTIVE_RENDERER           => 63,
	MSG_QUEUE_LOAD_TRACKS             => 66,
	MSG_ASK_FOR_QUEUE_STATE           => 76,
	MSG_SESSION_STATE                 => 81,
	MSG_RENDERER_STATE_UPDATED        => 82,
	MSG_ADD_RENDERER                  => 83,
	MSG_ACTIVE_RENDERER_CHANGED       => 86,
	MSG_QUEUE_STATE                   => 90,
	MSG_QUEUE_TRACKS_LOADED           => 91,
	MSG_LOOP_MODE_SET                 => 97,
};

# Queue changes other than the full state and a load: we only take their
# queue version, then ask for the full state.
my @QUEUE_CHANGES = (88, 89, 92 .. 96, 102 .. 105);

use constant {
	PLAYING_STOPPED => 1,
	PLAYING_PLAYING => 2,
	PLAYING_PAUSED  => 3,

	BUFFER_BUFFERING => 1,
	BUFFER_OK        => 2,

	LOOP_OFF        => 1,
	LOOP_REPEAT_ONE => 2,
	LOOP_REPEAT_ALL => 3,

	QUALITY_MP3          => 1,
	QUALITY_CD           => 2,
	QUALITY_HIRES_LEVEL1 => 3,
	QUALITY_HIRES_LEVEL2 => 4,
	QUALITY_HIRES_LEVEL3 => 5,

	DEVICE_SPEAKER => 1,
	VOLUME_REMOTE_CONTROL_UNKNOWN => 0,
	VOLUME_REMOTE_CONTROL_NOT_ALLOWED => 1,
	VOLUME_REMOTE_CONTROL_ALLOWED => 2,
	NETWORK_WIFI => 1,
};

# The icons the Qobuz apps show next to a device, in the order of their type
# numbers: SPEAKER is 1.
my @DEVICE_TYPES = qw(SPEAKER STREAMER TV SOUNDBAR COMPUTER MOBILE CAST HEADPHONES TABLET);

# every constant below, for the modules that use them
our @EXPORT = grep { /^(?:MSG|PLAYING|BUFFER|LOOP|QUALITY|DEVICE|VOLUME|NETWORK|FRAME)_/ } keys %Plugins::QobuzConnect::Messages::;

# message type => the QConnectMessage field carrying it; the field number is
# the type, except for errors (type 1, field 2)
my %MESSAGE_FIELDS = (
	1  => ['error', 'Error'],
	22 => ['rndr_srvr_device_info_updated', 'RndrSrvrDeviceInfoUpdated'],
	23 => ['rndr_srvr_state_updated', 'RndrSrvrStateUpdated'],
	25 => ['rndr_srvr_volume_changed', 'RndrSrvrVolumeChanged'],
	26 => ['rndr_srvr_file_audio_quality_changed', 'RndrSrvrFileAudioQualityChanged'],
	28 => ['rndr_srvr_max_audio_quality_changed', 'RndrSrvrMaxAudioQualityChanged'],
	29 => ['rndr_srvr_volume_muted', 'RndrSrvrVolumeMuted'],
	41 => ['srvr_rndr_set_state', 'SrvrRndrSetState'],
	42 => ['srvr_rndr_set_volume', 'SrvrRndrSetVolume'],
	43 => ['srvr_rndr_set_active', 'SrvrRndrSetActive'],
	44 => ['srvr_rndr_set_max_audio_quality', 'EnumValue'],
	45 => ['srvr_rndr_set_loop_mode', 'EnumValue'],
	46 => ['srvr_rndr_set_shuffle_mode', 'BoolValue'],
	47 => ['srvr_rndr_mute_volume', 'BoolValue'],
	61 => ['ctrl_srvr_join_session', 'CtrlSrvrJoinSession'],
	63 => ['ctrl_srvr_set_active_renderer', 'CtrlSrvrSetActiveRenderer'],
	66 => ['ctrl_srvr_queue_load_tracks', 'CtrlSrvrQueueLoadTracks'],
	76 => ['ctrl_srvr_ask_for_queue_state', 'CtrlSrvrAskForQueueState'],
	81 => ['srvr_ctrl_session_state', 'SrvrCtrlSessionState'],
	82 => ['srvr_ctrl_renderer_state_updated', 'SrvrCtrlRendererStateUpdated'],
	83 => ['srvr_ctrl_add_renderer', 'SrvrCtrlAddRenderer'],
	86 => ['srvr_ctrl_active_renderer_changed', 'IntValue'],
	90 => ['srvr_ctrl_queue_state', 'SrvrCtrlQueueState'],
	91 => ['srvr_ctrl_queue_tracks_loaded', 'SrvrCtrlQueueTracksLoaded'],
	97 => ['srvr_ctrl_loop_mode_set', 'EnumValue'],
	map { $_ => ["queue_change_$_", 'QueueChange'] } @QUEUE_CHANGES,
);

my $codec = Plugins::QobuzConnect::Protobuf->new({
	# the cloud socket
	Authenticate => { 1 => ['msg_id', 'uint32'], 2 => ['msg_date', 'uint64'], 3 => ['jwt', 'string'] },
	Subscribe    => { 1 => ['msg_id', 'uint32'], 2 => ['msg_date', 'uint64'], 3 => ['proto', 'uint32'], 4 => ['channels', 'bytes', 1] },
	Payload      => {
		1 => ['msg_id', 'uint32'],
		2 => ['msg_date', 'uint64'],
		3 => ['proto', 'uint32'],
		4 => ['src', 'bytes'],
		5 => ['dests', 'bytes', 1],
		7 => ['payload', 'bytes'],
	},
	Disconnect => { 1 => ['msg_id', 'uint32'], 2 => ['msg_date', 'uint64'], 3 => ['reconnect', 'bool'] },

	# Qobuz Connect
	QConnectBatch => {
		1 => ['messages_time', 'fixed64'],
		2 => ['messages_id', 'int32'],
		3 => ['messages', 'QConnectMessage', 1],
	},
	QConnectMessage => {
		1 => ['message_type', 'enum'],
		map { ($_ == MSG_ERROR ? 2 : $_) => $MESSAGE_FIELDS{$_} } keys %MESSAGE_FIELDS,
	},

	Error        => { 1 => ['code', 'string'], 2 => ['message', 'string'] },
	QueueVersion => { 1 => ['major', 'uint32'], 2 => ['minor', 'uint32'] },
	QueueTrack   => { 1 => ['queue_item_id', 'int32'], 2 => ['track_id', 'fixed32'] },
	QueueTrackRef => { 1 => ['queue_item_id', 'int32'], 2 => ['track_id', 'fixed32'], 3 => ['context_uuid', 'bytes'] },
	Position     => { 1 => ['timestamp', 'fixed64'], 2 => ['value', 'uint32'] },
	EnumValue    => { 1 => ['value', 'enum'] },
	BoolValue    => { 1 => ['value', 'bool'] },
	IntValue     => { 1 => ['value', 'int32'] },
	QueueChange  => { 1 => ['queue_version', 'QueueVersion'] },

	DeviceInfo => {
		1 => ['device_uuid', 'bytes'],
		2 => ['friendly_name', 'string'],
		3 => ['brand', 'string'],
		4 => ['model', 'string'],
		5 => ['serial_number', 'string'],
		6 => ['type', 'enum'],
		7 => ['capabilities', 'DeviceCapabilities'],
		8 => ['software_version', 'string'],
	},
	DeviceCapabilities => {
		1 => ['min_audio_quality', 'enum'],
		2 => ['max_audio_quality', 'enum'],
		3 => ['volume_remote_control', 'enum'],
	},

	CtrlSrvrJoinSession      => { 1 => ['session_uuid', 'bytes'], 2 => ['device_info', 'DeviceInfo'] },
	CtrlSrvrSetActiveRenderer => { 1 => ['renderer_id', 'int32'] },
	CtrlSrvrAskForQueueState => { 1 => ['queue_version_ref', 'QueueVersion'], 2 => ['action_uuid', 'bytes'] },
	CtrlSrvrQueueLoadTracks  => {
		1  => ['queue_version_ref', 'QueueVersion'],
		2  => ['action_uuid', 'bytes'],
		3  => ['track_ids', 'fixed32', 1],
		4  => ['queue_position', 'uint32'],
		7  => ['shuffle_mode', 'bool'],
		8  => ['context_uuid', 'bytes'],
		9  => ['autoplay_reset', 'bool'],
		10 => ['autoplay_loading', 'bool'],
	},

	SrvrCtrlSessionState => {
		1 => ['session_uuid', 'bytes'],
		2 => ['active_renderer_id', 'int32'],
		3 => ['queue_version', 'QueueVersion'],
		4 => ['playing_state', 'enum'],
		5 => ['loop_mode', 'enum'],
	},
	SrvrCtrlAddRenderer => { 1 => ['renderer_id', 'int32'], 2 => ['device_info', 'DeviceInfo'] },
	SrvrCtrlRendererStateUpdated => {
		1 => ['renderer_id', 'int32'],
		2 => ['status', 'enum'],
		3 => ['player_state', 'RendererState'],
	},
	RendererState => {
		1 => ['playing_state', 'enum'],
		2 => ['buffer_state', 'enum'],
		3 => ['current_position', 'Position'],
		4 => ['duration', 'uint32'],
		5 => ['current_queue_item_id', 'int32'],
	},
	SrvrCtrlQueueState => {
		1 => ['queue_version', 'QueueVersion'],
		2 => ['action_uuid', 'bytes'],
		3 => ['tracks', 'QueueTrackRef', 1],
		4 => ['shuffle_mode', 'bool'],
		5 => ['shuffled_track_indexes', 'uint32', 1],
		6 => ['autoplay_mode', 'bool'],
		7 => ['autoplay_loading', 'bool'],
		8 => ['autoplay_tracks', 'QueueTrackRef', 1],
	},
	SrvrCtrlQueueTracksLoaded => {
		1 => ['queue_version', 'QueueVersion'],
		2 => ['action_uuid', 'bytes'],
		3 => ['tracks', 'QueueTrack', 1],
		4 => ['queue_position', 'uint32'],
	},

	SrvrRndrSetState => {
		1 => ['playing_state', 'enum'],
		2 => ['current_position', 'uint32'],
		3 => ['queue_version', 'QueueVersion'],
		4 => ['current_track', 'QueueTrackRef'],
		5 => ['next_track', 'QueueTrackRef'],
	},
	SrvrRndrSetVolume => { 1 => ['volume', 'uint32'], 2 => ['volume_delta', 'int32'] },
	SrvrRndrSetActive => { 1 => ['active', 'bool'] },

	RndrSrvrDeviceInfoUpdated => { 1 => ['device_info', 'DeviceInfo'] },
	RndrSrvrStateUpdated => { 1 => ['state', 'QueueRendererState'] },
	QueueRendererState => {
		1 => ['playing_state', 'enum'],
		2 => ['buffer_state', 'enum'],
		3 => ['current_position', 'Position'],
		4 => ['duration', 'uint32'],
		5 => ['queue_version', 'QueueVersion'],
		6 => ['current_queue_item_id', 'int32'],
		7 => ['next_queue_item_id', 'int32'],
	},
	RndrSrvrVolumeChanged => { 1 => ['volume', 'uint32'] },
	RndrSrvrVolumeMuted   => { 1 => ['value', 'bool'] },
	RndrSrvrFileAudioQualityChanged => {
		1 => ['sampling_rate', 'uint32'],
		2 => ['bit_depth', 'uint32'],
		3 => ['nb_channels', 'uint32'],
		4 => ['audio_quality', 'enum'],
	},
	RndrSrvrMaxAudioQualityChanged => { 1 => ['max_audio_quality', 'enum'], 2 => ['network_type', 'enum'] },
});

my %FRAME_TYPES = (
	FRAME_AUTHENTICATE() => 'Authenticate',
	FRAME_SUBSCRIBE()    => 'Subscribe',
	FRAME_PAYLOAD()      => 'Payload',
	FRAME_DISCONNECT()   => 'Disconnect',
);

# [kind, message] pairs => the bytes of one WebSocket message
sub encodeFrames {
	my $class = shift;

	return join '', map {
		my ($kind, $message) = @$_;
		my $body = $codec->encode($FRAME_TYPES{$kind}, $message);
		Plugins::QobuzConnect::Protobuf::_varint($kind) . Plugins::QobuzConnect::Protobuf::_varint(length $body) . $body;
	} @_;
}

# The bytes of one WebSocket message => [kind, message] pairs. Frames of
# unknown kinds come with their raw body.
sub decodeFrames {
	my ($class, $bytes) = @_;

	my @frames;
	my $pos = 0;
	while ($pos < length $bytes) {
		my ($kind) = Plugins::QobuzConnect::Protobuf::_readVarint(\$bytes, \$pos);
		my ($length) = Plugins::QobuzConnect::Protobuf::_readVarint(\$bytes, \$pos);
		my $body = Plugins::QobuzConnect::Protobuf::_take(\$bytes, \$pos, $length);
		my $type = $FRAME_TYPES{$kind};
		push @frames, [ $kind, $type ? $codec->decode($type, $body) : $body ];
	}
	return @frames;
}

sub authenticate {
	my ($class, $msgId, $jwt) = @_;
	return [ FRAME_AUTHENTICATE, { msg_id => $msgId, msg_date => nowMs(), jwt => $jwt } ];
}

sub subscribe {
	my ($class, $msgId) = @_;
	return [ FRAME_SUBSCRIBE, { msg_id => $msgId, msg_date => nowMs(), proto => PROTO_QCONNECT } ];
}

# Qobuz Connect messages for the backend, in one payload frame
sub payload {
	my ($class, $msgId, $batchId, @messages) = @_;

	my $batch = $codec->encode('QConnectBatch', {
		messages_time => nowMs(),
		messages_id   => $batchId,
		messages      => \@messages,
	});

	return [ FRAME_PAYLOAD, {
		msg_id   => $msgId,
		msg_date => nowMs(),
		proto    => PROTO_QCONNECT,
		dests    => [ BACKEND_CHANNEL ],
		payload  => $batch,
	} ];
}

sub messages {
	my ($class, $payload) = @_;
	return @{ $codec->decode('QConnectBatch', $payload->{payload} || '')->{messages} || [] };
}

sub isQueueChange {
	my ($class, $type) = @_;
	return grep { $_ == $type } @QUEUE_CHANGES;
}

# The field of a message that carries its content, by message type
sub body {
	my ($class, $message) = @_;
	my $field = $MESSAGE_FIELDS{ $message->{message_type} || 0 } or return;
	return $message->{ $field->[0] };
}

# A message of `type` with `body` in the matching field
sub message {
	my ($class, $type, $body) = @_;
	return { message_type => $type, $MESSAGE_FIELDS{$type}->[0] => $body };
}

sub nowMs {
	return int(Time::HiRes::time() * 1000);
}

sub deviceTypes {
	return @DEVICE_TYPES;
}

# The type number of an icon; a speaker for an unknown one
sub deviceType {
	my ($class, $name) = @_;
	my ($index) = grep { $DEVICE_TYPES[$_] eq ($name // '') } 0 .. $#DEVICE_TYPES;
	return defined $index ? $index + 1 : DEVICE_SPEAKER;
}

1;
