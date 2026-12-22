# privacy policy

Last updated: December 22, 2026

## Overview

linkstr is a private link-sharing app built on Nostr. Your active account keys are stored in the device keychain. You can also export them in a backup file, and iCloud Keychain may sync them according to your settings. Encrypted session content moves through the Nostr relays you choose. A developer-operated push service handles routing data for notifications.

linkstr does not run ads, analytics, or behavioral tracking.

## What linkstr stores

### On your device

linkstr stores app data locally for the signed-in account, including:

- Account keys in the device keychain. When you use the secret-key copy button, the clipboard item stays on this device and expires after 60 seconds.
- The last APNs token is kept locally to request removal on logout, including before Apple returns a fresh token.
- Contacts, including private aliases you save locally and cached public Nostr profile names.
- Public follows and unfollows found on configured relays, stored separately for each account. Records include follower public keys, event timestamps, and event IDs so older results cannot undo newer changes.
- Encrypted private-preference backup records, including pending uploads.
- Sessions, member snapshots, and membership intervals.
- Session deletion tombstones, posts, reactions, delete watermarks, read state, and archive state.
- Media cache references, downloaded videos, and generated previews.
- Local per-account encryption keys used to protect sensitive stored fields at rest.
- Existing encrypted local data requires its original per-account encryption key. If that key is unavailable after an iOS system restore, linkstr preserves the encrypted data instead of generating a replacement key. The `nsec` alone cannot decrypt these local fields.

Sensitive local fields are encrypted at rest with per-account local keys. Public Nostr profile names and follow relationships, operational identifiers, and timestamps may remain plaintext locally.

Downloaded videos and generated previews are device-local. Video cache is treated as disposable cache and may be trimmed automatically with least-recently-used eviction once local video cache reaches about 1 GB. Media saved from the post viewer, shared-link screen, or share sheet goes to Photos or a Files location you choose.

### In backup files you save

The Settings backup action exports the active account's secret key, saved app content, contacts, read/archive choices, and playback/relay settings. It excludes downloaded videos, thumbnails, and previews. The file is not encrypted or password-protected by linkstr. Anyone who obtains it can read the saved content and use the account.

Files lets you save to iCloud Drive, local storage, or another enabled provider. Your chosen provider's privacy and retention policies apply. linkstr does not send these files to the developer or automatically upload them to Nostr relays. Restoring a file validates it, asks for confirmation, then encrypts imported content for local storage on the destination device.

### In temporary runtime memory

During relay sync, linkstr may temporarily stage out-of-order session, post, delete, or reaction events in memory until the missing session snapshot or root post arrives. If reconnect happens while required history is still missing, linkstr may ask the same relays for history again so those staged events can be retried.

Those in-memory buffers are not sent to the push service. They are cleared when app runtime state resets.

### On Nostr relays

When you use linkstr, encrypted session payloads are transmitted through the Nostr relays you configure. Depending on what you do in the app, relays may receive:

- Encrypted session payloads for session creation, membership updates, posts, note edits, reactions, and delete notices.
- Your public profile information when you publish or change your Nostr profile name.
- Your public Nostr follow list when you add or remove contacts, including through **added you** or a session's members view.
- Requests for public follow lists that reference your key and for those authors' latest lists while **added you** is open. The relays you use can see these requests.
- Private contact aliases and session archive choices in NIP-78 app-data events, encrypted to your own account with NIP-44. Their contents and contact/session identifiers are not public; your public key, app namespace, and event timestamps are visible. Anyone who obtains your secret key can decrypt these backups. Pending changes retry when you reconnect, and restoring depends on relay retention and availability.
- Standard relay connection metadata that any relay operator can observe, such as connection timing and network-level information.

Nostr relays are third-party services. linkstr does not control their retention policies, logs, or privacy practices.

### In the push service

Allowing notifications lets linkstr register this device for alerts. Sending a post or adding a reaction can also trigger notifications for other members. Archive choices apply across devices. The service processes these requests even when alerts are off on the sending device.

- APNs device tokens.
- Associations between your Nostr pubkey and those device tokens.
- Session IDs with explicit archive or unarchive choices, including clearing the filter for deleted sessions. The service retains only archived IDs for this purpose, and only while the account has a registered device.
- Push requests carry the notification type, event and conversation IDs, recipient pubkeys, and reaction emoji when applicable. Reaction notifications may also include the reacted-to post ID so a tap can scroll to that post in the session list. These routing fields are not encrypted session content.

The push service is used for notification routing, not message transport. Encrypted session content still travels through Nostr relays, not through the push service. Pending delivery jobs store the routing fields listed above until delivery, cancellation, or their 15-minute expiry. Push-dedupe records older than 30 days are removed when the service starts or handles a push request. Authentication nonces are retained for ten minutes to prevent replay across the full signed-request window.

The push service does not store decrypted posts or notes. Reaction banners can include the emoji. Historical relay restore does not replay old push notifications.

## What linkstr does not do

linkstr does not:

- Run ads or third-party analytics.
- Sell your data.
- Store your decrypted session payloads in the push service.
- Queue failed outbound posts or reactions in a durable offline outbox.

## Permissions

### Camera

- Purpose: scan QR codes when adding contacts.
- Used only when you explicitly choose to scan.
- Camera images are not uploaded by linkstr as part of QR scanning.

### Photos library (add only)

- Purpose: export videos to Photos.
- Used only when you choose **save to photos**.
- Content is saved locally to your library; linkstr does not upload it as part of that action.

### Notifications

- Purpose: deliver iOS alerts for new posts and active reactions.
- Used only after you grant notification permission.
- Requires APNs device token registration with Apple and the linkstr push service.

Archived sessions do not notify.

### Network access

- Purpose: connect to relays, talk to the push service, and save shared media.
- Required for relay-backed syncing and remote media playback.
- Network requests may reach relays you configure, the linkstr push service, Apple Push Notification service, and third-party content providers whose links you open or preview.

## Account keys and iCloud

Your active account keys are stored in the device keychain with iOS-managed protection. If you enable iCloud Keychain, Apple may sync that keychain data across your devices according to your iCloud settings and Apple's policies.

If an iOS system backup restores encrypted local app data without the matching local key material, some encrypted fields may be unreadable until the correct keys are available again.

## Third-party content and providers

When you share or open links from third-party platforms such as TikTok, Instagram, Facebook, YouTube, X, Telegram, or Rumble, those providers may receive standard network metadata such as your IP address, user agent, and request timing. Their own terms and privacy policies apply.

Embedded players can store website data, including cookies, between app launches. Hidden web views used to find videos have their own temporary storage. Both visible and hidden TikTok players receive linkstr’s public project URL as the referrer. For native video streams, linkstr omits query parameters and fragments from the referrer and sends the post path only to the same origin.

Downloaded media from those providers is stored locally on your device only, unless you save it to Photos or a Files location.

## Data retention

- Local app data remains on your device until you delete it, log out and clear local data, or remove the app.
- Exported backup files remain wherever you saved them until you delete them there. Logging out or deleting the account does not delete those files.
- Media cache may also be removed automatically by cache eviction or iOS storage pressure.
- Relay-side data retention depends on each relay operator.
- Logout stops registration on the device and attempts to unregister the token from the service. This request may fail offline. The service removes registrations on successful unregistration, account reassignment or permanent APNs rejection. It also checks daily for registrations that have gone 90 days without renewal. Removing a token cancels its pending deliveries; archiving a session cancels its pending deliveries for that account. Pending delivery jobs expire after 15 minutes. Archived conversation IDs are removed with the last registered token for a pubkey. Push-dedupe records older than 30 days are removed at the next service startup or push request.
- When you delete your account, linkstr publishes an empty public follow list before sending a Nostr vanish request to enabled relays. Even if the request fails, relays may retain the empty list. Your secret key (`nsec`) remains valid.

## Your choices

You can:

- Control which relays you use.
- Disable notifications in iOS settings.
- Disable iCloud Keychain in Apple settings.
- Log out while keeping local data.
- Log out and clear local data for the signed-in account. Temporary recovery mode allows ordinary logout. Clearing account data and deleting an account require access to persistent storage. Changes made in temporary mode can still be sent to relays.
- Delete your account in-app.
- Export your `nsec` and use it in other Nostr apps.
- Save or restore a linkstr backup through Files.

## Children's privacy

linkstr is not directed to children under 13, and the app is not intended to knowingly collect personal information from children.

## International use

linkstr is designed to work globally. Notification routing data may be transmitted to infrastructure controlled by the developer and to Apple services as part of notification delivery.

## Contact

- GitHub: https://github.com/therealparmesh/linkstr
- Email: parmesh@hey.com

## Changes

This policy may be updated as the app changes. The `Last updated` date above will change when the policy is revised.

---

By using linkstr, you acknowledge that you have read and understood this privacy policy.
