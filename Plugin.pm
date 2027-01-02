package Plugins::QobuzConnect::Plugin;

# Makes LMS players Qobuz Connect devices: the Qobuz apps on phones and
# desktops can pick them and play on them. Every player shows up for every
# account signed in to the Qobuz plugin, which does the streaming.

use strict;
use base qw(Slim::Plugin::Base);

use Scalar::Util qw(blessed);

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::QobuzConnect::Renderer;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.qobuzconnect',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_QOBUZ_CONNECT',
});

my $prefs = preferences('plugin.qobuzconnect');

# client id => Qobuz user id => Plugins::QobuzConnect::Renderer
my %renderers;

my $version;

sub initPlugin {
	my $class = shift;

	$class->SUPER::initPlugin(@_);

	$version = $class->_pluginDataFor('version');

	if (main::WEBUI) {
		require Plugins::QobuzConnect::Settings;
		Plugins::QobuzConnect::Settings->new;
	}
}

# Runs after every plugin's initPlugin, so the Qobuz plugin is loaded by now.
sub postinitPlugin {
	if (!qobuzIsUsable()) {
		$log->warn('The Qobuz plugin is missing or incompatible, Qobuz Connect stays off.');
		return;
	}

	Slim::Control::Request::subscribe(\&_clientEvent, [['client'], ['new', 'reconnect', 'disconnect', 'forget']]);

	$prefs->setChange(sub { sync($_[2]) }, 'enabled');

	# The apps only see a new icon when the player joins again.
	$prefs->setChange(sub {
		my $client = $_[2];
		_stop($client, $_) for keys %{ $renderers{ $client->id } || {} };
		sync($client);
	}, 'deviceType');

	# A fixed volume takes the slider away in the apps.
	preferences('server')->setChange(sub {
		my $client = $_[2];
		$_->reportDeviceInfo for values %{ $renderers{ $client->id } || {} };
	}, 'digitalVolumeControl');

	# Accounts come and go, or sign in again: connect the new ones, drop the
	# removed ones, and give those Qobuz refused another try. The others
	# keep their connection.
	preferences('plugin.qobuz')->setChange(sub {
		for my $client (Slim::Player::Client::clients()) {
			for my $renderer (values %{ $renderers{ $client->id } || {} }) {
				_stop($client, $renderer->userId) if $renderer->status eq 'rejected';
			}
			sync($client);
		}
	}, 'accounts');

	preferences('plugin.qobuz')->setChange(sub {
		for my $client (Slim::Player::Client::clients()) {
			$_->reportDeviceInfo for values %{ $renderers{ $client->id } || {} };
		}
	}, 'preferredFormat');

	sync($_) for Slim::Player::Client::clients();
}

sub shutdownPlugin {
	for my $byAccount (values %renderers) {
		$_->stop for values %$byAccount;
	}
	%renderers = ();
}

# Every enabled player shows up in the apps of every Qobuz account, so
# everyone picks speakers for themselves. Players are on unless switched off.
sub isEnabled {
	my ($client) = @_;
	return $prefs->client($client)->get('enabled') // 1;
}

# The icon the apps show next to the player: a speaker unless picked otherwise.
sub deviceType {
	my ($client) = @_;
	return $prefs->client($client)->get('deviceType') || 'SPEAKER';
}

# Starts or stops the player's Qobuz Connect devices, one per account, to
# match its setting and the Qobuz plugin's accounts.
sub sync {
	my ($client) = @_;

	return unless blessed $client && $client->can('id');

	my $id = $client->id;
	my %wanted;
	if (isEnabled($client) && $client->connected && qobuzIsUsable()) {
		%wanted = map { $_->[1] => 1 } @{ Plugins::Qobuz::API::Common::getAccountList() };
	}

	my $byAccount = $renderers{$id} ||= {};

	for my $userId (grep { !$byAccount->{$_} } keys %wanted) {
		main::INFOLOG && $log->is_info && $log->info($client->name . ": joining Qobuz Connect for account $userId");
		$byAccount->{$userId} = Plugins::QobuzConnect::Renderer->new($client, $userId, $version);
	}

	_stop($client, $_) for grep { !$wanted{$_} } keys %$byAccount;

	delete $renderers{$id} unless %$byAccount;
}

sub _stop {
	my ($client, $userId) = @_;

	my $byAccount = $renderers{ $client->id } or return;
	my $renderer = delete $byAccount->{$userId} or return;

	main::INFOLOG && $log->is_info && $log->info($client->name . ": leaving Qobuz Connect for account $userId");
	$renderer->stop;
}

# An app picked the player: its account now plays on it, so the Qobuz
# plugin streams with that account, and Qobuz files the plays under it.
# Another account that played on the player stops.
sub activated {
	my ($client, $active) = @_;

	my $qobuzPrefs = preferences('plugin.qobuz')->client($client);
	$qobuzPrefs->set('userId', $active->userId) if ($qobuzPrefs->get('userId') || '') ne $active->userId;

	for my $renderer (values %{ $renderers{ $client->id } || {} }) {
		$renderer->yield unless $renderer == $active;
	}
}

# [account name, status, last error] per account: status is connecting,
# ready, active or rejected; the error says why the last try to join failed
sub status {
	my ($client) = @_;

	my $byAccount = $renderers{ $client->id } || {};
	return [ map { [ accountName($_), $byAccount->{$_}->status, $byAccount->{$_}->lastError ] } sort keys %$byAccount ];
}

# The Qobuz plugin's app id and the account's token.
sub credentials {
	my ($userId) = @_;
	return (Plugins::Qobuz::API->aid, Plugins::Qobuz::API::Common->getToken($userId));
}

sub accountName {
	my ($userId) = @_;

	my $account = Plugins::Qobuz::API::Common->getAccountData($userId) || {};
	my $user = $account->{userdata} || {};
	return $user->{display_name} || $user->{login} || $userId;
}

# The Qobuz plugin's internals this relies on.
sub qobuzIsUsable {
	return Slim::Utils::PluginManager->isEnabled('Plugins::Qobuz::Plugin')
		&& Plugins::Qobuz::API->can('aid')
		&& Plugins::Qobuz::API::Common->can('getToken')
		&& Plugins::Qobuz::API::Common->can('getAccountList')
		&& Plugins::Qobuz::API::Common->can('getAccountData')
		&& Plugins::Qobuz::API::Common->can('getUrl')
		&& Plugins::Qobuz::API::Common->can('_precacheTracks') ? 1 : 0;
}

sub _clientEvent {
	my ($request) = @_;

	my $client = $request->client or return;

	if ($request->isCommand([['client'], ['disconnect', 'forget']])) {
		_stop($client, $_) for keys %{ $renderers{ $client->id } || {} };
		delete $renderers{ $client->id };
		return;
	}

	sync($client);
}

1;
