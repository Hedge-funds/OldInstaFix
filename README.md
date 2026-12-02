# OldInstaFix

[Русская версия](README.ru.md)

OldInstaFix is a jailbreak tweak that restores core Instagram features on the iPad 2 running iOS 9.3.5. It targets Instagram 75.0.0.23.99, build 135054585, with the matching armv7 executable.

## Features

- Home feed, Stories, and Reels for browsing and watching content.
- Likes, comments with supported GIFs and photos, and Direct messages.
- A floating navigation dock for switching between the main screens.
- An optional iPad fullscreen layout. Use **Profile → ☰ → Settings → Fullscreen mode** to turn it on or off. Reopen Instagram after changing the switch.
- A separate SpringBoard module, OIFLaunchFullscreen, for the fullscreen launch screen on iOS 9.3.5.

## Requirements and installation

Use a jailbroken iPad 2 with MobileSubstrate and the matching Instagram build. The project does not include the Instagram app.

Build with Theos and the iOS 9.3 SDK:

```sh
make package FINALPACKAGE=1
```

Install the resulting `.deb` on the iPad and reopen Instagram. The SpringBoard launch module requires a respring to load.

## Apple Push and certificates

[APNsCertFix](https://github.com/Hedge-funds/APNsCertFix) is a separate tweak for the iOS 9.3.5 push daemon. It addresses a TLS compatibility problem between `apsd` and Apple Push. OldInstaFix handles Instagram's registration of the token issued by iOS. Instagram can reject registration on a freshly signed-in account even when iOS successfully issues a token.
