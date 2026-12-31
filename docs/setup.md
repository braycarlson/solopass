# Setup

This page describes how to install solopass.

```sh
curl -fsSL https://raw.githubusercontent.com/braycarlson/solopass/main/contrib/install.sh | sh
```

Run the command as your own user, without sudo. The script installs the Twingate client, solopass and a polkit rule. If Twingate is not configured, it also runs `sudo twingate setup`.

solopass is installed in `~/.local/bin` and starts in the system tray when you sign in. To change this, use the **Start at login** switch in the window. GNOME requires the AppIndicator extension to display the icon. Without a system tray, the window is opened instead.

## Permissions

The polkit rule allows you to connect, disconnect and switch accounts without a password. It applies to local users in the `sudo` or `wheel` group. The rule is installed at `/etc/polkit-1/rules.d/50-solopass.rules`.

The **Service log** link displays the log of the Twingate service. Your user must be in the `adm`, `systemd-journal` or `wheel` group to read it.
