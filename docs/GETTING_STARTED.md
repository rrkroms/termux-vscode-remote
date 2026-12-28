# Getting started — project and user workflow

**Important:** TVR's Phases 0–3 foundation is implemented and unit-tested: `tvr --help`, `tvr version`, `tvr status`, `tvr runtime status`, `tvr runtime verify`, and `tvr ssh status` work on a native Termux target; `tvr runtime install` runs the full gated sequence (feed setup, signature verification against the device's trusted keyring, package install, provenance) with `--yes`. All other `tvr` commands below describe planned behavior and do not work until their implementing phases land .

## 1. What the user needs

- A supported Termux installation on an Android device with a tested architecture/runtime profile.
- Network connectivity between the Android device and a desktop/laptop.
- Termux OpenSSH server configured and reachable using the user's preferred secure authentication.
- Desktop Microsoft VS Code Stable and the official Remote-SSH extension.
- An explicitly trusted glibc package source that provides compatible packages for the detected architecture.

Microsoft does not list Android/Termux among its standard Remote-SSH host platforms, so users must understand this is an unsupported compatibility workaround. [R-01] [R-03]

## 2. Intended first-run sequence

1. Install Termux from a trusted compatible distribution source. Review the [official Termux app project](https://github.com/termux/termux-app) and avoid mixing incompatible app builds/repositories. [R-12]
2. Confirm native Termux works and install/update core packages using the current Termux documentation. [R-11]
3. Configure OpenSSH authentication securely using the official OpenSSH/Termux guidance. TVR does not create keys or weaken authentication.
4. Connect from the desktop with OpenSSH first, using your own host alias, address, user and port. These values are private local configuration and are not supplied by TVR.
5. Run `tvr doctor` to inspect the environment without changing it.
6. Run `tvr install --dry-run` to review package source, trust, runtime and SSH configuration changes.
7. Approve each required repository/key and configuration operation explicitly; do not accept an unknown signing key.
8. Complete `tvr install` and verify runtime/SSH readiness.
9. From the desktop, first verify the SSH host is reachable with the user's OpenSSH client. After TVR configures SSH, run `tvr ssh test-command` in Termux and execute the printed generic command from the desktop. It checks that all three Microsoft variables are present without printing their values.
10. Connect from desktop VS Code Stable using Remote-SSH. Remote-SSH normally attempts to download the matching Server on the remote host and can fall back to downloading locally and transferring it. `remote.SSH.localServerDownload` controls this behavior. TVR does not download the server. [R-24]
11. Return to Termux and run `tvr server scan`. Patch only if the installed commit exactly matches an enabled reviewed profile. An unknown commit remains untouched.
12. Reconnect from VS Code and verify server, workspace, terminal and Git. Run `tvr verify`.

## 3. Why a first connection may be a bootstrap step

TVR does not download Microsoft's server. If the server commit directory does not exist yet, TVR has no launcher to patch. Remote-SSH must install the matching server first. Then TVR can scan and patch only if the installed launcher matches a reviewed profile. [R-01] [R-04]

## 4. Client-side SSH alias example

The user's Windows OpenSSH config may contain an entry like this, with their own values:

```sshconfig
Host <ssh-alias>
    HostName <device-address>
    User <termux-user>
    Port <ssh-port>
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

This follows the documented OpenSSH client `Host` configuration model. [R-09] It is a generic example only. TVR does not write this file and does not manage the Windows client. Keep real address, username and host alias out of public bug reports.

## 5. What the unsupported warning means

If VS Code displays an unsupported remote OS/environment warning, do not assume the TVR setup failed. Microsoft's FAQ documents an unsupported warning for its custom-glibc workaround; Termux itself is not a listed standard host. The warning must not be hidden or bypassed. [R-01] [R-03]

## 6. Existing browser-based code-server

Termux `code-server` is a different browser-based IDE. It is not required for desktop VS Code Remote-SSH. Users may keep both; TVR does not uninstall or modify the browser-based service.


## 7. Network and download requirements

The SSH connection itself uses the authenticated SSH tunnel after connection establishment. Server installation has a separate download phase:

- Remote-SSH normally attempts to download the matching Server from the remote host. If that fails, it can download on the desktop and transfer it over the established connection. The desktop requires outbound HTTPS to `update.code.visualstudio.com` and `vscode.download.prss.microsoft.com`. [R-24]
- The `remote.SSH.localServerDownload` setting can force local download/transfer or prevent the local fallback. If the Android host has no outbound access, the local fallback may still work if the SSH session can transfer files and the desktop can reach Microsoft's download endpoints. [R-24]
- Installing extensions through the VS Code UI can require outbound HTTPS to `marketplace.visualstudio.com` and `*.gallerycdn.vsassets.io` from the client and/or Server side as documented by Microsoft. Some extensions fetch additional dependencies from Microsoft's download domains or their own providers. Manual VSIX installation is a separate option. [R-24]
- TVR does not proxy Microsoft endpoints, download server payloads, mirror Marketplace assets, or bypass network restrictions. It diagnoses server download/install failure separately from glibc/launcher compatibility.

The exact endpoint set may change. Consult current Microsoft Remote-SSH connectivity docs before a release. [R-24]

## 8. Legal and product boundary

Users supply and run their own licensed Microsoft VS Code Stable client and official Remote-SSH extension. TVR must not bundle/repackage the extension or Server, and must not market a hosted Remote Development service. Because the CLI modifies a Microsoft-managed launcher, public product distribution requires legal/licensing review; this guide is not a statement of Microsoft permission or endorsement. [R-23]
