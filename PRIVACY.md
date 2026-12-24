# JellyGo Privacy Policy

**Effective:** December 24, 2026
**App version:** 1.4.1 and later
**Applies to:** iOS and iPadOS

## The short version

JellyGo is a client for **your own** Jellyfin media servers. It talks to the servers you add and, if you choose to add Live TV lists of your own, to the addresses in those lists. We — the developer — don't run any servers that see your library, your watch history, or your credentials. There's no analytics, no ad tracking, and nothing to sell, because we never receive the data in the first place.

## 1. What JellyGo connects to

JellyGo is a native player for [Jellyfin](https://jellyfin.org/), an open-source media server that you — or someone you trust — host and control. Your login and every request for a poster, a video stream, or a "mark as watched" action goes directly from your device to the server you added, over the network you configure. We have no server in the middle and no copy of any of it.

**Finding servers.** With your permission, JellyGo looks for Jellyfin servers on your local network. The result stays on your device.

**Your own Live TV lists (optional).** You can add playlist (M3U) and guide (XMLTV) addresses yourself. JellyGo then contacts those addresses, and the channel streams and channel logos they point to, directly from your device. Whoever runs them can see your IP address, as with any website you visit, and their own privacy terms apply. JellyGo does not supply any lists or channels. If you add a list to your Jellyfin server instead of to the device, its address is sent to that server.

**Apple.** Purchases are handled by the App Store (see section 4).

## 2. What we don't collect

JellyGo has no account system of its own and no backend. As the developer, we do not receive, store, or have access to:

- Your Jellyfin username, password, or access tokens
- What you watch, search for, or download
- Your servers' addresses or network location
- Your Live TV lists and the channels you watch
- Analytics, crash reports, or usage statistics
- Advertising identifiers — JellyGo shows no ads and does no tracking

## 3. What's stored on your device

Everything JellyGo needs to work day-to-day stays local to your device, inside the app's own sandboxed storage:

| Data | Where | Why |
|---|---|---|
| Login tokens | iOS Keychain | So you stay signed in without re-entering your password |
| Addresses of your Live TV lists and guides | iOS Keychain | They can contain a user name and password |
| Server addresses, account names, recent searches | On-device settings | Switching accounts and searching faster |
| Channel lists and guide data | App storage | Opening Live TV without downloading them each time |
| Posters & artwork | App cache | Faster browsing; cleared automatically or via Settings |
| Downloaded videos & subtitles | App storage | Offline playback you explicitly requested |
| App preferences | On-device settings | Remembers things like playback quality and app language |

None of this leaves your device except when it's needed to talk to your own Jellyfin server or to a list address you added (for example, reporting playback progress to your server so "Continue Watching" works).

Deleting the app removes its files and settings. iOS can keep Keychain items after an app is deleted, so to remove those too, sign out of your accounts and delete your Live TV lists in JellyGo first.

## 4. In-app purchases

JellyGo Pro is a one-time purchase handled entirely by Apple through StoreKit. Your payment details go to Apple, not to us — we only receive confirmation that an entitlement was purchased, so Pro features stay unlocked.

## 5. Third-party libraries

Playback is powered by open-source engines (KSPlayer/FFmpeg and MobileVLCKit) that run entirely on your device to decode and render video. They don't communicate with anyone on their own — they only open the server and list addresses described in section 1.

## 6. Children's privacy

JellyGo isn't directed at children and doesn't knowingly collect information from anyone, of any age — there's simply no collection mechanism to speak of. Content shown in the app depends entirely on the Jellyfin servers you connect to and the lists you add, which are under your own control.

## 7. Changes to this policy

If this policy changes, the updated version will be posted at this same address with a new effective date. Material changes will also be noted in the App Store release notes.

## Contact

Questions about this policy or the app? Reach out at [support@anilozturk.com.tr](mailto:support@anilozturk.com.tr) or open an issue on [GitHub](https://github.com/baykatre/jellygo).
