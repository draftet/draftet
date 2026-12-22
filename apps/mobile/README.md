# Mobile app

The web client (`apps/web`) in a Capacitor shell for iOS and Android. It runs the same code,
including the offline system: SQLite in the app's private storage (OPFS), the outbox, kept pages
and offline merges.

What differs from the web client:

- It isn't served by a server, so the sign-in screen asks for the server's address
  (`apps/web/src/client/server.ts`). The API and socket are called from the app's own origin
  (`capacitor://localhost` on iOS, `https://localhost` on Android), which the backend allows
  (`BackendWeb.AppOrigins`).
- Single sign-on opens the system's browser; the server hands the one-time code back through the
  app's URL scheme, `draftet://sso?…` (`?client=mobile` on `/auth/oidc/...`).

## Build

```sh
npm install           # at the repository root
cd apps/mobile
npm run build         # builds apps/web and copies it into both native projects (cap sync)
npm run android       # opens Android Studio
npm run ios           # opens Xcode (macOS)
```

The Android debug APK can also be built without Android Studio, with the Android SDK:
`cd android && ./gradlew assembleDebug` (`app/build/outputs/apk/debug/app-debug.apk`).

iOS uses Swift Package Manager (no CocoaPods).

## Servers on plain http

The app's pages are a secure context whatever the server's scheme is, so it can also use a server
on plain http (enter the address with `http://`), e.g. a development server on a private network.
Android allows this in debug builds only (`android/app/src/debug/res/xml/network_security_config.xml`);
iOS allows it through `NSAllowsArbitraryLoads` in `Info.plist`, which should be narrowed before a
release.
