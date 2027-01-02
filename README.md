# Qobuz Connect for Lyrion Music Server

Makes LMS players Qobuz Connect devices: the Qobuz apps on phones, tablets
and desktops list them next to their other devices, and play on them.

- You can see and control your players even away from home, as long as
  the account you use in the app is signed in to the official Qobuz
  plugin in LMS. Guests on your Wi-Fi won't see the players unless
  their account is signed in there too.
- Whoever picks a player plays with their own account: the plugin switches
  the player to that account in the Qobuz plugin, so streams, history and
  recommendations are theirs.
- Players are on by default; switch them off in the plugin's settings
  (Settings > Manage Plugins > Qobuz Connect > Settings).
- When an app picks a player, the Connect queue is copied into the
  player's playlist, so LMS controllers, remotes and buttons keep working.
  Tracks Qobuz's autoplay lines up are added as playback reaches them.
- The LMS controls stay in charge too. Play other Qobuz music from LMS and
  it becomes the queue in the apps. Play anything else, like radio or your
  own files, and the player steps back, as a receiver switched to another
  input does: the apps keep the queue and play it on the phone or computer
  from where LMS left it.
- Picking a player in an app doesn't change what you hear. If it plays,
  it plays on: its Qobuz music becomes the queue in the apps, and with
  anything else the apps show their queue paused until you press play. If
  it doesn't play, the queue comes over as it was in the app, playing or
  paused. If both play, the player wins; the settings can let the app win.

## Install

In the Qobuz plugin's settings in LMS, sign in to each account you want
to use. Make sure your Qobuz app uses one of those accounts.

1. In LMS, open *Settings > Manage Plugins*.
2. At the bottom, under *Additional Repositories*, add

   ```
   https://raw.githubusercontent.com/kaste/lms-plugin-qobuz-connect/main/repo/repo.xml
   ```

   and apply.
3. *Qobuz Connect* now shows up among the third-party plugins. Tick it,
   apply, and let LMS restart.

LMS offers updates from the same repository.

## How it works

The Qobuz plugin does the streaming. This plugin only speaks the Qobuz
Connect protocol: protobuf messages over a WebSocket to the Qobuz cloud,
written after the [qobuz-connect](https://github.com/ciaens/qobuz-connect)
crate (MIT). It relies on internals of the Qobuz plugin and checks for
them at startup.

### Qobuz Connect implementation details

With Qobuz Connect, either the app or the player can supply the credentials.

Some AV receivers and powered speakers work without a stored login.
The player advertises itself over the network using mDNS. The Qobuz app on
a phone or tablet detects this and can connect to the player. The app passes a
temporary authentication token to the player.

In the second approach the player has its own authentication. This is used
when both a phone and a tablet are logged in on the same account. Both devices
register with the Qobuz cloud. Once registered it is possible to start
playing on another player that is also registered. All devices logged in with
the same account stay in sync using the Qobuz Connect method.

This plugin uses the second approach because the Qobuz plugin
running on the LMS server already has its own authentication.
Because the Qobuz cloud synchronises playback, this also means that:

1. It is possible to start/stop playback on a Squeezebox at home even when not
   connected to your home network.
2. A guest on your home network cannot use Qobuz Connect to pick a player
   unless their account is also signed in to the Qobuz plugin.

It looks like we could get this to work with an app ID for the parent Qobuz
plugin that would be eligible to hand out guest credentials.

## Tests

`perl t/renderer.t` runs the renderer against a fake LMS player.

## Releasing

Push a tag named after the version on the commit to release
(`git tag 0.3.0 && git push origin 0.3.0`), or run the *Publish* workflow
by hand with that version. The workflow zips the plugin with the version
set in its `install.xml`, publishes the zip as a release, and then points
`repo/repo.xml` at it with the zip's SHA-1, which LMS checks before
installing. It commits that to the default branch together with the new
version in `install.xml`, so there is nothing to bump beforehand; pull
afterwards.

The zip holds the committed plugin files only, and the same commit and
version always give the same zip. A version that is released already is
refused, so a released zip never changes.

Run by hand without a version, the workflow makes a test build instead: a
pre-release 0.0.1 that the next test build replaces. `repo/repo.xml`
never points at it, so no LMS installs it.
