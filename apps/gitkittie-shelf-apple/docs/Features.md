# Shelf app — Features

**Sign-in.** Paste a login link (Mac, iPhone, iPad) or scan its QR code (iPhone, iPad; camera permission). The link names
the server, which becomes the server URL. The device token is stored in the Keychain, this device only.

**Builds.** Apps, then channels (dev, beta, release), then builds with version, build number, branch, short commit, age and size.
Every build of every platform is listed, marked relative to this device:

| Build | On iPhone / iPad | On a Mac |
|---|---|---|
| iOS | Install (opens the itms-services link) | "iPhone & iPad app. Not for this Mac." Install on iPhone shows a QR of the signed install link; Download .ipa |
| macOS | Greyed out: "Mac only. Not available on this device.", no action | Download |

**Devices** (manage only). Platform, last used, manage flag; revoke (not for this device). Add device: name, valid for
15 minutes, 1 hour, 24 hours or 7 days, may-manage toggle; shows a QR plus copy and share of the single-use link.

**Push tokens** (manage only). List, create (the secret is shown once, with copy), revoke.

**Settings.** Server URL (changing it signs out), this device's name, platform and rights, retention per app and channel
(manage only), sign out (revokes the token, then deletes it).

Refresh: pull to refresh, and a refresh button (Cmd-R on the Mac). Errors show inline in the section they belong to.
A 401 returns to sign-in.

**Not yet:** an "Open in Shelf" universal link (apple-app-site-association), install from the Mac to a USB-connected phone,
update checks inside the app.
