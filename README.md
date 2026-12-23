# linkstr

_Last updated: December 23, 2026_

linkstr is an iOS app for private link sharing on [Nostr](https://nostr.com). You create private sessions, share links with people you trust, react with emojis, and play supported video directly inside the app when a provider allows it.

This repo contains the iOS app and the small Go push service used for APNs routing.

## Documentation map

| Document                                               | Description                                      |
| ------------------------------------------------------ | ------------------------------------------------ |
| [docs/SUPPORT.md](docs/SUPPORT.md)                     | Product support and user-facing behavior         |
| [docs/PRIVACY.md](docs/PRIVACY.md)                     | Privacy details                                  |
| [docs/CONTACTS.md](docs/CONTACTS.md)                   | Contact synchronization and discovery            |
| [docs/APP_STORE_CONNECT.md](docs/APP_STORE_CONNECT.md) | App Store Connect copy                           |
| [push-service/README.md](push-service/README.md)       | Push-service setup, operations, and request auth |

---

## How linkstr syncs

linkstr is built around private sessions, not one-off direct messages. A session has a creator, a name, a current member list, and a feed of link posts. Reactions, note edits, and deletes refer to the original post.

**Membership is snapshot-based.** When the session creator adds or removes people, linkstr publishes the full member list as it exists at that moment — not a delta. The latest valid snapshot is the source of truth for who can see future posts and reactions. Adding someone later does not retroactively share older posts with them. Removing someone stops future delivery but cannot claw back content they already received while they were a valid member.

**Ordering is not guaranteed.** Relays do not guarantee delivery order. A post can arrive before the session snapshot that makes it valid, and a reaction can arrive before its root post. linkstr handles this by staging valid-but-early events in memory, retrying them when the missing dependency shows up, and letting late relay connections widen historical backfill coverage when more history is still needed.

**Deletes are strict.** A delete notice does not become authoritative until linkstr can match it to the original root post and verify that the delete sender is the same account that authored that root. This prevents bad delete notices from silently wiping out posts or reactions just because they arrived first.

**Deduplication is automatic.** Duplicate relay delivery is normal, especially across reconnects and backfill. linkstr deduplicates by event ID, and when the same root arrives through multiple gift-wrap transport events it merges those wrapper IDs into the same stored post instead of creating duplicates. This keeps the UI clean while preserving the transport IDs needed for relay-side delete requests later.

**No offline outbox exists.** If a send cannot get relay acceptance, the app leaves the composer open and shows an error instead of pretending the post was sent.

---

## Product behavior reference

### Product model

- The app is session-first, not DM-first.
- A **session** is a private container with a name, a member set, and a feed of root posts.
- A **post** is a link item inside a session with a required URL, an optional note, optional metadata hydration (title and thumbnail), and emoji reactions.
- Text replies are not part of the current product.
- App data is transported as private Nostr gift-wrap DMs using app payload kind `44001`.

### Startup and boot

- On launch, the app enters a blocking boot flow with visible status text that progresses through:
  - `loading account…`
  - `connecting relays…`
  - `starting session…`
- Boot loads identity from the keychain and registers for remote notifications when allowed.
- Boot briefly retries identity load before finishing startup, to tolerate transient keychain or protected-data unavailability at launch. If keychain access fails rather than reporting no saved account, the app shows a recovery screen with retry instead of onboarding.
- Creating a new account re-checks keychain first so a late-arriving synced identity is recovered rather than overwritten.
- Boot uses the shipped default relay set when no relay configuration is persisted.
- Boot starts the relay runtime once identity is available.
- Foreground re-entry and protected-data availability events retry identity load when no account is currently active in memory.
- Pending forms keep error handling scoped to their account and relay connection. Obsolete or cancelled completions cannot consume current errors, and an old account’s form does not suppress the new account’s error toasts.
- If persistent local storage cannot be opened, the app shows a recovery screen instead of crashing. Recovery allows retrying startup or continuing in a temporary in-memory mode for that launch only. Relay actions can still reach others. Ordinary logout remains available, but clearing account data and deleting the account require persistent storage.
- If no identity exists, onboarding is shown. If identity exists, the main app shell is shown.

**Visual design:**

- The app and iOS share extension use the Tokyo Night color scheme and shared header and action styles.
- The main tabs are **sessions**, **contacts**, and **you**. Open **settings** from the **you** tab.
- Session lists use member initials, link thumbnails, readable previews, and separate unread counts. The watch view gives each post a screen and keeps playback and sharing controls within reach.
- Interface labels use lowercase. Session names, contact names, and shared text keep their original capitalization.

### Identity and account lifecycle

- Users can create a new account, import an existing secret key (`nsec`), or restore a linkstr backup file.
- Onboarding highlights account creation until you enter a key.
- New account creation pauses on a backup step that displays the generated `nsec` alongside guidance on protecting it. Leaving the active screen masks the key. Copies expire after one minute.
- New account creation can optionally set a profile name visible to others before leaving onboarding.
- The active identity is keychain-backed.
- The You tab exposes a profile card, QR code, current public key (`npub`), and editing for the account's published Nostr profile name.
- Open **settings** from the **you** tab to manage playback, relays, storage, backup, and identity.
- Settings storage controls can clear downloaded videos separately from saved link metadata and thumbnails.
- The `nsec` is hidden by default and only revealed on explicit action. The revealed value is cleared again when the settings identity view disappears or the app moves to the inactive or background state.

**Account removal:**

| Action                       | Clears identity | Clears local data | Publishes to relays |
| ---------------------------- | :-------------: | :---------------: | :-----------------: |
| Log out (keep local data)    |        ✓        |         —         |          —          |
| Log out and clear local data |        ✓        |         ✓         |          —          |
| Delete account               |        ✓        |         ✓         |          ✓          |

- "Log out and clear local data" and "Delete account" both remove account-scoped local data: contacts, incoming follows, sessions, session members, membership intervals, posts, session deletion tombstones, reactions, cached media references, and device-local encryption key copies for that owner scope. Permanent account deletion also removes iCloud-synced local encryption keys, whereas logging out and clearing local data preserves synced keys for other devices on the same Apple ID.
- **delete account** opens a scrollable confirmation sheet. **continue** shows the final warning before the destructive action. linkstr first publishes an empty public follow list (`kind:3`), then a Nostr request-to-vanish (`kind:62`). If the second step fails, linkstr keeps the account signed in and warns that a relay already accepted the empty list.
- "Delete account" does not invalidate the `nsec`; the key remains usable for sign-in later.
- Account deletion requires persistent local storage and a writable relay. Local cleanup starts only after relay acceptance of both events.

### Sessions

- The session list is the top-level surface.
- Sessions are local, account-scoped entities with a session ID, name, creator pubkey, updated timestamp, and archive flag.
- Tap the plus in the sessions toolbar to create a session, or **new session** in the empty list.
- Search covers session names and recent post text. A session row shows the sender's note or linked title when available, plus the source, timestamp, and unread count.
- Group rows show up to three member initials. A session with one other member shows their initials, and a solo session shows a bookmark.
- Opening a session shows the post list. Tap a row to view that post, or use **open post viewer** to start at the newest unread post from another member, or the newest post when none are unread. Swipe in the viewer to move between posts. If the final post disappears, the viewer returns to the empty list. Later arrivals stay in the list until you open them.
- Open **manage session** or **view members** in the post list. Notifications open the post list without playing a post.

**Session creation:**

- Uses grouped sections for session details and member selection.
- Exposes a top-right create icon while the sheet is open; the icon stays disabled (with disabled styling) until the name is non-empty.
- The bottom footer is used only for status and validation messaging — it does not duplicate the action button.
- The keyboard return key advances from the session name into member search, or submits immediately when no contacts exist. You can add a contact from the member list. The form locks while creation is in progress.
- A non-empty name is required. Member selection is optional — sessions can be solo (creator only).
- Creating a session from the sessions tab opens it. Creating one from a share draft selects it as the destination.

**Membership snapshots:**

- Transport always includes the creator in the effective member set.
- The active member set becomes exactly the snapshot. Missing previous members become inactive.
- Newly added members are eligible only for content sent while they are active.
- Removed members stop receiving future content but may retain anything they already received.
- Update fanout targets both prior-active and next-active members so removed members receive the removal snapshot.
- Outbound snapshots include the session name so newly added members can materialize the session from the snapshot alone and existing members can apply renames.
- Snapshot application is monotonic by `created_at`; older snapshots are ignored. Equal-timestamp conflicts resolve by lexicographic event-ID tiebreak.
- Membership history records each applied snapshot's time and event ID, including updates that change no members, so backups can be combined in any order.
- Locally created sessions and membership changes store the exact timestamp published to relays. Sequential membership edits use increasing timestamps. A local save does not overwrite a newer snapshot received while its publication was pending; its own relay echo is accepted as success.

**Archive:**

- Save or discard pending session edits before archiving. Archiving moves the session out of the active list and suppresses push notifications once synced.
- The session list shows active sessions by default. When archived sessions exist, an archive button appears beside **new session**.
- Tapping the archive icon switches between active and archived list mode; the filled icon state indicates archive mode.
- Switching away from the sessions tab resets the list mode back to active. Archive is non-destructive.

**Delete:**

- The session creator can delete a session from the manage session sheet.
- Delete uses a scrollable confirmation sheet with a persistent close control and dismisses back to the session list when the session disappears.
- Delete removes the session from both active and archived views on this device and prevents later relay backfill from recreating it.
- Delete sends an encrypted `session_delete` notice to known members. Both session and post deletions use the members and relay copy IDs known after reconnecting.
- When relay-visible wrapper IDs are available, linkstr also makes a best-effort relay-side delete request. Missing relay-side deletion does not roll back the local delete.

### Session members UX

- Session member management is available inside a session.
- The members sheet identifies the creator and shows pending additions and removals. If another device updates the session, untouched fields refresh and unsaved changes require review. The app checks the original membership revision, name and active members again before publishing.
- The session’s post list uses chat-like link cards with grouped consecutive posts and membership timeline markers.
- The creator can invite contacts and remove active members. **choose from contacts** appears only when someone is available to add.
- Long-press a current member to copy their public key (`npub`).
- Only the session creator can rename, delete, or change session membership. Non-creator membership and delete mutations are ignored on ingest.
- The post list inserts centered joined and left markers for membership changes observed after the first local membership snapshot.
- If the signed-in user is removed, the session stays visible as local history but becomes read-only for new posts and reactions.
- Member identity resolves as: local alias → remote Nostr profile name → shortened `npub`. Avatars use name initials, or a person icon when no name or alias is available. Full public keys remain available for copying and sharing.
- Outbound membership snapshots always include the local sender key.
- Outbound membership snapshots always include the current session name so other members can apply renames.
- Inbound membership snapshots from the session creator update the local session name when the snapshot carries a newer name.

### Posts (root links)

- In a session, tap the square-and-pencil **share a link** button to open a draft.

**Composer:**

- The picker previews up to three names per session. The selected destination shows all recipients, or **only you**. In-session drafts keep that destination fixed.
- **share to session** appears below the fields. During editing, the compact bar shows the destination, validation feedback, a keyboard dismissal button and the paper plane to send.
- Return advances from the required link to the optional note. Both composers and the note editor keep the focused field visible as the viewport changes. Notes scroll within a compact field in landscape.
- The link field supports paste and clear helpers rendered directly below the field in a compact control row. Paste replaces the entire field value.
- Links without a scheme are normalized to `https://`. Shared `linkstr://open?url=…` links are unwrapped to the original web URL. Posts store only valid `http` or `https` URLs; bare email addresses, URLs with credentials and other schemes are rejected.
- A compact draft preview shows the source immediately, plus a title and thumbnail when available. Media hints describe the expected player. Playback and saving depend on what the provider makes available. The hint stays visible while editing and does not depend on loading the preview.
- Note text is trimmed and persisted only when non-empty.

**Watching posts:**

- Full-page navigation uses one shared leading-edge back gesture, including the post viewer. Its narrow edge touch area is separate from page controls so swiping back cannot also press a post row. The viewer returns to the session’s post list. Other pages return to the previous screen. Sheets retain their normal dismissal behavior.
- The post overlay shows the author and timestamp above the caption. Session information remains in the post list. Collapsed details show the saved note first, otherwise the description or title; expanded details keep the note and full post text above the emoji row, followed by the participant breakdown. The chevron stays beside the author as the panel expands and collapses. The expanded panel has a darker tint for reading longer descriptions. With Reduce Transparency enabled, the viewer uses solid backgrounds behind the header and controls.

- In the viewer, swipe up for older posts or down for newer posts. **back to posts** or a right swipe from the left edge returns to the post list at the scroll position you left.
- Native video is centered in the viewer and preserves the full frame without cropping. Official video players fit between the post header and the post controls while keeping their aspect ratio. HTTPS links to MP4, MOV, or M4V files can play directly. Regular link cards center between the toolbar and post controls, with or without a thumbnail. They show the source and any available title or post text. Use **open in browser** to visit the original.
- Tap the caption row to show the description, note, original URL, and post actions. Tap the author row or chevron again to close details. Swipe on the viewer background to page between posts. Scrollable link cards and embedded posts keep their own scrolling; provider players also retain their controls. The controls overlay does not resize or reload the player. For ordinary links, expanding details moves the title or post text into the panel and leaves the source and browser action in the preview. When space is too short for the preview card, the details retain its text and the toolbar provides the browser action; collapsing details restores the card.
- Tap an emoji to add or remove your reaction, or tap the smiley with a plus for the emoji picker. Existing reactions appear first, followed by unused ❤️ and 👀 suggestions. When space runs out, swipe through the used emoji. The caption prioritizes the saved note, then the extracted description or saved title when available. When the main card already shows the post text, the caption row shows the note if there is one.
- In the top-right toolbar, choose **refresh post** to refresh the preview and retry playback from local extraction. When available, **save video** appears to the left of refresh. **Share link** sits beside the rightmost **view options** menu. On your own posts, expanding details exposes **more post actions** with **add a note** or **edit note** and **delete post**. You can also long-press your own note in the viewer, or long-press your own post in the timeline, to edit its note. Clear the note and choose **remove note** to keep the post without its note.
- Deleting a post opens a confirmation sheet with a scrollable warning and a persistent close control, including at large text sizes.
- Note edits sync after relay acceptance to active members who were eligible for the original post. They keep the original link, timestamp, read state, and reactions. If the note changes while a save waits for a relay, linkstr stops the stale edit before publication. Older versions of linkstr still show the original note.

**Send behavior:**

- The composer remains on-screen while waiting to send.
- Send waits for a usable relay path with a default timeout of 12 seconds.
- On success, the post persists locally and the composer dismisses. On failure or timeout, the composer stays open and the error is shown.
- Posting is blocked when the sender is not an active member of the target session.
- Each send uses the recipients shown when you tap share. Before sending, linkstr excludes removed members and stops if you lost access. If anyone joined or replaced a recipient, the draft stays open for review. Tap **share to session** again to send to the updated list.
- Saved posts use the timestamp sent to recipients. A late send confirmation preserves an existing relay echo and its newer note, preview, archive state, and transport IDs. It cannot restore a deleted post or session or enqueue a notification for that deleted item.

**Identity, deduplication, and deletion:**

- Root post identity is the Nostr event ID. Inbound root payloads with a non-empty `root_id` that does not match the event ID are ignored.
- Outgoing root posts persist the relay-visible gift-wrap event IDs that carried the payload.
- Session post lists show sender headers above post cards and collapse repeated headers for consecutive posts from the same sender.
- Delete your own post from the watch view's expanded-details **more post actions** menu or by long-pressing its row in the timeline (which also offers **add a note** or **edit note** while you are an active member).
- Delete publishes a Nostr deletion request (`kind:5`) against the stored gift-wrap event IDs when available, and also sends a linkstr delete notice to known members so encrypted session feeds converge on the removal.
- Older locally stored root posts without recorded gift-wrap IDs skip relay-side `kind:5` publication and still use the linkstr delete notice plus local tombstoning.
- Validated post deletes persist a local deletion watermark so historical backfill cannot resurrect a previously deleted root post.

### Reactions

- Reactions are emoji-only toggles tied to a post.
- Reaction send is blocked when the sender is not an active member of the target session.
- ❤️ and 👀 remain quick suggestions after existing reactions. A suggestion disappears when that emoji already has a reaction count, avoiding duplicates. The smiley with a plus opens the full emoji picker. In landscape, focusing search places the search field and close button on one row to leave room for results above the keyboard.
- Session post lists show compact read-only reaction summaries with no interactive controls; single reactions show emoji-only, and higher counts appear beside the emoji. Read-only count badges cap visually at `10+`.
- The watch view shows actual reactions with exact counts before the quick suggestions. The picker sits beside the chips until the row fills, then stays at the right edge while used emoji scroll horizontally. Tap a reaction to add or remove your own while you’re an active member.
- Touch and hold an emoji with a count to see just the people who used it. For a long list, slide up and hold still to keep scrolling. Slide back down to slow, pause, or reverse. Lift your finger to dismiss the list without changing your reaction. This works in the viewer, including in read-only sessions, and at the top of the emoji picker. Expand the caption in the viewer to see everyone’s reactions.
- Tap any selected reaction again to remove it. You can also open the picker and tap your selected reaction in its top row. Selecting an emoji in the grid also toggles your reaction.

**State and ordering:**

- Reaction state is keyed by session ID, post/root ID, emoji, and sender pubkey.
- Transport carries reaction active/inactive state.
- Rapid taps on the same reaction are sent in order, using the last accepted state. Other posts and emoji can proceed independently. Account changes cancel queued reactions. If another device removes a reaction before the original send completes, the older confirmation won’t trigger a push notification.
- Local reaction changes use strictly increasing publication timestamps and store the same timestamp that recipients receive, so rapid toggles retain their order across devices.
- Reactions received before their root post are staged in memory and retried once the root arrives.
- Reactions targeting a root already tombstoned by a validated delete watermark are discarded.
- A validated root delete also clears any staged reactions still waiting on that root. Mismatched or unvalidated delete notices do not clear staged reactions.
- Equal-timestamp reaction conflicts resolve by lexicographic event-ID tiebreak.
- Reactions tied to a deleted post are removed with that post.

### Read/unread semantics

- When a session has unread incoming posts, **mark all as read** appears beside the post count. It marks only the currently saved incoming posts in that session, in one local save. Later arrivals remain unread, even with older timestamps; relay replay preserves existing reads. It clears matching delivered notifications through the action time and sends no read receipts.

- Session rows show unread indicators when any inbound root post in that session is unread.
- Post cards inside a session show unread indicators when that root post is unread inbound.
- Initial relay history restore into an empty local store treats replayed inbound posts as already read. It ends when at least one relay finishes its history and every other relay has finished, failed, or disconnected. After a file restore, missing posts fetched from relays stay unread, even if the file contained no posts.
- Opening an unread inbound post marks it as read.
- Reactions do not affect unread counters.

### Relay settings and runtime

- Expand **relays** in Settings to manage connections. The summary distinguishes writable, read-only and disconnected states. Connection alerts open this section expanded.
- Add a relay URL (`ws://` or `wss://` with a host and no username or password), toggle a relay or remove it from its row menu. Restoring the default list requires confirmation.
- Relay rows show a live status dot and label for connecting, reconnecting after an error, connected, read-only, failed, disconnected, or disabled states. Expand **technical details** to read a failure. The latest failure stays visible through reconnect attempts and clears when the relay connects successfully.
- Offline relay toast signaling is suppressed during initial connection and only shown after a previously healthy relay drops in the same foreground lifecycle.
- In-app notifications appear below the active page or sheet header. Success messages clear automatically.
- Tapping a relay connection alert opens relay settings; tapping any other toast dismisses it.

### Relay send gating

- Relay runtime starts when identity exists and the app is active.
- Entering the background stops relay connections. Brief inactive states, such as opening Control Center, keep the current runtime.
- When relay runtime stops or restarts, enabled relays are reset to a `disconnected` baseline so the next start does not inherit stale UI state.
- Foreground re-entry reconnects once and keeps bounded message deduplication for the same account. History is still requested in full so delayed gift wraps remain recoverable; changing accounts clears the cache.
- Send gating blocks immediately when there are no enabled relays or only read-only relays are available; otherwise it waits for a connection until timeout.
- No offline outbox exists. Failed sends are not queued for automatic retry.
- Contact edits, posts, reactions, session changes, and deletions recheck the account and relay service after asynchronous work. Replacing the service stops pending account deletion before any further publication or local cleanup. Requests already sent to relays cannot be recalled.

### Relay delivery and ingest

Relay events and end-of-history responses are consumed in order. Signature verification and gift-wrap decryption run off the main actor; validated events are persisted on the main actor before completion is reported. Stopping the runtime cancels queued delivery. Send acknowledgments and authentication responses bypass history processing so catch-up does not delay them.

linkstr sends JSON payloads as unsigned kind `44001` rumors, encrypted with NIP-44 and wrapped using [NIP-59](https://github.com/nostr-protocol/nips/blob/master/59.md). The sender signs the inner seal; each recipient's outer gift wrap uses an independent random key. Sending also includes a copy for the sender.

Publication waits for relay `OK` acceptance with a timeout. A send succeeds only when at least one relay accepts each published gift wrap.

**Accepted payload kinds:**

- `session_create`
- `session_members`
- `session_delete`
- `root`
- `root_delete`
- `reaction`
- `note_edit`

**Ingest rules:**

- Verify incoming event IDs and signatures before dispatch.
- For gift wraps, verify the kind-13 seal's ID and signature and require empty seal tags. The rumor must be unsigned, its ID must match its calculated hash, and its author must match the seal's signer. This author check prevents impersonation, as described in [NIP-17](https://github.com/nostr-protocol/nips/blob/master/17.md#encrypting).
- Validate the app payload before recording deduplication IDs. Authentication applies to both live delivery and history restore.
- Duplicate gift-wraps for the same root merge transport IDs into the existing stored post instead of creating duplicates.
- `session_create` requires both sender and receiver in the member set. For an existing session it is accepted only from the stored creator.
- `session_members` is accepted only from the stored creator. It can bootstrap a missing session when the snapshot includes sender, receiver, and a non-empty session name.
- Root posts, reactions, and note edits are applied only when sender and receiver are active at the event timestamp. Out-of-order events wait in memory for missing dependencies. Deleting a session clears its queued posts and updates while preserving events for other sessions.
- `root_delete` requires the original post's sender; `session_delete` requires the session creator.
- Each connected relay has its own history cursor for gift wraps and private preferences. A reconnect restarts that relay's history without restarting healthy relays. Outgoing messages return through their self-addressed gift wrap; no account-author gift-wrap subscription is needed.
- History counts distinct valid events, includes each page's oldest timestamp, and probes older ranges even after a short response. Saturated timestamp boundaries increase the request limit up to 4,000. A closed, disconnected, timed-out, or invalid response leaves history incomplete; it does not advance the cursor. A relay that closes history until the account authenticates restarts it after authentication. Relay retention and response limits can still prevent full recovery.
- Events, completion responses, and history deadlines share an ordered queue. Publication acknowledgments and authentication can proceed while history decrypts. Initial live-subscription replay is treated as history until its completion response.
- Live relay subscriptions use `since` filters that account for the gift-wrap timestamp obfuscation window so recently published events are not filtered out.

Stored decrypted history does not retain the original signed seals, so it cannot be authenticated again locally. Upgrades preserve that history. Valid messages from earlier app versions use the same format and keys.

### Notifications

- Notifications are APNs remote notifications backed by a linkstr-operated push service.
- The service saves pending deliveries in SQLite and retries temporary APNs failures for up to 15 minutes, including after a service restart. Removing a device token or archiving a session cancels matching pending deliveries.
- Current notification types: inbound root posts and inbound active emoji reactions.
- Solo posts and reactions sync through relays without a notification request. Posts and active reactions with other recipients send routing data to the push service even when alerts are disabled on the sender’s device.
- Archived conversations do not notify.
- Reaction deactivations, self-echoed events, and historical relay restore/backfill do not trigger notifications.
- Foreground presentation remains enabled (banner, list, sound).
- New-post and reaction notifications open the session's posts list, without opening a post or starting video playback. Reaction notifications with a target post ID scroll to that post once it is available; older alerts without that ID simply open the list. Manual scrolling cancels a pending jump to a post that has not arrived yet.
- Opening a notification dismisses incoming-link screens and cancels any link waiting for the native share sheet to close, so an older handoff cannot cover the requested session.
- Notification taps replace the current navigation stack and dismiss its sheets, including when the same session or post is already open. Cold-launch taps are retained through app startup; the latest tap wins.
- Opening a post clears its delivered new-post and reaction alerts from Notification Center. Unrelated alerts and older reactions without a target post ID are left alone. Opening only the app or session list does not mark posts as read or clear their alerts.
- Post details observe account- and post-scoped data so posts and reactions arriving after navigation appear without reopening the screen. Missing or deleted destinations show the existing unavailable state.
- Reaction alerts can include the emoji. Alerts exclude post text and notes. Session content is fetched and decrypted on the device.
- Logout stops local delivery and attempts to unregister the last token with the service. If the device is offline, server cleanup is best effort. Registrations expire after 90 days without renewal. Existing registrations get a full grace period on upgrade.

### Media and link behavior

URL classification drives playback mode: extraction, embed, or link fallback. Mobile host variants (e.g. `m.facebook.com`) are canonicalized automatically.

#### Playback modes

**Extraction** resolves direct video media for native playback and local caching:

- The session viewer has play, pause, and seek controls. The speaker button mutes the current player. The bottom-right button toggles **fit entire video** and **fill screen**. Choose **full screen** from the toolbar’s **view options** menu to open the system player. Shared links opened outside a session use inline system video controls. Tap the video in the fullscreen player to reveal its native controls, including close.
- Native video discovery allows 30 seconds to start extraction attempts. A request or web view probe already underway can finish after that window. The budget does not limit streaming or downloads.
- Extracted media can be saved to Photos or Files.
- Works offline once cached.
- Video cache auto-trims at approximately 1 GB with least-recently-used eviction.
- HLS downloads stay at their system-provided location and are saved only after successful completion. Cancellation removes partial packages. Cached HLS video uses the same native player and playback controls as other local videos. Automatic HLS caching uses discretionary downloads so scrolling does not show system download activities; iOS may defer caching based on network and battery conditions while streaming playback continues. Explicit saves use immediate downloads.

**Embed** loads the provider's web player in an inline web view:

- Requires network connectivity.
- Subject to provider playback restrictions. The player stays on its provider’s site and can load third-party frames.
- Fullscreen depends on provider iframe support.
- In the watch view, the full player frame fits above the collapsed description and reactions. Expanded details temporarily cover the lower part of the player. Provider controls and captions remain inside the embed. Tapping a web link in an embed opens its destination using the system URL handler.

#### Provider support

**Direct video links** over HTTPS whose path ends in `.mp4`, `.mov`, or `.m4v` open in the native player. Saving is available once the video is cached.

**Extraction-preferred** (local playback attempted first, embed fallback available):

- TikTok videos
- Instagram Reels and video posts (`/p/`, `/tv/`)
- Facebook Reels and video posts
- Public Telegram posts with a single video, such as [funnyvideos/931](https://t.me/funnyvideos/931)
- Twitter/X statuses — only when provider metadata confirms video media is present

Telegram accepts public message links on `t.me` and `telegram.me`, including `/s/channel/message`. Linkstr checks the widget’s message ID and uses a single unambiguous video source. Albums, text and photos use the official widget when available. Private, invitation and comment links remain ordinary links. Refreshing requests a fresh source. The original URL stays available.

**Embed-only** (web player only, no extraction):

- YouTube videos, Shorts and embedded playlists. Shorts use a portrait player.
- Rumble
- TikTok Photo Mode posts
- Confirmed Instagram photo posts and photo-only carousels
- Twitter/X non-video statuses — only when the official tweet embed is available

Instagram audio pages, Facebook video collections and other non-video pages open as regular links.

#### Playback behavior

- For extraction-preferred providers, local playback is attempted first with controls to use the embed or open the post in a browser while it prepares.
- Instagram discovery checks the requested post before using page metadata. If a page supplies only unusable streams, discovery tries the next source. The fallback skips videos identified as belonging only to other posts. Instagram can still require sign-in or restrict playback in its web view.
- Confirmed photo-only Instagram posts skip slow local video probing and use Instagram's swipeable mobile web view.
- Provider embeds decide which post audio is available; linkstr does not separately extract audio-only media.
- If a remote playback stream fails after its download completes, playback tries the downloaded copy. Without a completed copy, it tries the next available stream before falling back to embed mode. A downloaded file that fails playback is discarded even if other posts reference it, so retry can download a fresh copy.
- If extraction fails, embed mode remains available with **try extracted video** and browser access.
- Use **open in browser** to open the provider's page.
- Switching playback modes, refreshing or changing the source, and leaving the screen cancel superseded playback preparation and caching work.
- Post loading uses the same indicator for preview resolution, extraction, native player setup, and official embeds. The viewer header, caption, and reaction actions stay available. URL-based official players retain their own controls while connecting.
- In the watch view, the rightmost ellipsis opens **view options** for **open in browser**, switching players, and **full screen**, as available. **fit entire video** shows the full local video above the collapsed post and playback controls; **fill screen** restores the immersive view without cropping. The top-right toolbar contains **save video** when available, followed by **refresh post** and **share link** for shareable posts. Inside the expanded details panel, **more post actions** contains author-only note editing and deletion.
- On iPhone, the app uses portrait, with upside-down portrait where the device supports it. iPad also supports landscape. In landscape, long descriptions, notes, and participant lists scroll below the pinned details toggle. Tap the chevron to collapse the panel. Expanded details temporarily cover the video, including in **fit entire video** mode.
- While an embed loads, you can open the original link in your browser. Use the toolbar refresh button to restart playback. Embed-only posts reopen their official player. A switch to extracted playback appears when the post supports it.
- In compact layouts, portrait embeds scale to fit after the provider lays out its controls, keeping the full player visible.
- TikTok uses its [Embed Player](https://developers.tiktok.com/docs/en/embed-player) with a portrait viewport and provider controls. Local extraction remains first. Both the visible player and the hidden web view used for TikTok video discovery send linkstr’s public project URL as the player referrer. Player errors 1001, 2001, and 3001 are logged without removing TikTok’s document. Autoplay rejection leaves tap-to-play available. An empty HTTP 429 response shows the recovery card.
- Facebook video embeds preserve the SDK player’s aspect ratio when resized. The watch view fits the full managed document into the available height; this can make portrait videos small in landscape. If the oEmbed request or SDK has not produced a player after five seconds, the document shows recovery guidance. A late player replaces that guidance without requiring a reload. Facebook Reels retain their existing URL-based player path.
- Playback diagnostics use Apple's unified log with subsystem `com.parmscript.linkstr` and category `playback`. They record cache use, extraction results, candidate failures, mode changes, embed failures, retries, and audio session failures. Post URLs and content are not logged; error details are private. Debug-level entries include cache use and candidate counts. Audio session changes run serially off the UI thread and remain active until the last player releases ownership.
- Audio plays even when the iPhone silent switch is enabled.
- Local video playback loops by default, inline and fullscreen. Open **you** → **settings** → **playback** to change **loop local videos**. The preference is saved on this device and applies across accounts.
- When a local file is cached, use **save video** in the post viewer’s top-right toolbar or **save video** on a shared link to export to Photos or Files. The shared download service checks local copies before exposing them to either save flow and retries once if a copy is unreadable.
- Playback pauses during a Photos save and its feedback. Changing or closing the video prevents the old save result from appearing over another post. Cancelling before Photos authorization completes prevents the library write from starting; a write already submitted to Photos may still finish. Changing or refreshing the source also clears its save chooser, Files picker, and feedback. Files export completion is checked against the current playback presentation because iOS may dismiss the picker before reporting its result.

**Twitter/X statuses** are resolved at runtime:

- Video statuses use extraction-preferred playback. For a text-only quote post, a video supplied in the quoted post’s metadata can play with the shared commentary. An outer post’s own media takes priority.
- Non-video statuses use official tweet embeds when available, falling back to a readable link card with available post text and browser access.
- If the widget stalls, the embed shows recovery guidance after three seconds even if the provider inserted an unfinished placeholder. A widget arriving later removes the guidance without discarding the provider’s elements.

#### Embed URLs

| Provider  | Pattern                                                                   |
| --------- | ------------------------------------------------------------------------- |
| TikTok    | `/player/v1/<id>`                                                         |
| Instagram | Post or Reel URL (`www.instagram.com/…/?l=1`) loaded in a mobile web view |
| Facebook  | `/plugins/post.php` (Reels), official oEmbed player (videos)              |
| YouTube   | `/embed/<id>` or `/embed/videoseries?list=<playlist-id>`                  |
| Rumble    | oEmbed iframe URL                                                         |
| Telegram  | [Post Widget](https://core.telegram.org/widgets/post) for public messages |
| Twitter/X | Official widget factory (`widgets.js` / `createTweet`)                    |

TikTok redirects keep the post ID from the video or photo path. If only the query identifies the post, linkstr keeps that ID and drops tracking parameters. For these query-only links, native playback first looks up `/@_/video/<id>` without changing the shared link or the playback fallbacks.

YouTube playlist embeds with a list ID work with both `/embed` and `/embed/videoseries`. Video embeds start with the linked video and play the rest of the `playlist` queue in order. Playback uses `start` or `t` from the query, falling back to `#t=` when neither is present. An `end` time must be later than the start and is measured in seconds from the beginning of the video.

Embedded web playback allows provider-element fullscreen when supported.

#### Metadata

- Title and thumbnail are fetched asynchronously for root posts.
- Twitter/X, Instagram, TikTok, Facebook, YouTube, Telegram, and Rumble use provider-specific metadata paths before falling back to generic `LinkPresentation`:
  - TikTok resolves short links and reads embedded post data (`__DEFAULT_SCOPE__`) from the mobile post page.
  - YouTube uses its official `/oembed` endpoint for videos, Shorts, and live links (playlists and channels use `LinkPresentation`), and reads page descriptions from `og:description` only.
  - Instagram extracts author and caption metadata without language-specific boilerplate matching.
- Cached previews record a per-provider local version (`metadataPreviewVersion`, excluded from `.linkstrbackup` files). Missing metadata, missing local thumbnails, and outdated provider preview versions refresh automatically when timeline rows come into view or a post becomes active in the watch view, while unchanged providers do not re-fetch.
- A preview version upgrade stamps the current version only after a usable preview fetch succeeds (bare provider-name or raw-URL placeholders without artwork are treated as unavailable, so offline and rate-limited failures retry after cooldown while unchanged text or artwork does not loop). A usable fetched title replaces the saved title; a thumbnail-only refresh preserves an already-usable saved title and clears a bare placeholder title so it can retry.
- Resetting the account session cancels the active preview worker. Its late response cannot update posts or take over the new preview queue.
- **refresh post** in the watch view’s top-right toolbar clears cached playback, reloads the media with local extraction first, and fetches fresh metadata. Refresh invalidates any older in-flight preview request; obsolete thumbnail writes are cancelled.
- Refresh clears only that post’s saved playback reference. A downloaded file remains available while another stored post references it.
- Leaving the post cancels its pending manual refresh, so an old response cannot reset playback or show an error on the next screen. A response for a deleted post is also ignored and does not clear the current error.
- Settings → Storage can clear downloaded videos separately from hydrated metadata, thumbnails, and saved preview versions.

### Contacts

- Contacts mirror the account's Nostr follow list (`kind:3`, NIP-02).
- Add and remove actions publish a full replacement follow-list event and wait for relay acceptance.
- Incoming follow-list events from the signed-in author reconcile local contacts (newer timestamp wins; equal timestamp keeps the lowest event ID).
- Follow-list changes are serialized and use the accepted event timestamp and ID. Recency watermarks persist per account so an app restart does not allow stale follow-list rollback.
- Aliases are private per-account data. They are backed up to relays encrypted to the account's own key, separately from the public follow list.
- Remote Nostr profile names are fetched lazily by pubkey and used only when no local alias exists. When both exist, contact UI shows the local alias as primary and the published Nostr name as secondary.
- Contacts retain their last fetched public profile name locally for immediate display after reopening or offline. Lazy lookups still refresh names each launch; persisted event ordering prevents stale replies from restoring an older or cleared name. Names for non-contacts remain memory-only.

**Add-contact sheet:**

- Uses grouped sections for key entry, identity preview, and alias entry.
- Exposes a top-right add icon while the sheet is open; the icon stays disabled until the public key normalizes to a valid `npub`.
- The bottom footer is used only for status and validation messaging — it does not duplicate the action button.
- The keyboard return key moves from public key to alias, then opens confirmation.
- Paste accepts an `npub` on its own, in text or in a Nostr link, as well as a hex public key. QR scanning extracts an `npub`. The key in the preview is the one used for confirmation and saving.
- A valid `npub` triggers an identity preview that lazily looks up the published Nostr name.
- Public-key helper controls render directly below the field in the same compact control row pattern used by the post composer.
- You cannot add your own key. Adding a contact requires confirmation. If the contact arrives during sync, the saved alias is preserved. Confirm any alias change separately. Private edits leave the public follow list untouched.

**Contact management:**

- Open **added you** from the shortcut below contact search. It has its own search and returns to contacts with the standard back button.
- The **added you** list shows public follows found on configured relays. Tap the add-contact button beside someone to add them; saved contacts show a checkmark. Long-press a row to **copy public key**. Results are cached per account. Tap the refresh icon in the header to check who added you, including older follows. Discovery checks authors' latest lists for unfollows. Results are ordered by follow-list timestamp, newest first.
- Contact and member rows use compact public-key labels. Row menus copy the complete key. Contact detail shows the full key with wrapping and native text selection. The You tab’s full public key and Settings’ revealed secret key are left-aligned and wrap without truncation or added hyphens.
- Tap a contact row to edit it. Session-member rows show an add-contact button only for people outside your contacts. Contact additions require confirmation and preserve existing aliases, session membership, and unsaved session edits.
- The **add members** section expands to show contacts who are not in the session. Membership changes use a scrollable confirmation sheet with a persistent close control and take effect when the creator saves.
- Long-press a contact row for **copy public key** and **remove contact** (both also available as accessibility actions), or a session-member row for **copy public key** (also an accessibility action) and creator-only **remove from session** (also available as a row button). Contact detail retains its **remove contact** button. Contact removal requires confirmation and relay acceptance; shared sessions and posts remain available.

See [contact synchronization](docs/CONTACTS.md) for persistence and relay behavior.

### You tab

- Exposes the current account `npub`.
- **edit profile** lets you publish, update, or clear your Nostr profile name. Use the keyboard return key or the top-right **save profile name** control to submit. Clearing the draft changes that control to **clear profile name**. Save progress and validation use the shared bottom footer.
- Sequential profile edits use increasing timestamps. If the profile changes while reconnecting, the pending save stops for review. linkstr reports local save failures. Pending saves ignore results and errors after the account or relay service changes.
- Shows a QR code and the public key, with **copy** and **share** actions. Tap the **settings** gear at the top right to manage playback, storage, backups, and your account.

### Deep links

- Shared-link detail format: `linkstr://open?url=…`
- Share composer format: `linkstr://share?url=…`
- Media save format: `linkstr://save?url=…`
- Valid deep links open a full-screen shared-link detail, share composer, or media-save surface.
- Post detail can share the current post as a deep link through the native iOS share sheet. Opening the sheet pauses playback; dismissing it resumes a video that was playing. Background session media also pauses while a shared-link, share-composer, or media-save screen is open.
- The iOS share extension accepts web URLs, webpages, shared linkstr post links, or text containing either kind of link, then offers **share a link** or **save video**.
- If the source app has not supplied its link after 15 seconds, the extension replaces the loading indicator with recovery guidance. A later link still restores the share actions; closing the extension ignores later results.
- The share extension waits for iOS to confirm that linkstr opened. If opening fails, the link and actions stay available so you can retry or close the extension.
- Sharing a linkstr post link back into the app or pasting it into either composer uses the original web URL, including its query and fragment. Invalid or nested deep links are rejected.
- **share a link** opens a draft with the link and an empty note field. One eligible session is selected automatically. Use the searchable picker to select or create a session. If there are no eligible sessions, create one directly from the draft. Sharing requires confirmation.
- If another link opens while a share is sending, the original send can finish without dismissing the newer composer or changing its navigation.
- **save video** opens linkstr to cache supported video and offer Photos or Files as the destination. It checks the downloaded copy before export and retries once if that copy is unreadable. If no web link can be found, the extension explains what to share instead.
- Shared deep links carry only the normalized web URL; title, thumbnail, and provider-specific preview text are fetched when the recipient opens the link.
- Shared-link detail uses the same playback resolver and fallback behavior as the watch view, with inline controls.
- Dismissing shared-link detail, the share composer, or the media-save surface clears pending deep-link state.
- A Photos save that finishes after its screen closes cannot dismiss or update a newly opened media-save screen, even for the same link.

### Local data and security

**Persisted local data:**

- Relay configuration and enabled state when persisted.
- Contacts, private aliases, and account-scoped incoming-follow state, including unfollow watermarks.
- Sessions, member snapshots, membership intervals, session deletion tombstones, root posts, post deletion watermarks, reactions, read state, and archive state.
- Cached media references, downloaded videos, and metadata hydration state.
- Account-scoped app state (follow-list recency watermark and tags, own Nostr profile name and metadata, and backup restore state).
- Signed, encrypted private-preference records and pending backup uploads.

**Storage and caching:**

- SwiftData persistence is local-first and survives app relaunch.
- Downloaded MP4 files live under `Library/Caches`. HLS packages remain at AVFoundation’s system-provided locations, with relative references retained for reuse after relaunch. Both participate in LRU eviction at approximately 1 GB. MP4 downloads recreate a missing cache directory; duplicate completed downloads reuse the existing file or package.
- Settings → Storage can purge downloaded videos or clear hydrated metadata and thumbnails across all local accounts retained on the device. This includes standalone downloads, registered HLS packages and orphaned files. Titles and thumbnails can be cleared independently of whether a local file is present. File deletion follows a successful database save and is limited to managed files; shared files remain until no stored message references them.

**Scoping and encryption:**

- Local entities are owner-scoped by pubkey. Account scoping is enforced in storage and query paths to prevent cross-account bleed.
- "Log out (keep local data)" preserves persisted entities so the same account can log back in later.
- "Log out and clear local data" removes the signed-in account's persisted entities, cache references, and any device-local encryption key copy, and deletes managed files no longer referenced by any retained account. It preserves iCloud-synced local encryption keys so other devices on the same Apple ID keep reading their local databases; permanent account deletion removes synced keys too.
- If account-scoped local cleanup cannot fully complete, the app surfaces an error instead of reporting a clean success.
- Sensitive content fields are encrypted at rest with per-owner local keys (aliases, session and member identity values, URLs, notes, metadata, and creator keys).
- Cached display values retain SwiftData observation of their encrypted fields, so refreshed previews, renamed sessions, edited notes, and contact aliases update visible views without navigation.
- Newly fetched thumbnails reload visible artwork even when the image replaces an existing file at the same path. A refresh without new artwork keeps a usable saved thumbnail.
- A thumbnail-loading failure does not discard a successfully fetched preview title, for regular links or social posts.
- Operational identifiers and timestamps remain plaintext in local storage for indexing and querying.
- Identity keys remain in the keychain. Keychain accessibility uses `WhenUnlocked`, prefers synchronizable items deterministically over local copies, and upgrades local items to synchronizable on write while removing stale local duplicates.
- Keychain replacements update existing items in place. Missing local encryption keys are not regenerated for accounts with stored encrypted data; failed decryptions remain retryable without rewriting that data.
- Saved APNs logout-fallback tokens are scoped to the current device vendor ID so a phone transfer does not unregister the old device's push token.
- Simulator fallback key storage is used when the simulator keychain is unavailable.

### Backup and migration expectations

Settings’ **create backup** action exports a `.linkstrbackup` file through Files. It contains the active account's `nsec`, saved sessions and posts, membership history, reactions and deletion records, contacts and profiles, read/archive state, private preferences, and playback/relay settings. Cached videos, thumbnails, previews, drafts, and other accounts are excluded. The file is unencrypted: anyone with it can access the account. Files chooses the starting location and remembers the last folder selected. You can choose iCloud Drive, local storage, or another enabled provider; no linkstr folder is required.

**Restore backup** appears only on onboarding. The app validates the file before showing the account, date, and saved counts for confirmation. Invalid keys or data change nothing. Restore works locally and merges retained data for that account: duplicates stay single, read posts stay read, and newer membership, contact, preference, reaction, and deletion state wins. Membership history combines the snapshots each copy recorded, with the same event-ID tiebreak as live sync, so restoring several backups gives the same result in any order. Other accounts are untouched. Playback and relay settings come from the file, including an explicitly empty relay list.

Backup files are limited to 128 MiB, 100 saved relays, and 250,000 account records. Restore checks the record count again after merging membership histories and applying deletions, before replacing saved data.

Restore saves the merged records and an encrypted activation marker in one database transaction. If local encrypted rows for that account exist without their Keychain encryption key (for example after an unencrypted device backup), restore replaces those unreadable rows from the backup file with a fresh local key instead of failing. Startup finishes interrupted identity/settings activation before connecting to relays. File imports use the destination device's local encryption key; they do not need the source device's local key. Normal relay catch-up then fills any available gaps without republishing restored messages. A file includes only data this device had received and saved, not a raw archive of signed Nostr events or a guarantee that relays retain missing history.

- Private aliases and session archive choices sync through NIP-78 addressable events (`kind:30078`), encrypted to self with NIP-44. Each choice has a separate `d` tag under `linkstr/preferences/v1/`; its keyed identifier does not expose the contact or session ID. The public author, app namespace, and event timestamps remain visible to relays.
- The newest record for each choice wins; NIP-01's lowest event-ID tiebreak applies at equal timestamps. Clearing an alias and unarchiving a session are saved explicitly. Independent choices do not overwrite one another.
- Existing aliases and archived sessions are seeded using their original creation dates when no backup record exists, so initial backups do not outrank newer edits. Pending encrypted records survive offline use and retry after reconnect. Logging out and clearing local data also clears that account's pending records.
- Local preference restoration and initial backup run once per account session after relay history arrives, with retries on failure. Repeated relay completion responses only retry pending uploads. Incoming preference validation, bulk restoration, initial backup encryption, and push archive-state decryption run off the main actor.
- Importing the same `nsec` on a fresh install can restore these preferences when relays retain and return them. Preferences arriving before their contact or session are kept until that content arrives; they do not add contacts to the follow list. This is not a guaranteed backup of all app data.
- Push sync sends explicit archive choices from saved private preferences, plus session deletions. Restoring a session alone never establishes an unarchive choice. Updates are serialized and batched; omitted sessions remain unchanged on the server. Existing archived sessions become saved choices during initial preference backup. Restored choices reach push filtering even before session history arrives, and deletion clears its push archive entry. The push service retains archived IDs for offline notification filtering; the encrypted relay records remain the preference backup.
- Push updates include the IDs whose archive choices are known and which of those IDs are archived. Older builds omit that scope and replace the entire list, retaining the risk of clearing notification suppression for sessions that have not restored yet, including choices sent by a newer device. Updating all devices avoids that older-client behavior.
- Identity continuity across devices depends on keychain and iCloud Keychain backup conditions.
- SwiftData participates in iOS backup and restore according to the device's backup mode.
- If an iOS system backup restores the encrypted database without matching key material, encrypted fields are unreadable. This differs from importing a linkstr backup file.
- The `nsec` preserves access to the Nostr identity. Reading an existing encrypted database also requires its separate per-account encryption key from Keychain; the `nsec` alone cannot decrypt it.
- A Nostr vanish or delete request is relay-side only; the key itself remains usable until you discard it.

### Known non-goals

- No offline guaranteed-delivery queue for posts or reactions.
- No automatic resend of previously failed posts.
- No public post feed.
- No text-based post replies.

---

## Development

NostrSDK is pinned to a [fork commit with the event-signing buffer fix](https://github.com/therealparmesh/nostr-sdk-ios/commit/4bbfcd895738997174fc35325743c4076151659f).
The fork changes one source file from upstream revision `e5855cb`. Address Sanitizer
reproduced a stack read past a `Data` value during signing. The fix passes the
32-byte random buffer to the same signer. Keep the fix when updating the pin and
run the test suite with Address Sanitizer enabled.

### UI conventions

Use `LinkstrTheme` for Tokyo Night colors, typography, spacing, and corner radii. Main screens share the branded toolbar and page title; sheets use the compact close/title/action header. Keep page and sheet headers stationary while their content scrolls beneath them. Toolbar symbols are 20 points inside 44-point touch targets. Text uses an 18-point horizontal inset; icon rows account for the touch target inset so their visible edges align with that text. Fields, neutral card borders, and row dividers share the same subtle separator color, and toolbar buttons have no decorative border. Preserve Dynamic Type wrapping, scrollable content, and reachable actions when changing layouts.

### Generate the Xcode project

The `.xcodeproj` is generated from `project.yml` via [XcodeGen](https://github.com/yonaskolb/XcodeGen). Run this after pulling or changing `project.yml`:

```bash
./scripts/gen.sh
```

### Open in Xcode

```bash
open linkstr.xcodeproj
```

### Run all tests

```bash
./scripts/test.sh
```

This runs both the iOS unit tests (via `xcodebuild`) and the push-service Go tests in one pass.

The script uses the newest available iPhone runtime, including renamed devices. Set `SIMULATOR_NAME` to select a device or `SIMULATOR_OS` to select a runtime. Set `SIMULATOR_DESTINATION` to pass an explicit Xcode destination and skip device discovery.

Tests cover observable behavior and distinct failure paths. Reuse coverage when a broader test already checks the same behavior. For asynchronous work, check the state before and after completion; for rejected input, use a valid control so the test cannot pass for an unrelated reason. Generated HTML and native gestures also need UI verification; checking for source strings does not prove they work.

`BackupTests` covers file import validation (valid backups, malformed data, newer formats, directories, and the size limit), restore recovery on disk, overlapping imports in any order, deletion and membership preservation, and account isolation. `RelayHistoryPageTests` covers short pages, duplicates, and saturated timestamp boundaries. `NostrEventValidationTests` covers relay decoding, outgoing envelopes, recipient and sender copies, invalid signatures and authors, and history validation. `NostrRelayDeliveryTests` checks history ordering, timely send acknowledgments, cancellation, and account-scoped replay. `AppSessionIngestTests+Authentication` checks that forged membership updates and deletes cannot change stored state while authorized messages still work. Contact tests are described in [contact synchronization](docs/CONTACTS.md#verification).

### Releases

Create the version-bump commit before the implementation commits, using the existing conventional subjects without bodies. Update the app and share extension versions together. Keep build-number increments for release uploads out of Git: apply them to the archive and export, then restore the committed value.

Archive and export with `xcodebuild`, then [validate and upload the IPA with `altool`](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds). Prepare the release in App Store Connect with the current localized metadata, screenshots, previews, review information, and release notes. Verify the selected build and TestFlight availability, then confirm before submitting for automatic release after approval.

### Lint

```bash
./scripts/lint.sh
```

Runs Xcode’s swift-format with the project’s 120-column configuration and [SwiftLint](https://github.com/realm/SwiftLint) across the app, share extension,
and test sources. Warnings and errors both fail the check. Third-party package sources are excluded.

### Run push-service tests only

```bash
cd push-service && go test -v ./...
```

---

## Copyright

Copyright © 2026 ParmScript.
