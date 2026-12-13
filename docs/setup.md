# Setup notes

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

## Claude Code hooks

Orchard can read sessions without hooks. If you want supported permission requests to reach the inspector, run this after installing the login service.

```sh
~/.orchard/bin/orchctl hooks print
```

Review the output. Merge the entries into the existing `hooks` arrays in `~/.claude/settings.json` and keep any hooks you already use. Start a fresh session. The command only prints the settings.

If the original request changes or the connection drops, reopen the request before deciding. Use the original terminal if the details are incomplete. Remove the Orchard hook entries before uninstalling.

## A second Mac

Install Orchard on the second Mac first. With Tailscale running on both machines, run the following on the Mac you want to monitor. Replace `my-laptop` with the Tailscale name of the Mac you're reading from.

```sh
~/.orchard/bin/orchctl allow my-laptop
~/.orchard/bin/orchctl tailnet on
```

This allows the named device to reach the monitor on TCP port 23947. Only allow a machine you trust to control sessions. For read access alone, send a snapshot instead.

From the laptop, replace `my-worker` with the other Mac's name.

```sh
~/Applications/Orchard/orchctl summary --host my-worker
```

Run `~/.orchard/bin/orchctl tailnet off` on the monitored Mac to turn off remote listening. Restart the service to end any existing connections.

## Uninstall

Quit the app first. If you set up hooks, remove them. From the checkout, run the scripts for the components you installed.

```sh
./scripts/uninstall-daemon.sh
./scripts/uninstall-local.sh
```

The first script removes the login job, its binaries and its configuration. It leaves the machine ID and logs in `~/.orchard`. The second removes the files listed in the local installation marker.
