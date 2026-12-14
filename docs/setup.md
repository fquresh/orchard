# Setup notes

The **Welcome & Setup Guide** opens on first launch. Choose **Help → Welcome & Setup Guide…** to revisit it.

## Package a disk image

Run `./scripts/package-dmg.sh` from the checkout to build `dist/Orchard-0.2.0.dmg`. Use `--out <dir>` to change the destination or `--no-build` to reuse release binaries. Drag Orchard.app to Applications and follow Install.txt to start the monitor.

The default app signature is ad hoc. For distribution, set `ORCHARD_SIGN_IDENTITY` to your Developer ID Application identity to sign the app, CLI tools and disk image. Set `ORCHARD_NOTARY_PROFILE` as well to submit using a saved notarytool keychain profile and staple the ticket. Use the final SHA-256 printed by the script to replace `:no_check` in the [cask template](../packaging/homebrew/orchard.rb) before release.

## Try it without installing

From the checkout, run

```sh
./scripts/bundle.sh
swift build -c release --product orchard
open build/Orchard.app
.build/release/orchard --foreground
```

Leave the terminal open while you use the app. Press Control-C to stop the monitor. Quit the app before installing the login service.

## An empty window

Start a session in a supported coding tool, then check what the monitor sees.

```sh
~/Applications/Orchard/orchctl status
```

If it can't connect, check the login service and its log.

```sh
launchctl print "gui/$(id -u)/dev.orchard.service"
tail -n 30 ~/.orchard/log/launchd.log
```

Only one process can own a monitor directory. Stop a foreground run before you start the login service. For a separate test instance, pass `--home` to both `orchard` and `orchctl`. Set `ORCHARD_SOCKET` to the full path of that instance's `orchard.sock` when launching the app.

### Use a separate Orchard directory

Set `ORCHARD_HOME` to the same absolute directory for the monitor, app and report readers to move daemon data, local history and `fleet.json` out of `~/.orchard`. The CLI flag `--home` takes precedence. Also set `ORCHARD_SOCKET="$ORCHARD_HOME/orchard.sock"` for the app. Launch the app from that environment so it inherits both variables.

## Claude Code hooks

Orchard can read sessions without hooks. If you want supported permission requests to reach the inspector, run this after installing the login service.

```sh
~/.orchard/bin/orchctl hooks print
```

Review the output. Merge the entries into the existing `hooks` arrays in `~/.claude/settings.json` and keep any hooks you already use. Start a fresh session. The command only prints the settings.

If the original request changes or the connection drops, reopen the request before deciding. Use the original terminal if the details are incomplete. Remove the Orchard hook entries before uninstalling.

## Connect a second Mac with Tailscale

For **Guided Tailscale Setup**, choose **Help → Connect a Second Mac…** or **Settings → Devices → Guided Tailscale Setup…**. The helper shows Tailscale status and commands to copy to the other Mac. You decide when to run them.

Say you use Orchard on your laptop and run agents on a desktop. You only need to set up access in one direction.

1. Install Orchard on both Macs using the [login service instructions](../README.md#install). Connect both to Tailscale with the same account.
2. On your **laptop**, open Tailscale and find this Mac’s device name.
3. On the **desktop**, replace `my-laptop` below with that name and run both commands.

   **Only allow a Mac you trust.** It can respond to supported permission requests. If you only want to share a status report, use **File → Copy Fleet Summary → Hide Project and Branch Names** instead.

   ```sh
   ~/.orchard/bin/orchctl allow my-laptop
   ~/.orchard/bin/orchctl tailnet on
   ```

4. Give the desktop up to 15 seconds to apply the change. On your **laptop**, press **⌘R** in Orchard and check **Settings → Devices**. The desktop’s sessions appear alongside your local ones.

### If the desktop doesn’t appear

Orchard reads the device list from the Tailscale command-line tool and tries to reach online devices on TCP port 23947. Both Macs need to be untagged and have a Tailscale IPv4 address. Discovery skips shared devices and devices owned by another user.

Check that both Macs are awake and connected. On the desktop, run `~/.orchard/bin/orchctl doctor` and check the listener. Keep the output private. It can include device names and network addresses.

### Turn off remote access

On the desktop, run the following commands. The restart closes existing connections and briefly interrupts local monitoring.

```sh
~/.orchard/bin/orchctl tailnet off
launchctl kickstart -k "gui/$(id -u)/dev.orchard.service"
```

## Uninstall

Quit the app first. If you set up hooks, remove them. From the checkout, run the scripts for the components you installed.

```sh
./scripts/uninstall-daemon.sh
./scripts/uninstall-local.sh
```

The first script removes the login job, its binaries and its configuration. It leaves the machine ID and logs in `~/.orchard`. The second removes the files listed in the local installation marker.
