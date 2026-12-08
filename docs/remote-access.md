# Remote Access

Toastty Mobile connects to a private gateway running on your Mac. Tailscale
Serve provides the tailnet HTTPS address; Toastty itself listens only on
`127.0.0.1` and does not expose a LAN or public listener.

## Set up access

1. Install Tailscale on the Mac and phone, sign both into the same tailnet, and
   confirm they can reach each other.
2. In Toastty, open **Toastty > Remote Access…**, or use the command palette's
   **Open Remote Access** action, and turn on **Enable Remote Access**. Toastty
   starts its local gateway, then sets up private Tailscale Serve HTTPS access
   to it. The local address is `http://127.0.0.1:42871`. See
   [Several Toastty instances](#several-toastty-instances) for dev and
   worktree instances.
3. If Toastty shows **Open Tailscale Setup**, open that page and complete the
   HTTPS approval steps. Your tailnet administrator may need to approve them.
   Return to Toastty and choose **Retry Setup**. Toastty does not wait for
   browser approval or retry a configuration change in the background.
4. Wait for **Tailscale Serve is configured**. Toastty fills an empty **Tailnet
   origin** field with this Mac's address. It does not replace a different
   saved address. If that address is stale, choose **Detect** or edit it, then
   choose **Retry Setup**. Native pairing accepts only an HTTPS MagicDNS
   hostname ending in `.ts.net`, with an optional HTTPS port and no path,
   query, or user information. For example,
   `https://your-mac.example-tailnet.ts.net:8443`.
5. Choose **Show Pairing QR**, then scan it from Toastty Mobile. If scanning is
   unavailable, enter the fallback code shown beside the QR. Both proofs belong
   to the same single-use offer, expire after two minutes, and are invalidated
   together when either succeeds or you cancel or reissue the offer.

The configured status verifies the private HTTPS mapping on this Mac. The
phone checks the real HTTPS connection during pairing. Tailnet ACLs, DNS,
certificate setup, or the phone's Tailscale connection can still prevent
access.

Toastty reuses a correct existing mapping, including a manual mapping to
`localhost`. It preserves unrelated paths on that mapping. It does not replace
another service or enable Funnel. For a new setup with no saved origin, it
uses HTTPS port 443 when free. If another service occupies 443, it tries ports
8443 through 8447 in order. It reuses a matching private mapping before creating
another one, including a mapping left by an interrupted setup. If all candidates
are occupied, setup stops without replacing them.

The saved origin fixes the HTTPS port for later setup, app restart, and
turning Remote Access off and on. A custom port does not move back to 443 when
443 becomes free. A conflicting saved 443 origin is never silently rewritten.
For an unpaired Mac with an old detected address, clear **Tailnet origin** and
choose **Retry Setup** to select an available port. Do not choose **Detect**
before retrying. If a device is already paired, restore its existing mapping.
**Detect** preserves the current port when it finds the same Mac.

Custom-port pairing requires the updated Toastty Mobile TestFlight client.
Older clients accept only the HTTPS address without an explicit port. Existing
no-port QR codes and saved credentials keep working without re-pairing. The
updated client preserves the selected port in pairing, requests, and reconnects.
Your tailnet policy must also allow the selected port.

Avoid editing Serve configuration from another app, another Toastty
instance, or a terminal while Toastty is setting it up. Toastty checks the authenticated node before and after setup.
The Tailscale command cannot atomically prevent concurrent profile switches or
external configuration changes.

If the local port is already in use, Toastty identifies that port and stops before
running Serve setup. Turn off Remote Access in the other Toastty instance, or
quit the app using the port, then enable Remote Access here. The screen reports
missing Serve configuration, setup failure, and setup timeout separately. Use
**Retry Setup** after resolving the reported Tailscale issue.

### Several Toastty instances

Each Toastty instance has its own local port, so several instances can run
Remote Access at the same time. Your own Toastty, which uses `~/.toastty`,
uses port 42871. A runtime-isolated instance, such as a worktree, dev, or test
run, uses a port from 42872 through 43871. Toastty computes that port from the
instance's runtime home path, so it is the same at every launch. Without a
port override, an isolated instance never uses 42871, so it cannot receive
requests that Tailscale Serve sends to your own Toastty. To see an instance's
port, run `lsof -nP -a -p <pid> -iTCP -sTCP:LISTEN` with the PID from its
`instance.json`.

Each instance also has its own paired devices and its own **Tailnet origin**.
Because your own Toastty already uses HTTPS port 443, Tailscale setup in a
second instance selects a fallback port, such as 8443. A phone keeps one
pairing. Pairing it with a dev instance replaces its pairing with your own
Toastty.

An isolated instance that ran Remote Access before it had its own port can
still have a saved **Tailnet origin** that forwards to 42871. Its setup then
reports that the HTTPS port has a different setup. Revoke its paired devices,
clear **Tailnet origin**, choose **Retry Setup**, and pair again. Do not change
the mapping to 42871, because your own Toastty uses it.

A fallback HTTPS port stays mapped after you delete the worktree. When setup
reports that no Tailscale HTTPS port is available, remove a mapping that you
no longer use, for example `tailscale serve --https=8443 off`.

Two isolated instances can compute the same port. The second one then reports
that the local port is in use. Start it with another port, for example
`-toastty.remoteAccess.port 43900` as a launch argument.

Setup blocks pairing if Funnel exposes the selected HTTPS port or forwards
public traffic to Toastty's local gateway. An unrelated public service occupies
its port but does not prevent a private fallback mapping. Resolve any Funnel
configuration that exposes Toastty before retrying.

When Toastty restores enabled Remote Access at app startup, it starts only the
local gateway. Opening settings can verify an existing mapping without changing
it. **Enable Remote Access**, **Set Up Tailscale**, and **Retry Setup** are the
actions that can configure Tailscale.

### Manual setup and recovery

If Toastty cannot find or inspect Tailscale, a working manual setup can still
pair a phone. The status says that Tailscale Serve is not verified. Configure
the mapping in a terminal and enter its exact HTTPS origin in Toastty:

```bash
tailscale serve status
tailscale serve --bg --https=443 http://127.0.0.1:42871
tailscale serve status
```

These commands are for your own Toastty. For a runtime-isolated instance, use
its local port in place of 42871. See
[Several Toastty instances](#several-toastty-instances).

The status command reads your Mac's existing Tailscale configuration. The
`--bg` command changes it. Inspect the current mapping first and do not replace
another service. If Tailscale prints an HTTPS approval URL, complete its steps
before trying again. For a custom mapping, use its port in `--https` and in the
HTTPS origin, such as `https://your-mac.example-tailnet.ts.net:8443`. Toastty
hides pairing while setup is running or when it
finds a missing mapping, a different target or origin, or Funnel access.

The QR is a non-HTTP payload and contains a short-lived secret, not the
long-lived device credential. Avoid screenshots or copying the fallback code
into messages.

The exchange returns an opaque Bearer credential to the native app once.
Toastty binds it to the exact `Tailscale-User-Login` identity supplied by
Tailscale Serve and requires that identity on later native REST requests and
WebSocket upgrades. A native app can inspect its own device metadata and
best-effort revoke itself through the gateway. `401` means it must pair again;
`403` means the credential remains valid but a scope or action is denied, so it
must retain the credential.

If Toastty Mobile cannot access its saved device record, unlock the iPhone and
choose **Try again**. For an unreadable record, **Forget pairing and start again**
removes the saved pairing from the iPhone so you can pair again. It does not
revoke or remove the Mac's device entry; remove that entry separately in
**Remote Access** on the Mac.

The current Remote Access window issues pairing offers only for Toastty Mobile.
Browser profiles paired by earlier Toastty builds may continue to connect and
appear in the paired-device list, but the current UI does not issue new browser
pairing codes.

## iPhone notifications

Notification-enabled builds offer session alerts after the first connection to a
compatible Mac. Continue requests alerts, sound, and app icon badges together
through Apple's permission prompt. After Allow, Toastty returns to Home and
finishes setup automatically. Not now defers all three permissions. Not now and
Don't Allow are remembered. You can change the choice in Settings.
Existing iOS permission choices stay in effect. Use iOS Settings to change them.
Session alerts default to on for new notification settings. They start after iOS
allows alert delivery. Saved off choices stay off.

Badge permission alone does not enable session alerts. If all alert delivery
locations are off, Toastty links to iOS Settings. Delivery to Notification Center
or the Lock Screen remains supported when banners or sound are off.

Alerts include the session title and Ready or Needs approval. The title passes
through Toastty's notification service and Apple. There is no title-hiding option.
While the Mac runs the task system, a task that needs you sends its own alert;
see [Task alerts](#task-alerts).
Tapping an alert opens its conversation if it still belongs to the current Mac
pairing. An alert from the coordinator's session opens the
[Coordinator tab](#the-coordinator-tab) instead of Home. The Mac must remain running with Remote Access enabled to send new
alerts. The phone does not need an open connection to receive Apple's alert, but
opening the conversation still requires access to the Mac through Tailscale.

The Mac sends these session alerts only when its screen is locked or there has
been no keyboard or pointer input for at least two minutes. This uses activity
across the Mac, regardless of which app or Toastty panel has focus. Remote-control
and automation input can also count as activity. An alert
suppressed while you use the Mac is discarded. Walking away later does not
resend it, including a request that still needs approval. There is no new setting
or Mac permission prompt. If presence data is unavailable, delivery continues;
if lock detection is unavailable, the two-minute idle rule still applies.
A production-down alert is the one exception: it goes out also while you use the
Mac; see [Production-down alerts](#production-down-alerts).

Toastty reuses an existing notification registration when the Apple token and
pairing still match. It checks the registration when the app returns to the
foreground or the Mac connection restarts. Session-list updates do not trigger
additional checks. Successful checks and notification sends extend the service's
90-day registration expiry.

Interrupted setup retries automatically while the app is open and connected.
Transient failures wait 30 seconds, then increase the wait up to 10 minutes.
A service cooldown takes priority over setup retries. A failure shows a small
Retry message; Retry does not bypass a service cooldown. The Gateway diagnostic
log records notification setup steps, fixed Apple/relay result categories,
HTTP status, the applied cooldown delay, and registration numbers local to this
app run. These numbers do not identify the phone or count quota usage. Tokens,
credentials, addresses, and notification content are not recorded. The bounded
128-entry log is kept in memory. Enable Gateway system logging before a setup
reproduction if the events must survive an app restart. Apple accepting a
verification push does not establish that the iPhone received it or completed
setup. Older relay versions provide fewer result details.

iOS can keep giving Toastty a notification token that Apple accepts but no
longer delivers to. Updates and unregistering do not replace this token.
Setup then stays at "Enabling alerts", or alerts stop with no error on the
iPhone, the Mac, or the service. After two test notifications that Apple
accepted expire without reaching the iPhone, Home and Settings show a message
that recommends reinstalling Toastty. Retry does not appear with this message.
A test notification counts as missed only if it had at least one minute to
arrive. The count resets when a test notification arrives, the token or relay
changes, or alerts turn off. To fix the token, delete Toastty from the iPhone,
install it again, and allow notifications. Pairing credentials are kept in the
iPhone Keychain, so the Mac connection usually continues without pairing again.

Off and unpairing retain pending notification revocation
until the service accepts it. Settings shows when turning off is still pending;
alerts already sent can still arrive. Unconfigured builds hide these controls
and do not request notification permission.
See [development setup](../workers/push/README.md) for the current opt-in relay.

## Reading and replying

A newly paired device can read managed Codex, Claude Code, OpenCode, MiMo Code,
Pi, and Cursor conversations and send replies to their active sessions. Codex and
Claude Code can replay history from their local provider transcript files.
OpenCode, MiMo Code, and Pi publish a bounded launch-scoped conversation feed
through Toastty's injected instrumentation; that history remains available
only while the current Toastty app process retains it and is rebuilt from the
provider when a managed launch or resume exposes a snapshot.

Cursor publishes prompt and final response text from the current managed launch
through its hooks. It does not replay older chats or publish tool results. A
matching completed local turn enables replies; startup, interrupted turns, and
Cursor Cloud handoffs do not. Clearing the Cursor chat starts a new history.
Prompts are limited to 64 KiB and responses to 48 KiB, with a visible marker when
text is truncated. A chat keeps at most 20,000 observations and 20,000 turn
identities. When the turn limit is reached, remote input stays closed until a
new chat starts. Relaunch Cursor through Toastty after updating the app.

Cursor CLI `2026.10.01-e373342` can skip `afterAgentResponse` and `stop` hooks
provided only by a plugin. On that version, those events also need user or
project hook registrations for Cursor to dispatch them. Toastty does not edit
Cursor's global hook settings. If completion hooks do not arrive, the phone
keeps the conversation read-only. Validation used an installation with existing
user hooks; a clean plugin-only installation is not verified.

A temporary workaround for that Cursor version is to merge these no-op
registrations into the project's `.cursor/hooks.json`, preserving any existing
hooks. They let Cursor dispatch the corresponding Toastty plugin hooks without
forwarding events twice. Remove this workaround when Cursor fixes plugin-only
dispatch. See [Cursor's hook configuration](https://cursor.com/docs/hooks).

```json
{
  "version": 1,
  "hooks": {
    "afterAgentResponse": [{ "command": "true" }],
    "stop": [{ "command": "true" }]
  }
}
```

Toastty Mobile shows the session's reported model and reasoning above the
message field. Codex reports these in structured turn metadata; Claude Code
reports its model in assistant message metadata, without a reasoning value.
Cursor reports an explicit model from its prompt hook when available, without
a reasoning value. Other providers currently omit these fields. Unreported values stay hidden;
Toastty does not infer them from message text or configured defaults. The line
shows the latest report for the conversation, not the model used for every
earlier message, and is labelled **Last reported** while connection updates
are paused. Long values wrap up to two lines, with the complete values
available to VoiceOver. The line is read-only and does not change the session's
settings.

The host sends an optional `executionProfile` object in conversation summaries,
with optional `modelIdentifier` and `reasoningEffort` strings. Either the host
or iOS app can be updated first: older hosts omit the object, and older clients
ignore it. Both updates are needed to display reported values on the phone.

The composer also shows the conversation's Mac tab name on the right of the
model/reasoning row. The name is read-only, uses one line with tail truncation,
and is available in full to VoiceOver. It remains right-aligned when no model
has been reported. Session list UI and conversation titles are unchanged.

Conversation `placement` includes optional `workspaceTabID` and
`workspaceTabTitle` fields. Older hosts omit them and older clients ignore them.
The host uses the same state-backed display title as Open panels: custom names
match the Mac, while live-only terminal title updates may differ. Renaming a tab
on the Mac updates its remote context even without new agent activity; renaming
from iOS is not supported.

**Ready** is an unread-completion presentation, shared with Toastty on the Mac.
When Toastty Mobile has rendered a conversation through the transcript's live
edge, it acknowledges that boundary to the Mac. The Mac clears the panel's
unread state and the remote presentation returns to **Idle**, including for a
completed session that has already stopped. Reading the same completion on the
Mac has the same effect on the phone.

The iOS app icon badge counts sessions with an unread completion, a pending
approval, or an error. While the Mac runs the task system, it counts what needs
you instead; see [Task alerts](#task-alerts). Each session counts once. Quiet unread sessions in a
task space marked done do not count, matching the conversation screen's **Next**
action. Reading a completion or resolving an approval or error updates the
badge when the Mac sends the new state. Opening the app alone does not clear it.
Reading an error does not dismiss it; it counts until the session leaves its
error state or is removed on the Mac.

Notification-enabled builds request badge permission with alerts and sound when
you choose Continue. Badge updates never open a permission prompt. Builds without
push configuration can update badges only if permission was already granted.
New installs of those builds wait for a notification-enabled build to offer
permission. You can change an existing permission choice in iOS Settings.
The badge keeps its last count during a connection loss or while the app is
suspended. Session push alerts do not carry a badge count, so new activity cannot
update the badge until the app reconnects. Unpairing, losing access, or a pairing that
needs repair because it is corrupt or incompatible clears the badge.

Remote replies are enabled by default for active sessions. For every supported
provider, Toastty requires an exact match between the active managed session,
panel, provider, and provider-native session before it enables replies. To stop
remote access, revoke one device, revoke all devices, or disable the gateway
immediately.

Remote input is fail-closed. A send succeeds only while Toastty can prove that
the root prompt shown to the phone is still open and untouched. Local typing,
a newer prompt, a modal interaction, an offline session, or an unavailable
terminal rejects the send. An accepted send means Toastty handed it to the
terminal; the transcript event carrying the same request ID is the later
confirmation. If that event does not arrive in time, the phone reports that
the send was not confirmed and does not retry it. If no turn started in that
time (10 seconds) and the agent is at rest, Toastty also opens the prompt
again under a new epoch, so the next message can be sent; without this, one
lost Return would close the prompt for good. Toastty cannot read the agent's
prompt: text that the agent kept there is submitted with the next message.
For agents other than Codex,
if the agent records the message later, for example after you press Return on
the Mac, the phone replaces that report with the confirmed message. Codex
starts a turn before it records the turn's message, and an automatic context
compaction can delay the message by more than a minute. While a Codex turn
that started after the send is still running, Toastty waits up to five minutes
and reports the send only if that turn ends without it.

### Queue, steer, and stop while the agent works

On a host that advertises `conversation_input_control`, the composer stays
open while the agent works. While the field is a single line, a **Stop**
button sits next to it. Once the field has focus or text it grows into a card
with a button bar: attach on the left and Stop on the right. As soon as there
is something to send, Stop gives way to **Send**, with a **Queue**/**Steer**
chip directly left of it; Send uses the same arrow for every mode, and Stop and
Send are never shown together. The agent's working state is shown in the
transcript, not under the field: once, at the end of the running turn, with
the turn's running time.

- **Steer** is the default while the host allows it. Send submits the message
  to the running Codex or Claude Code CLI, only while nobody has typed in that
  turn's terminal on the Mac. A message with attachments can steer: the Mac
  types its text and the paths of the staged files. When steer is not
  available, or closes while the user types, the chip, the Send label, and the
  send itself fall back to Queue together. Claude Code labels this input
  queued, but can read it within the current turn after active tool calls
  finish. If it has no earlier opportunity to read the message, it sends it
  after the turn ends. Toastty's **Queue** holds the message until the turn
  ends and the next prompt opens. See Claude Code's [interrupt and steer documentation](https://code.claude.com/docs/en/how-claude-code-works#interrupt-and-steer).
  A Claude steer leaves **Sending…** when Claude reads it. The message appears
  in the transcript within the running turn, or as a new turn if Claude reads
  it after the current turn ends. Input submitted on the Mac within a running
  turn also appears when Claude reads it.
- **Queue** is the other choice, and the chip shows it in the accent color.
  Send holds the message on the Mac, and the Mac types it as the next prompt
  once the turn ends and the prompt opens, through the same open-prompt gate
  as a live send. One queued message is delivered per open prompt, in order;
  messages are never merged. The queue holds at most 5 messages per
  conversation and belongs to the current runtime binding: a resumed or
  relaunched agent drops it, and the phone shows those messages as not
  delivered. Queued messages appear at the end of the transcript as dashed
  bubbles with **Edit**, **Steer now**, and **Remove**. Edit and Steer now first
  remove the message on the Mac and act only when the Mac confirms it was still
  waiting. A queued message with attachments keeps them on the Mac; editing it
  restores only the text, and it does not offer Steer now.
- The chip returns to Steer after a send empties the field and when a new turn
  starts. A send that fails keeps the user's choice with the draft.
- **Stop** sends the agent's interrupt key (Escape) for the turn the phone saw.
  A stop names that turn, so a late tap cannot stop a later one. It pauses the
  queue. The prompt reopens a short moment after the provider reports the
  aborted turn, unless local input or another provider transition happens first.
  In [the coordinator's chat](#the-coordinator-tab), Stop holds both queues.
  When the Mac shares the coordinator's queue, the phone lists messages queued
  in the conversation first, then the coordinator's. The first paused row
  resumes both queues: tap **Resume** for one message or **Resume all N** for
  several.
  In other chats, or with an older Mac that does not share the coordinator's
  queue, the phone lists only the conversation's queued messages. That queue
  stays paused until you tap **Send next**, remove its last message or queue
  a new one.

Typing on the Mac still wins. Local keyboard input during a turn blocks steer
for that turn and, unless the provider logs the Mac user's own message, opens
the next prompt as a local draft so neither a live send nor a queued delivery
types into it. The transcript marks a confirmed remote message as **from queue**
or **steered** when it did not arrive at an open prompt.

Protocol: `RemoteMessageSendRequest.deliveryMode` is `prompt` (absent on the
wire), `queue`, or `steer`; for `queue` and `steer`, `expectedInputEpoch`
carries the turn epoch from the summary's `inputControl`. The send result adds
`queued` with a 1-based `position`, and the rejection reasons `queue_full`,
`not_working`, `turn_mismatch`, and `steer_unavailable`. Each conversation
summary carries an optional `inputControl` object with `turnEpoch`, `canQueue`,
`canSteer`, `canInterrupt`, `queuedMessages`, and `isQueuePaused`.
`POST /api/conversation.queue.update` removes a queued message or resumes the
queue, and `POST /api/conversation.interrupt` stops a turn; both need native
Bearer authentication and send scope. Older hosts omit the capability, and the
phone keeps today's locked composer while the agent works. Older clients ignore
the new fields.

### Release a Mac draft from iOS

When local typing leaves the prompt locked as a Mac draft, the composer shows
**Paused — draft on the Mac** with a **Release** button. Use it after you
cleared the draft on the Mac. Release asks for confirmation, then asks the Mac
to reopen the prompt. It sends no keys to the terminal. If text is still in
the Mac composer, the next phone message is typed after it and both are sent.

The first plain Ctrl+C at an already open Claude prompt does not create a Mac
draft lock. Later presses still lock input because they can exit the agent.
A custom terminal binding also keeps draft protection. Ctrl+C does not release
an existing lock: an agent dialog can consume the key without clearing the
composer. After you clear the draft, use Release on the phone.

A session whose terminal got keys before the agent reported its start also
opens as a Mac draft. Those keys answered a question of the agent's start,
such as a login or a folder-trust question, or they wait in the agent's
prompt, and the Mac cannot tell which. Use Release when the prompt is empty.

Every Mac keystroke in a draft advances its draft epoch, and the Mac publishes
the current epoch to phones about twice a second while someone types. A
release names the epoch the phone saw, so a release decided before newer Mac
typing is refused, and the phone shows **Mac was typed on again — still
paused**. Tap Release again to retry with the current epoch. The prompt
reopens at the agent's own prompt epoch, so a queued message can deliver right
away and the next agent prompt opens as usual.

Protocol: `POST /api/conversation.draft.release` takes
`RemoteConversationLocalDraftReleaseRequest` (`conversationID`,
`expectedDraftEpoch`) and returns `released` or a rejection reason:
`send_scope_denied`, `session_writes_disabled`, `not_bound`, `no_local_draft`,
`draft_changed`, or `unsupported`. It needs native Bearer authentication and
send scope. Hosts advertise `local_draft_release`; the phone hides Release on
older hosts.

### Photos and files from iOS

Use the **Attach** paperclip inside the message field to choose **Photo Library**,
**Take Photo**, or **Choose File**. Review the selected thumbnails or filenames,
remove anything you do not want to send, then send with or without message text.
Camera access requires permission and a device with a camera. Selection alone
does not upload anything. Both the iOS app and paired Mac must support attachments.

A message can contain up to four files, at most 4 MiB per file and 8 MiB total.
Photos are resized to at most 2048 pixels on their longest side and re-encoded
as JPEG without the source metadata. Images chosen through Files use the same
conversion; animated images use their first frame. Files supports JPEG, PNG,
GIF, WebP, HEIC/HEIF images, PDFs, and common
UTF-8 text/source formats; directories, packages, and unsupported binary formats
are rejected. Attachment drafts stay with their conversation in memory and are
lost if the app exits or the pairing is cleared.

The authenticated send transfers bytes directly to your paired Mac. Toastty
stores private copies under its runtime configuration directory at
`remote-access/attachments/`, then asks the running agent to read those local
files in the same prompt as your message. It creates no public upload links.
The agent's tools, model, and filesystem permissions determine which contents
it can read; a tool permission request may require action on the Mac. Upload
acceptance does not mean the agent has read or understood the files.

The same prompt, permission, and duplicate checks apply to attachment sends.
A message whose `clientRequestID` is the ID of a message that waits in the
coordinator's own queue is rejected (`epoch_mismatch`): Toastty would take one
for a repeat of the other. The phone app gives each message a new ID.
A definite host rejection restores the attachment draft when it will not
replace a newer draft. Dismissing a rejected send discards any saved attachment
recovery for that send. For an uncertain delivery, inspect the conversation on
the Mac before sending again; Toastty does not automatically resend. Files from
accepted or uncertain deliveries remain available for delayed agent reads.
The Mac removes copies older than seven days when starting attachment storage
or staging another send, and refuses new uploads when its 256 MiB storage
budget is full. While a queued message waits, its files stay at any age; the
seven days start again when it is sent. The same holds for a message to the
coordinator that a quit cut off, while the chat offers it or it waits as
**Paused**. Removing an unsent attachment only removes its local draft.

### Structured questions

Claude Code sessions launched or resumed through Toastty can also answer
`AskUserQuestion` forms from the phone. Choose an option, select multiple options
where offered, or enter a custom answer, then submit the complete form. The
desktop question remains available. The phone waits for Claude's completion
event before showing the accepted answers, including when you answer on the Mac
first. Once the hook receives a phone answer, Toastty allows up to five minutes
for Claude to confirm it before closing the mobile response channel.

Question answers require a native paired device with send access and remote
replies enabled for that session. A question can be answered remotely for up to
24 hours while its launch hook remains connected. The phone can disconnect and
return later during that window. The Mac must remain awake with Toastty and the
Claude session running: a lost hook connection, including a long sleep or host
restart, closes mobile input without answering Claude's question. If the
connection ends, the window expires, or the provider's form is unsupported,
continue on the Mac. Existing Claude sessions must be relaunched or resumed
through the updated Toastty to install the hook with the longer answer window.

### Permission requests

The phone can also answer Claude Code permission requests from the main agent
for the built-in Bash, Edit, MultiEdit, Write, NotebookEdit, Read, Glob, Grep,
WebFetch, and WebSearch tools. The card shows Claude's reason and the full
command, file change, or tool arguments, shortened only past 16 KB with a note
that says so. Then choose one decision:

- **Allow once** runs this request.
- **Always allow …** applies one of Claude's own suggestions for this request,
  such as a rule like `Bash(npm test:*)` saved to `.claude/settings.local.json`,
  or accepting all edits for the rest of the session. The button names the
  exact rule and where Claude saves it. At most two suggestions are shown, and
  only rule additions and the session-only accept-edits switch are offered.
- **Deny** refuses the request and stops Claude, like **No** on the desktop,
  so you can send a message that says what to do instead.

The desktop prompt stays open, and the first answer wins. Claude does not
report which answer it took, so after a phone decision the card shows what the
phone sent, not a confirmed result.

Answering needs a native paired device with send access and its **Approve
requests** switch on under **Paired Devices** in Remote Access settings. The
switch is off by default, also for devices paired before this feature. Other
tools, MCP tools, sub-agent requests, Codex sessions, and requests Toastty
cannot match to a single tool call stay read-only on the phone. Older iPhone
apps show the same decision as a list of options with the full request text.

Session rows follow the desktop sidebar: a status mark, the session name, and
its latest summary. Touch and hold a row to see its path, last update, model,
workspace, desktop tab, and agent, or to copy its path. In a conversation, the
**Next** button beside the Panels button opens another session that needs
you: approvals first, then errors, then unread results. Touch and hold it to
choose from the list. It is hidden when no other session needs you.

Swipe a session row left for **Info**, which opens the same card as a sheet,
and **Flag**, which sets or clears the desktop's Flag for Later mark on the
session. The violet flag shows under the row's status mark, and **Undo**
appears for a few seconds. The change reaches the Mac's sidebar and every other
device; the Mac still clears the flag itself when the session starts new work.
Flag needs a Mac that advertises it and a device with send access, and is
hidden otherwise.

**Close** closes the session's pane on the Mac, and its tab when the pane was
the tab's last, the same as **Close Session** in the Mac's sidebar. The row
leaves the list at once. When the agent is still running, the phone asks
first, and **Stop and Close** stops it. When the session's tab is the only
tab in its workspace, the phone asks whether to close the workspace too, and
**Close Workspace** closes it and stops the agent. Its git worktree is not
cleaned up, and if that workspace is showing on the Mac, the Mac switches to
the next workspace. The Mac decides, with the same rules as its sidebar. The Mac
refuses to close a session whose tab holds an unsaved document, and a session
whose remote writes are turned off. Close needs a Mac that advertises it and a
device with send access, and is hidden otherwise.

While a session is working, its row shows the running turn's time, ticking,
in place of its age. Touch and hold the row for the elapsed time and the
length of its last turn.

A session is waiting when its agent has finished its own turn but sub-agents or
background work it started are still running. Its row stays in the working
group, keeps its spinner, shows a `waiting` chip, and replaces the summary with
what it waits on, such as "2 sub-agents · 1 background process". The
touch-and-hold card lists up to four sub-agents and background processes, with
a count of the remaining items. A Mac from before this feature reports the
same session as plain working.

### Task Spaces

Task spaces, the workspaces an agent spawned from another workspace, appear
under their parent in a collapsible **Task Spaces** group, on Home and on the
parent's workspace screen. Rows sort by status: unread results first, then
approvals, errors, working, idle, and done. Each row shows the
task space's status, its primary annotation or pull request chip, and the
summary of the session that sets the status. Tap a row to open the task space,
which names its parent above its sessions. Touch and hold a row for its
annotations, sessions, path, and spawner.

A session that spawned task spaces shows a ⑂ chip with their count. Tap it to
show only that session's task spaces in the group, and again to show them all.
The filter gives way while it would hide a task space that needs approval or has
an error. A collapsed group stays open under the same condition.

While a task space is idle, has an unread result, or is done, its status box is a
checkbox. Tap it, swipe the row right, or choose **Mark as Done** from the
row's menu, to mark the task space done without opening it; **Undo** appears for a few seconds. The
change applies on the Mac through the same rule as the sidebar checkbox and
reaches every connected device. When an agent in the task space starts new work,
the Mac clears the mark, except while a merge waits for checks. The Mac also refuses to mark a task space done while
one of its sessions is working, waiting on approval, or failed, so a request
delayed past the start of new work cannot restore the mark. The checkbox is
read-only while the phone is disconnected.

**Active** leaves out idle and done task spaces. A workspace whose only activity
is in a task space still appears under Active, listing that task space.

Task spaces, the done mark, the flag and turn times need updates on both sides.
The host sends optional `parentWorkspaceID`, `spawningConversationID`,
`primaryAnnotationKey`, and `doneAt` fields on each workspace summary, and
optional `isFlaggedForLater`, `turnStartedAt`, and `lastTurnDuration` fields on
each conversation summary. It advertises the `workspace_done` capability for
`POST /api/workspace.done.set`, `conversation_flag` for
`POST /api/conversation.flag.set`, and `conversation_close` for
`POST /api/conversation.close`. An older Mac
omits them, so the phone lists every workspace at the top level and shows no
checkbox. An older phone ignores them and keeps its flat list.

### Tasks

When the Mac runs the task system (see [Tasks](tasks.md)), the phone shows a
tab bar with **Home** and **Tasks**, and **Coordinator** between them while the
Mac has a coordinator (see [The Coordinator tab](#the-coordinator-tab)). Home's
**All | Active** switch becomes **All | Needs you**, as in the Mac sidebar.
Each tab keeps its own stack of screens. The tab bar stays on list screens, such as a workspace. A session's
screen has no tab bar, as a chat has none, so the transcript and the composer
use the whole screen: the bar slides away when a session opens in either tab
or from a notification, and comes back on the list that Back returns to. Only
the tab on screen has an open session: the session of the other tab closes and
opens again when that tab shows again, so a notification for it is not
silenced while you look at the other tab. A tapped notification or link opens
in Home, except one for the coordinator, which opens its tab.

- **All** lists each project as a card with the Mac sidebar's buckets:
  **Needs you**, **Ready to review**, **Running** and **Idle**. A card mixes
  the project's sessions, its task spaces, and its tasks without a task space,
  and leaves out an empty bucket. The rules are the Mac's, from the same shared
  code: a session needs you when its agent asks for an approval, reports an
  error, or finished a turn you have not read, and is Idle once you read it; a
  task space takes its task's bucket, but an approval or an error in its
  sessions beats a review; a task with an open pull request, or one its agent
  marked ready, is Ready to review. A task and the tasks it started list
  together in the bucket of the most urgent one. A member whose own state is
  calmer draws at full strength, as on the Mac, and its status mark shows its
  own state. A parent shows how many of its child tasks merged, such
  as **1/2 merged**. The card's name line counts each bucket: a yellow dot, a
  blue square, an arc and a gray dot. Tap the name to open the workspace, or
  the chevron to collapse the card to its name line; the phone saves the
  choice for each project. Under the buckets, a To ship line counts the
  project's To ship and Done tasks. Its chevron shows the three newest To ship
  tasks in place, with **Show N more** for the rest; **To ship N** and
  **Done N** open the Tasks tab at that group. A
  finished task leaves the card unless an agent in its task space is still
  busy. Tasks whose project is not open on the Mac list in an **Other tasks**
  card at the end. The question and approval pills, the ⑂ filter, swipe
  actions and long-press menus work as before.
- **Needs you** lists only what needs you, from every project, under each
  project's name: a **Needs you** section, then a **Ready to review** section,
  with the same rows the project's All card puts in those buckets, sessions
  included, in the same order. Projects with neither are left out, and
  **Other tasks** comes last. A task lists under the task that started it only
  when both list; otherwise it lists alone and names that task with a ↖ tag,
  also when the task that started it is Done. Rows take one line: the mark,
  the title and one tag on the right, which is the pull request, else the ↖
  task, else how many child tasks merged. The phone has no hover card, so a
  row keeps its second line only for a question or a failure, such as an
  agent error or a failed setup. With nothing to list, the segment says
  **Nothing needs you**; running and idle work stays in All. The switcher
  counts the rows the segment lists: **Needs you 4 · 3** shows the Needs you
  rows in yellow and the Ready to review rows in blue, counting each row by
  its own state, as the Mac's switcher does.
- **A critical task comes first.** While a task has the production-down mark
  (see [Production outage](tasks.md#production-outage-the-critical-level)),
  Home shows it in red under the switcher, above the cards, in both
  segments: **Critical · asks you** (or **recovery running**, or the
  stage's own word), the service that is down, the task, and since when. A
  tap shows the task. The task keeps its own row in its card, in the bucket
  its stage puts it in. The row stays until the mark clears.
- In **All**, a row's title keeps its room, as on the Mac: a parent's child
  progress sits on the row's second line, and a row's pull request chip gives
  way when the title would be cut short. A chip or tag takes the width of its
  text up to a cap, and the title takes the rest. In a one-line **Needs you**
  row, the status pill gives way before the title shortens, since the mark
  shows the same state.
- A row names its project only where its heading does not: in the Tasks tab's
  groups and in **Other tasks**, not in its own project's card or To ship
  lane. A long project name shortens in the middle, so the status line keeps
  its room. A pull request chip in a row has no link arrow, because the row
  opens the task or its session.
- At the accessibility text sizes, a row wraps its title and its status, and
  a chip or tag that does not fit beside the others takes a line of its own.
  The switcher does not grow past the largest standard size, and a session's
  task bar stops growing at the first accessibility size, as system bars do.
  The task bar drops its pull request chip before it shortens the stage.
- The **Tasks** tab lists every task by where it stands, as the Mac's Tasks
  view does, in the same order: **Needs you**, **Ready to review**,
  **Running** and **Idle**, then **To ship**, one lane per project with all
  of its merged tasks, then the **Done** count, with a line that says done tasks are listed in the
  Mac's Tasks view: the Mac sends the count, not the tasks. A family in Needs you whose members only wait for a
  review lists under Ready to review. A task with an open task space shows
  that task space's row. Any other task, such as one whose setup failed, opens
  its detail: the stage and why, the status line, the pull request, and the
  project. A task that waits for its workspace says to pick it on the Mac, in
  the Tasks view: no action on the phone picks one. The Mac sends that step
  as the task's `macStep`. As in Home, the tab says above its list when the connection is not
  live, with **Retry** while it reconnects, and shows what a task action
  started. Its navigation bar has the same **+** as Home: it opens
  [New Task](#creating-a-task), or the new-session sheet with an older Mac.

The Mac computes every stage, group and line, so both apps show the same
thing. It sends a `tasks` board in the session snapshot and advertises the
`tasks` capability. The phone shows the tab bar and switches to All | Needs
you only when a snapshot carries the board. An older Mac omits it, and the
phone keeps **All | Active** with no tab bar. When a live Mac does not
advertise `tasks`, the end of Home asks you to update Toastty on the Mac. An older phone ignores the board.
When the Mac turns its task system on or off while the phone is connected, the
tab bar shows or leaves. A session open in Home stays open, and its transcript
returns to the latest message.

Each task on the board also names the task that started it
(`parentTaskID` and `parentTaskTitle`), and a parent task carries its
`childProgress`: how many of its child tasks that are not archived have merged,
as the Mac's "2/3 merged" label shows. The parent's title travels with its ID
because a Done parent is not on the board. A To ship lane groups by project
root, so a client finds a project's To ship tasks by each task's
`projectWorkspaceID`. Each lane names every task that waits to ship
(`taskIDs`, newest merge first; the board lists each of them), and keeps
`recentTaskIDs`, its newest three, for older phones. An older Mac omits these
fields: the phone then shows no families and no child progress, and lists
only each lane's newest tasks.

#### Acting on tasks

A session that belongs to a task space shows a task bar under its title: the
task's stage, its pull request, and the same Merge control as the Mac's top
bar. A tap on the title opens the task's details in a half sheet: the full
title, the task's status mark with its stage and why, its project and path (a
tap copies the path), what only the Mac can do, then **Started by** with the
task that started it and **Child tasks** with the tasks it started. Open child
tasks come most urgent first, merged ones fold under a count, and archived
ones are left out. A tap on a task there opens it. Other sessions keep the
session details. The control has the Mac's states and ▼ menus:

| Control | When | Tap | ▼ menu |
| --- | --- | --- | --- |
| **Merge PR #N** | The pull request is open and GitHub reports no blocker | Asks, then merges | Archive Task… |
| **Open PR #N** | GitHub reports a blocker, such as failing checks | Opens the pull request | Merge PR #N, Archive Task… |
| **Merging PR #N…** | The agent checks, or Toastty waits for checks, merges, or cleans up | Nothing | Cancel Merge, while the agent checks or Toastty waits |
| **Complete Task** | No pull request, and the agent marked the work ready | Asks, then marks the task done and closes its task space | Archive… |
| **Cleanup Stopped · PR #N** | The cleanup after the merge stopped | Opens the menu | Clean Up, Keep As Is |
| **Done · PR #N** or **Done** | The task finished and its task space is still open | Opens the menu | Archive Task… |
| **Archive Task…** | Any other stage without a pull request | Opens the archive sheet | The task's other actions, such as Mark Done |

Unlike the Mac, the phone asks before it merges. Merge then starts the same
merge as the Mac's button: the task's agent checks the pull request and
merges it, unless `tasks.toml` says `merge = "direct"`. The ▼ menu also lists
each task action that the control does not offer itself, so the task bar
offers all of the task's actions. The task's detail and the task rows' context
menus offer the Mac's task actions too: **Mark
Done**, **Archive…**, **Cancel Merge**, **Clean Up**, **Keep As Is**,
**Retry**, and **Delete Task**. Mark Done and Delete ask first.

**Archive Task…** first asks the Mac what the archive would close and lose,
then shows it: whether the worktree has uncommitted changes, commits that are
not on the remote, and a switch to also close the pull request on GitHub.
The Mac keeps a branch whose commits are not on the remote. Uncommitted
changes, unsaved documents, and commits on no branch block the archive on the
phone; discarding or deleting them stays on the Mac, as does **Merge Without
Checks**.

Acting on tasks needs a native paired device with send access and its **Task
actions** switch on under **Paired Devices** in Remote Access settings. The
switch is on by default, also for devices paired before this feature: after
an update, every paired phone can merge, archive (which can also close the
pull request on GitHub) and delete tasks. To turn this off for one phone, open
Remote Access settings on the Mac and turn off **Task actions** in that
device's row under **Paired Devices**. The choice survives restarting the Mac
app.
Older versions omitted the saved setting when it was off, so those devices
adopt the new default after an upgrade. Turn it off again if needed.
Without it, the phone still shows the control, and the Mac refuses each
action with a message that names the switch.

The Mac decides everything. Each task in the board carries a `mergeControl`
(its kind, title, and menu) and an `actions` list, computed with the Mac's
own presentation code. The phone sends `POST /api/task.action` with the
action's name, a `clientRequestID`, and the pull request number it showed;
`POST /api/task.archive-check` reads the archive check. The Mac checks each
action against the task's current list again and refuses one it no longer
offers, or one for a different pull request, so a stale snapshot cannot act
on an old state. `answer_question`, a question card's answers, is on no
list: it carries the question's ID and the answers (`question`), and the Mac
checks that the task still waits for that question instead. A request body
holds at most 8 KB. A repeat of a request with the same `clientRequestID` within
ten minutes returns the first answer and runs nothing again. The Mac
advertises these routes with the `task_actions` capability. An older Mac
omits it, and the phone keeps the read-only detail.

#### Task alerts

When a task enters Needs you, the Mac sends one alert to each phone with
notifications on:

| Why | Alert |
| --- | --- |
| The agent ended its turn with `task needs-reply` | **<task> asks**, then the question |
| The pull request waits for review, or the agent marked work without one ready | **PR #N is ready for review** or **Ready for review**, then the task |
| An accepted merge stopped without merging | **Merge stopped**, then the task and its pull request |
| Setup or the move into a worktree failed | **Setup failed** or **Move to worktree failed**, then the task |
| The cleanup after a merge, archive or release stopped | **Cleanup stopped**, then the task |

The Mac decides from the same stages as the board. A stage counts after it
holds for 3 seconds, so a stage that flips back sends nothing. After a relaunch,
or when a phone first turns notifications on, tasks that already wait send
nothing. The session alerts still cover a finished turn and an approval.

A task alert replaces the Ready alert of the turn that caused it, so one event
sends one alert. The Mac holds a Ready alert from a task space for 8 seconds,
long enough for the stage to settle. A finished turn also asks GitHub about the
task's pull request; while that answer is outstanding, the alert stays held, up
to 75 seconds. If the task does not need you for a reason above in that time,
the Ready alert goes out. An approval alert goes out at once: an approval puts
the task in Needs you for a reason without a task alert.

When a Codex task waits for permission in its terminal, its session sends the
same **Needs approval** alert while you are away. Tap it to open the task. The
conversation points you to the task's Mac terminal, where you can answer.

Tapping a task alert opens the task's session while its task space is open,
and the task's detail otherwise. The app icon badge shows the yellow number on
Home's Needs you switcher: the sessions, task spaces and tasks that need you,
without those that only wait for your review.

A merge counts as stopped when Toastty records why its own merge stopped
(**⚠ merge stopped** on the task's row), or when the merge skill ends its turn
on a blocker. A merge you cancelled sends nothing.

The alert text leaves the Mac: the task's title, the agent's question, and the
pull request number. Error text from a failed setup, merge or cleanup stays on
the Mac; the task's detail on the phone shows it. Task alerts follow the same rules as session alerts: the Mac sends them
only while you are away from it, and drops a held Ready alert when you come back
during the hold. A task with the production-down mark is different; see
[Production-down alerts](#production-down-alerts).

Compatibility:

- The notification service needs a version with task alerts. An older one
  refuses them, and the Mac sends the session's Ready alert instead, as before.
- A phone that predates task alerts shows their text, but tapping one only
  opens the app. In the foreground, it does not show them.

#### Production-down alerts

While a task has the production-down mark (see
[Production outage](tasks.md#production-outage-the-critical-level)), its
alerts tell you that production is down. They go out at once, also while you
use the Mac, and at the iOS Time Sensitive level: a Focus that allows Time
Sensitive notifications shows them, and they skip the Scheduled Summary.

| When | Alert |
| --- | --- |
| The mark is set, or names another service | **Production down: <service>**, the task, then **The task is working on it.** (or what it does now) |
| The critical task starts to wait for you | **Production down: <service>**, the task, then **Asks you:** and the question, or **Waits for you.** This alert takes the place of the task's normal alert. |
| 10 minutes after the last one, while the task still waits for you | The same, starting **Still down after N min.** At most 3 times for each outage. |
| The mark clears while the task goes on | **Back up: <service>**, the task, then **Back up after N min.** At the normal level. |

The repeats stop when the task stops waiting for you (you answer, or the
coordinator's approval starts the recovery), when the mark clears, and when the
task is Done or archived. Reading the task on the Mac does not stop them. A
task that is Done or archived sends no **Back up**: that says nothing about the
service. **Back up** goes out only for an outage that sent an alert. After a
relaunch, a critical task that still waits for you sends a new alert, and its
repeats start over. The alerts of one task group together on the phone.

iOS shows a Time Sensitive alert through a Focus only when that Focus allows
Time Sensitive notifications (Settings › Focus › the Focus › Apps), and only
while Time Sensitive is on for Toastty (Settings › Notifications › Toastty).
When it is off for Toastty, the phone's Settings says so and links to iOS
Settings. A Time Sensitive alert does not ring through the silent switch.

The service name leaves the Mac with the alert, as task titles and questions do.

Compatibility:

- The notification service needs a version with production alerts. An older
  one refuses them, and the Mac sends the task's normal alert in place of one,
  also while you use the Mac. The mark alone, while the task works, then sends
  nothing.
- A phone build without the Time Sensitive entitlement shows the alert text at
  the normal level, so a Focus can hold it.

### The Coordinator tab

While the Mac runs the task system and has a coordinator (see
[The coordinator](tasks.md#the-coordinator)), the phone's tab bar reads
**Home | Coordinator | Tasks**. The tab is the phone's form of the Mac's dock:
it keeps the coordinator's chat one tap away from any list, and keeps its place
while you work in the other tabs. Until the coordinator's workspace exists,
the end of Home's **All** says that the coordinator starts on the Mac, with
**Open Coordinator** in the **Agent** menu.

**Save Coordinator history on this iPhone** is off by default in Settings.
Turn it on to see the last confirmed messages when you reopen the app after
leaving the Coordinator chat on screen. The saved page shows when the Mac
last confirmed it. You can scroll while the phone reconnects. When the Mac
confirms the chat, the live history takes its place.

The iPhone can keep readable text from up to 40 messages for up to 24 hours
after confirmation. While disconnected, it cannot see a change to access on
the Mac. Turn the setting off or unpair the phone to forget its saved page.
Opening the app from a link, notification, or shared draft opens that destination.

- **A red bar at the top while a task is critical.** It names each
  critical task, the service that is down and since when, and what the task
  does now, with **Open task**, which opens the task as its chip does. It
  stays until the production-down mark clears, as on the Mac.
- **The tab's own screen is the coordinator's chat**, the same conversation
  screen as any session, with its composer. Its title shows the golden Toasty,
  with steam while the coordinator works, and the name **Coordinator**; the
  line under it shows the status and the agent. The tab bar stays on this
  screen, because Back has nowhere to go. A task chip opens over the chat
  (see **Task chips** below). **Next** opens another session over the chat,
  which hides the bar as every session screen does. Back returns to the chat.
- **Task chips.** A link `[title](toastty://task/<id>)` in a chat, the
  user's message or the agent's, shows as a chip with the task's stage color,
  its current title and its pull request number. A spinner replaces the dot
  while the task's agent works, when the Mac shares its activity. This works
  for the tasks on the Mac's task board and for its 200 most recently active Done and archived
  tasks, which the phone reads apart (see the finished tasks below). A Done
  task's chip is green; an archived task's is gray, as the Mac marks it
  quiet. A tap opens the task's space as its row in Task Spaces opens it:
  a task space with exactly one session and no task spaces of its own opens
  that session's transcript; any other task space opens its screen. A task
  whose space the phone does not list, such as a Done or archived one, opens
  its detail sheet, which shows its stage and pull request; a finished task
  has no actions there. A link to a task that the Mac does not have, or to a
  finished task older than the 200, stays text, and so does a bare task ID.
  With a Mac from before this change, a link to a Done task whose task space
  closed, or to an archived task, stays text. The finished tasks never show
  in Home, the Tasks tab or the badges; the coordinator's mention list
  offers them (**Mention a task** below).
  In the coordinator's chat the session or task space opens over the chat,
  and Back returns to the chat with the tab bar. In another session's chat
  it opens in place of that conversation, so Back goes to the screen under
  it. A chip to the session already on screen does nothing.
- **Toastty's messages show as on the Mac.** In the coordinator's chat only,
  the phone reads the first line that Toastty writes on a message it types
  into the coordinator ("Who a message is from" in
  [The coordinator](tasks.md#the-coordinator)), as the Mac's coordinator
  chat does, with the same shared code. A digest folds to one
  line, such as "Toastty · 2 updates · 14:05", that opens to the digest. A
  message that `coordinator send` brought shows its sender and body in a
  card. A quick entry message shows your text without Toastty's first line,
  then your choices and its files. A reply shows a line with the
  time and opening of the coordinator's message it answers; a tap shows that
  message. Your answers to the coordinator's offers show as one line for
  each answer (see **Offer cards** below). The files stay on the Mac. When the Mac serves the images
  (`coordinator_attachment_images`, described below), an attached image shows
  as a thumbnail, and a tap opens it full screen; any other file shows by its
  name. With an older Mac, or without read access, the phone shows the names
  of all the files. Other sessions' chats show every message as it was typed.
- **One line for each turn's work.** As in the Mac's chat, the
  coordinator's tool calls and notes stay folded under one line, also while
  the turn runs, and that line alone shows that the coordinator works, with
  the turn's running time. For a turn that a digest started, the digest's
  line is that line, and a tap opens the digest and the work. When the turn
  ends, only the answer is new. Other sessions' chats show a running turn's
  work as it comes.
- **Quiet wake turns fold.** A wake turn that the coordinator marked quiet
  on the Mac (see [Quiet turns](tasks.md#quiet-turns)) folds whole under
  Toastty's line for its digest, as in the Mac's chat: no answer shows. A
  tap on the line opens the digest, the coordinator's work and its
  answer, and a second tap closes them. When a mark comes or goes while the
  chat is open, for example at the end of the turn, the turn folds or opens
  where it is, without a reload. Quiet turns in a row show as one line,
  such as "Toastty · 3 quiet checks · 1:40 – 2:01 PM", that a tap opens
  into their own lines, as in the Mac's chat. With an older Mac, which does
  not share the marks, the answers of quiet turns show, as before, and no
  turns join.
- **Waiting messages.** The chat lists every message that waits for the
  coordinator, as one list in the order Toastty types them: first the
  messages this phone queued in the chat, then the coordinator's own
  waiting messages from the Mac's chat, quick entry on the Mac or on the
  phone, and `toastty coordinator send`. A message from another sender
  shows "From" and the sender, a reply its quote, and files their names and
  count; the files stay on the Mac. After a Stop, from the phone or the Mac,
  the messages that it holds show as paused. **Resume** (or **Resume all N**
  for several messages) on the first paused row lets them all go, the phone's
  first. **Remove** takes a message out of whichever queue holds it, with
  its files. The coordinator's own messages have no Edit on the phone:
  remove one and write it again. A
  phone without send access, or a coordinator session whose remote input is
  off on the Mac, sees the list without Resume and Remove. With an older Mac,
  the chat lists only the phone's queued messages, as before.
- **Copy and Reply.** As in the Mac's coordinator chat, Copy is under your
  messages and the coordinator's, and Reply is under the coordinator's. A
  phone has no pointer, so both always show. Copy shows a check mark for a
  moment. A long message has them once, under its end, and Copy takes the
  whole message. Reply shows the message it answers above the field, with
  ✕ to remove it, and the field takes the keyboard; a second Reply replaces
  the first. Send sends a reply in the Mac's format (see "Reply" in
  [The coordinator's chat](tasks.md#the-coordinators-chat)), with your
  files, and steers or queues as any message does. The bubble shows your
  text under the quote, on the phone and on the Mac, also while it waits.
  **Edit** on a waiting reply brings it back as a reply. A message that
  starts with Toastty's line for another sender cannot become a reply.
  Digests, senders' lines and other sessions' chats have neither button.
- **Offer cards.** The coordinator's offers show as cards, as in the Mac's
  chat (see [Offer cards](tasks.md#offer-cards)), with the same shared code.
  A tap on an offer's line opens what the offer is. **Yes** and **Skip**
  choose your answer, and **Send answers** sends your answers as one message
  in the Mac's format, apart from the field: the message you are writing and
  its reply stay. The answers steer or queue as a message from the field
  would now, by the composer's **Steer** or **Queue** choice. **Ask…** makes
  the message in the field a reply to that offer, and the field takes the
  keyboard. A card shows your answer from the tap, also while its message
  sends or waits in the phone's queue; **Remove** on that waiting message,
  or a send that fails, gives the card its buttons back. Answers that wait
  in the coordinator's own queue on the Mac, such as those sent from the
  Mac's chat, show on the phone's cards when the coordinator has them. Other
  sessions' chats show an offers block as its text.
- **Review cards.** A task that the coordinator brings for review shows as
  a card, as in the Mac's chat (see
  [Review cards](tasks.md#review-cards)). The card reads the task from the
  Mac's task board. **Merge PR**, or **Complete Task** for a task with no
  pull request, shows while the task's control offers it and the phone may
  act on tasks; it asks first, as the task bar does, and the Mac checks the
  task and its pull request again. A tap on the task's chip opens the task,
  and **Reply** replies to the message. The message's Copy shows in the
  last card's corner.
  The Mac shares the state of the pull request's checks with the task;
  an older Mac does not, and the card then shows no checks.
- **Stopped and released cards, and notes.**
  As in the Mac's chat (see
  [Stopped cards, released cards and notes](tasks.md#stopped-and-released-cards)).
  Retry and Clean Up run as in the task's menu; Archive opens the archive
  sheet. A stop that waits in the agent's terminal has no button on the
  phone; the card says "Answer in the task's terminal on your Mac." (or,
  for an agent error, that the error is in that terminal). The Mac shares why a task needs you (`attention`) and a release
  task's tags (`release`) with each task; with an older Mac, a stopped card
  shows as one line and a released card as a plain box.
- <a id="waiting-cards"></a>**Cards that wait for you.** Each of the
  coordinator's cards that waits is one row above the message field, as on the
  Mac (see [Cards that wait for you](tasks.md#waiting-cards)), also when the
  phone has not loaded its message. A tap on the row opens the card above it,
  and a tap on the same place closes it. An answered card stays for a moment.
  A row leaves after any action on its card, as on the Mac: a reply sent from
  the phone or from the Mac ends it on both. The Mac's list of messages with
  cards (`/api/coordinator.card_messages`) names, in each message's optional
  `repliedCardIDs`, the cards that got a reply, read from the whole
  conversation and from the messages that wait on the Mac; an older phone
  ignores the field. While the keyboard is up, the rows are one line that says how many cards
  wait; a tap on it shows the rows. Drag the bar above the rows for more or
  less; the phone keeps that height for itself. A task's permission request
  has no row here: answer it on the Mac.
- **Question cards.** A task's question shows as a card, as in the
  Mac's chat (see [Question cards](tasks.md#question-cards)). A card without
  choices has **Reply**, for an answer in your own words. Otherwise, tap a row
  to choose, then **Send answers**: the phone asks the Mac to run the task
  action `answer_question` with the question's ID, the card's ID and each
  answer's words, and the Mac checks that the task still waits for that
  question before it types the answer into the task. The phone does not ask
  first: the tap is the answer. The task's summary carries its open question
  (`question`) and how its latest questions ended (`questionAnswers`), also
  in the list of finished tasks, so the card closes on the phone as on the
  Mac. An older Mac sends neither, and the card then shows "No longer waits
  for this answer".
- **Mention a task.** As in the Mac's coordinator chat, type `@` at the
  start of the field, or after a space, an opening bracket or a quote, or
  choose **Mention a Task** in the paperclip menu, and a list of your tasks
  opens above the composer. It uses the Mac's rules: the tasks that are not
  archived, by stage (Needs you, Working, Idle, To ship), then the done tasks
  of the last 14 days, at most 50. Type to search: words match the title and
  the project's name, and `#331` or `331` matches the pull request number; a
  search also finds older done and archived tasks. The done and archived
  tasks are those on the Mac's task board and its 200 most recently active
  Done and archived tasks (see the finished tasks below); a task in both
  shows once, as the board lists it. A search for a finished task older than
  the 200 finds nothing on the phone unless the board lists it, although the
  Mac's search finds it.
  With a Mac from before `doneAt`, its finished tasks show only for a
  search. About four rows show, and the list scrolls. A tap puts the task in
  the field as one word, `@` and its title in the accent color; one Delete
  removes the whole word, and the caret does not stop inside it. The list closes when the caret leaves the search,
  the `@` is deleted, a space ends a search that matches nothing, the field
  loses the keyboard, or you tap the chat above it. The message holds the
  task's link, `[title](toastty://task/<task-id>)`, as the Mac sends it, and
  the chat shows it as a chip. A saved draft, and a waiting message that
  **Edit** puts back, show their mentions as words again. Copy gives the
  link, and a pasted link to a task shows as its mention. VoiceOver reads a
  mention as "mention" and the title. A task space without a task record
  cannot be mentioned, and other sessions' fields have no mentions.
- **The New line.** A red-orange **New** line marks the first message from
  the coordinator that you have not read, on the Mac or on the phone, and the
  chat opens at it. While you scroll up, **Jump to latest** reads "N new". It
  follows the Mac chat's rules: your own messages and wake turns that the
  coordinator marked quiet on the Mac are not new, the line is placed when you
  come to the chat (the Coordinator tab, Back from a session over the chat, or
  the app back in the foreground) and stays while you read, and a message you
  send removes it. What arrives while the chat is on screen and the app is
  active is read. The phone sends its reads to the Mac about a second after
  they happen, and when you leave the chat or the app, so a message you read on
  the phone shows no line when you come back to the Mac's chat, and the other
  way round.
- **Steer and Stop.** While the coordinator works, Send steers into its turn
  by default, as the Mac chat's Send does, and **Queue** is the other choice
  (see [Queue, steer, and stop](#queue-steer-and-stop-while-the-agent-works)).
  A message the phone queues waits in the phone's own queue, which the Mac
  types before the coordinator's waiting messages. If Toastty on the Mac
  quits, or the coordinator's agent ends, before the coordinator took it,
  the Mac holds the message with the "Not sent" warning, under the phone's
  own ID. The phone shows that held row once the coordinator's conversation
  runs again: **Resume** sends it, and **Remove** deletes it. **Stop** holds the
  coordinator's waiting messages too.
- **Not on the phone yet.** Edit and Steer now on the coordinator's own
  waiting messages, and Send next on one paused row, stay on the Mac's chat.
- **The tab's icon is Toasty's outline.** While another tab shows, its badge
  says what the coordinator waits for, from its session's status, as the
  Mac's coordinator row marks it: **New** for output you have not read, **!**
  for an approval, and **Error** for an error. A working or quiet coordinator
  has no badge, and the badge leaves while the tab shows. The system draws
  every badge in red, so the text tells them apart.
- **Not running.** When the coordinator's agent does not run or is still
  starting, the tab shows Toasty and says that the coordinator is not running
  and that it starts on the Mac (**Open Coordinator** in the Agent menu). The
  phone cannot start it. The chat shows when the agent runs, and no "no longer
  available" banner shows when it stops.
- **Not a project.** As in the Mac sidebar, the coordinator's workspace has no
  card in Home, its session counts in neither Needs you number, the app badge
  or **Next**, and a new session does not start in its workspace.
- **Notifications and links.** An alert or a `conversation` link for the
  coordinator's session, or a `workspace` link for its workspace, opens the
  tab's chat, and closes any screen pushed over it. Every other alert and link
  opens in Home.

The Mac marks the coordinator's workspace in the session snapshot with
`isCoordinator: true` on its `RemoteWorkspaceSummary`, and sends the field only
for that workspace. While the coordinator's agent runs, the same workspace
names its session in `coordinatorConversationID`: another agent can run in the
coordinator's workspace, and the transcript of an agent that exited stays
listed, so the phone takes the coordinator's session only from this field.
Without it the tab says that the coordinator is not running. Other sessions in
that workspace do not show on the phone, as the Mac's sidebar does not list
them. No capability is needed. The phone sets the workspace apart only when
the snapshot also carries the task board: without a board the phone has no tab
bar and lists the coordinator's workspace as an ordinary one, as it does for an
older Mac that sends no mark. An older phone ignores both fields and lists the
workspace as before.

The coordinator's chat has one read point on the Mac, which the Mac's chat and
paired phones share. It names the newest row read by the row's transcript
event (`ConversationEvent.eventID`), which the Mac's chat and the phone read
from the same conversation, with the row's time from the transcript. The event
decides which rows are read; the time only orders rows that a reader does not
have, such as one older than the rows it loaded. A runtime event's `rt:` identity
does not survive a Mac relaunch, so a read point at such a row keeps only its
time. A time alone would not do: the wire carries times with milliseconds, and
a time that a device decoded can encode one millisecond earlier, so the Mac
would show the read row as new. The Mac saves the read point in user defaults:
`toastty.coordinator.chatReadThrough` keeps the time, as before this change,
and `toastty.coordinator.chatReadThroughEvent` the event with the time it
belongs to. A read point saved by an older Toastty, or moved by one since,
counts by its time until the next read.

A Mac with the coordinator advertises the `coordinator_chat_read` capability.
It sends the read point on the coordinator's workspace in `coordinatorChatRead`
(`eventID`, absent for a time-only read point, and `timestamp`), and takes a
device's read with `POST /api/coordinator.chat.read`: the coordinator's
`conversationID` and the `eventID` of the newest row the device showed. The
route needs a paired device's read access only, as showing the chat does. The
Mac finds that event in its own conversation and moves the read point to it,
only forward. The answer's `result` is `moved`, `already_read`,
`event_not_found` (the Mac's conversation no longer has the event, for example
after a relaunch), or `no_coordinator` (no coordinator workspace, or the
conversation is not its chat). The existing `conversation_read_acknowledgement`
route still clears the session's unread mark, which the tab's badge follows; it
carries no row and needs the transcript's live edge on screen, so it does not
move the chat's read point. With an older Mac, the phone shows no New line and
sends no reads. An older phone ignores the field.

Only the Mac knows which wake turns are quiet, so it shares them. It names
each quiet turn by its digest's key (`CoordinatorWakeState.digestKey`): the
SHA-256, in hex, of the digest's text without leading and trailing white
space. The Mac keeps these keys with the wake state, at most 200, and its own
chat folds by them. The phone computes the same key
(`CoordinatorChatTranscript.digestKey`, in the shared conversation code) from
the text of the digest's user message, which it reads from the same
conversation as the Mac's chat: JSON carries the text exactly, so the keys
match without a lookup of transcript events, and a mark that comes before the
Mac has read the digest from the transcript still matches when the digest
arrives. The wire models stay Foundation-only, so each side hashes for itself.

200 keys are too large to send with every session snapshot, so a Mac with the
coordinator advertises the `coordinator_quiet_digests` capability and sends
only `coordinatorQuietDigestsRevision` on the coordinator's workspace: the
first 16 hex digits of the SHA-256 of the keys, one per line. The same keys
give the same revision, also after a Mac relaunch. When a mark comes or goes,
the revision changes and the Mac sends a new session list at once. A device
reads the keys with `GET /api/coordinator.quiet_digests`, which answers
`protocolVersion`, `revision` and `keys` (oldest first, empty without a
coordinator) and needs a paired device's read access only. The phone reads
them when a snapshot names a revision it does not have, one read at a time; a
read that fails is tried again with the next snapshot. With an older Mac, which
sends neither, quiet turns show open, and the New line counts their replies.
An older phone ignores the field.

A link to a task in any chat shows as a chip while the phone knows the task
(**Task chips** above). The task board lists only the tasks that are not
finished and the finished tasks whose task space is open, so the Mac also
shares its 200 most recently active Done and archived tasks. Months of
finished tasks are too large for every session snapshot, so the board carries
only `finishedTasksRevision`: the first 16 hex digits of the SHA-256 of the
list as the wire encodes it. The same tasks give the same revision, also after
a Mac relaunch; a new title, stage or pull request state gives a new one, and
the Mac sends a new session list at once. A device reads the list with
`GET /api/task.finished`, which needs native Bearer authentication and read
scope, as the board does, and answers `protocolVersion`, `revision` and
`tasks`, the most recently active first. Each task has `id`, `title`, `group`
(`done` or `archived`), `stageTitle`, `stageReason`, `statusLine`,
`projectTitle` (the project workspace's title while it is open, else the
project folder's name, as the board sends it), `pullRequest` with its
number, URL and state, and `doneAt`: when the task finished, as the Mac's
mention list reads it, which is the record's done time, else the task's latest
change. The phone's mention list shows a Done task before a search when its
`doneAt` is in the last 14 days. It has no path, no message text and no
action. A task whose task space is still open is in the list and on the
board; the phone uses the board's. The phone reads the list when a snapshot names a revision it does not
have, one read at a time, as for the quiet digests; a read that fails is tried
again with the next snapshot. It reads a task it cannot read, such as one in a
later group, as absent, and a pull request it cannot read as none. No
capability advertises the route: the revision on the board says the Mac
serves it. An older Mac sends no revision, and the phone draws no chip for a
finished task. An older phone ignores the field, and `doneAt` too. A Mac from
before `doneAt` omits it, and the phone shows that Mac's finished tasks in the
mention list only for a search; a `doneAt` the phone cannot read reads as
none and keeps the task. When a Mac first sends `doneAt`, the revision changes
once, so each phone reads the list once more.

A card of the coordinator can wait for longer than the part of the chat that a
phone loads, so the Mac shares the messages with cards that can still wait: an
agent's message with a review, stopped or question card for a task that is
neither merged, done nor archived, the newest 200. The session snapshot carries
only `coordinatorCardMessagesRevision` on the coordinator's workspace: the first
16 hex digits of the SHA-256 of the conversation's ID, the projection's run and
generation, and the messages' sequences, one per line. A device reads the
messages with `GET /api/coordinator.card_messages`, which needs native Bearer
authentication and read scope, as showing the chat does, and answers
`protocolVersion`, `revision`, `conversationID`, `projectionRunID`,
`projectionGeneration` and `messages`, oldest first, each with `sequence`,
`timestamp` and `text`. A message is the event of that sequence in the same
projection, so **Show in chat** can load and scroll to it. The message says only
what the coordinator wrote: whether a card waits, and its buttons, come from the
task board. The phone adds the cards of the messages that it has loaded, which
can be newer than the list. The Mac names no revision while it reads the
coordinator's transcript, as after its relaunch, and answers `404` to a read
then: the phone keeps the list that it has. No capability advertises the route.
With an older Mac, which names no revision, the rows show the cards of the
loaded messages. An older phone ignores the field.

The coordinator has two queues. Its conversation's send queue holds what a
device's chat queued and is part of `inputControl`, at most 5 messages. The
coordinator's own queue holds every other message for it, at most 50: the
Mac chat's, quick entry's, `coordinator send`'s and a device's
`coordinator.send`. That text is not sent yet, and the session list goes to
browsers too, so a Mac with the coordinator advertises `coordinator_queue`
and sends only `coordinatorQueueRevision` on the coordinator's workspace: the
first 16 hex digits of the SHA-256 of the live conversation's ID, the held
set's token and each entry's ID, hold and interrupted mark. A device reads the queue with
`GET /api/coordinator.queue`, which needs native Bearer authentication and
read scope, as showing the chat does, and answers `protocolVersion`,
`revision`, `conversationID`, `heldSetToken` and `entries`: the held
entries, then the waiting ones, each with `id`, `text` (the Mac chat's
display text, at most 2,000 characters, `isTextShortened` when cut),
`sender` for a message that `coordinator send` brought, `quote` and
`quoteTime` for a reply, `fileNames`, `isHeld`, and `typingWasInterrupted`
(sent only when true) for the held message that Toastty was typing when it
quit. It never sends a path. The
phone reads it when a snapshot names a revision it does not have, as for the
quiet digests, and after a reconnect. The phone shows a warning on the
interrupted message's row, as the Mac chat does above its composer: the
coordinator may have the message already. An older Mac sends no mark, and
an older phone ignores it.

A Stop from any app holds both queues: the conversation's queue pauses and
the coordinator's waiting entries are set aside. Each Stop, and each relaunch
that restores set-aside entries, makes a new held-set token. The answer
carries it while anything is held in either queue. Two new actions on
`POST /api/conversation.queue.update` change the coordinator's queue, on its
live conversation only: `coordinator_remove` names an entry by
`clientRequestID` and deletes the attachment folders that the entry owns:
the one that Toastty made for its files, and those of the copies it carried
over from an Edit, never a folder that its text or its ID names. The Mac saves its queue without the entry
first; when that fails, the entry and its files stay and the answer is
`failed`, which the phone shows on the row. An older phone cannot decode
`failed`, so it treats the request as failed and keeps the row, which the
Mac still lists. `coordinator_resume` presents
`heldSetToken` and lets go everything held in both queues, the conversation's
queue first. A token of an earlier Stop answers `stale` and changes nothing,
so a late Resume never lets a later Stop's messages go; a second Resume for
the same Stop, or a Remove of a message that left, answers `unchanged`. The
actions need send scope, and the coordinator's session must take writes from
devices (`session_writes_disabled` otherwise). An older Mac cannot decode the
new action values and refuses the request; an older phone ignores the
revision and keeps its own Resume, which still lets only the conversation's
queue go. The Mac's chat is unchanged. A relaunch keeps the user's own
set-aside messages under a new token and drops the conversation's queue and
`coordinator send` entries, as before.

The phone's coordinator chat shows the images attached to a user message as
thumbnails in the bubble, in the Mac chat's order and 200 × 120 point box, and
any other file as its name chip. The files stay on the Mac: a Mac with the
coordinator advertises `coordinator_attachment_images` and serves each image
with `POST /api/coordinator.attachment_image.get`. The request names the
coordinator's `conversationID`, the user message's `eventID`, the file's
`attachmentIndex` in the message's list of files, and `size`: `thumbnail`
(at most 600 pixels on the long side) or `full` (at most 4096). It never names
a path. The Mac finds the path in its own copy of that user message: for a
message that a device sent with files, in the message's `attachmentPaths`
(below); for any other, in its text, with the parser its own chat uses
(`CoordinatorMessageHeader.displayParts(of:)`). It serves the file only when the file is one that Toastty stored as an
attachment, inside the coordinator's `attachments` folder (where the Mac copies
the files the user attaches) or the gateway's store of files that devices send,
has an image's extension, is a regular file at
that path with no symbolic link in it (the macOS `/tmp`, `/var` and `/etc`
aliases excepted), is at most 64 MB and 100 million pixels, and decodes as an
image. The answer is a new JPEG, or a PNG for an image with transparency, made
from the decoded pixels, with `mimeType`, base64 `data`, `pixelWidth` and
`pixelHeight`; the file's own bytes and metadata never leave the Mac. A refusal
answers `error` with the preview error kinds: `denied` (another conversation, a
message that is not a user message, an index past the message's files, a
symbolic link, or a device without read access), `missing` (the message or
the file is gone), `unsupported` (not an image), `tooLarge`, or `busy` (the
Mac's preview reads are all in use). The route needs read access only, as
showing the chat does. Because the route reads only Toastty's attachment
folders, a path that a sender types into a message's list of files cannot reach
any other file on the Mac, and a message that another sender brought, such as
`toastty task send`, lists no files.

When the Mac matches a device's send with files to the agent's transcript, it
shows the message as the device's text with an `[Attachment: name]` line for
each file, and it keeps the paths of the stored files in the user message's
`attachmentPaths`, in the same order. A chat that shows the files themselves,
the Mac's coordinator chat and the phone's with a Mac that serves images, uses
those paths in place of the lines; an older phone ignores the field and shows
the lines, as before.

The phone fetches a thumbnail only while its box is on screen, a few at a
time, keeps the thumbnails in memory, asks once for an image that two views need at
once, and stops a fetch when no view waits for it any more. A box keeps its size while it loads ("Loading…") and when
the image cannot be had (its name, as on the Mac): the Mac keeps files sent
from the phone for 7 days, and a file attached on the Mac can move. A failed
fetch is tried again when the box shows again. A tap on a thumbnail opens the
image full screen, with pinch and double-tap to zoom; Done, or a swipe down
while the image fits the screen, closes it. With an older Mac the phone names
the files in the bubble's text, as before. Task-session chats name the files
too.

### Starting a session

Tap **+** on a workspace screen to start a new agent session. On the Home
screen, **+** opens [New Task](#creating-a-task) instead when the Mac can
create tasks; with an older Mac it starts a session as described here. Choose
the workspace, the agent, optionally a model and an effort
level, and write the first message or attach photos or files. Use **Attach** in
the first-message field to choose **Photo Library**, **Take Photo**, or
**Choose File**. Review or remove the selected files, then tap **Start**.
Message text is optional when files are attached. The same file types and
limits described in [Photos and files from iOS](#photos-and-files-from-ios) apply.
Selection alone does not upload anything.

The Mac saves private copies and includes their local paths in the agent's
first message. Files stay in the form after a refused or unanswered start,
including when you change workspaces. **Cancel** discards this unsent draft.
The draft is held in memory and is lost if the sheet closes or the app exits.
The first message, including the Mac's saved file paths, must fit within 64 KiB.
If a long message is refused, shorten it and try again. Accepted or uncertain
starts keep the same seven-day file retention and storage quota as replies.

The Mac opens a new tab in that workspace with a plain terminal, starts the
agent there with your message, and leaves the tab you are looking at and your
keyboard focus where they were. When the agent later exits cleanly, the Mac
closes that tab again, unless you are looking at it or it is its workspace's
only tab; see Closing sessions in [Running agents](running-agents.md). The
session then appears in the phone's list and opens. If it has not appeared after 10 seconds, the sheet closes with a
notice, and you open the session from the list when it arrives.

- **Workspace.** The menu lists every top-level workspace in Home order. From
  a workspace screen it starts on that workspace, and a task space stays in the
  list under its parent. From Home it starts on the workspace of the last
  session started from this phone, or on Home's first workspace when the Mac no
  longer lists that one. Changing the workspace keeps your message and reloads
  the agents and directory for the new workspace.
- **Directory.** The session starts in the directory of the workspace's first
  terminal, which the sheet shows. The phone never sends a path, a command, or
  environment values. A workspace with no terminal directory cannot start a
  session from the phone.
- **Agents.** The sheet lists the profiles from `~/.toastty/agents.toml` whose
  sessions the phone can show: Codex, Claude Code, OpenCode, MiMo Code, Pi, and Cursor.
  With no profile in that file, it lists those built-in agents that are
  installed on the Mac.
  A profile whose command is not installed, or that cannot take a first message
  on its command line, is listed struck through and cannot be chosen. Tap it
  to see the reason.
- **Model.** "Profile default" sends no model. The other choices are models
  your sessions of that agent report now, models you chose before on this
  phone, and **Other…** for typing a model ID. The agent's own CLI decides
  whether the model is valid.
- **Effort.** The Mac supplies the values each agent accepts. The picker is
  hidden for agents with no effort setting.
- **Permission.** Each native device has a **Start sessions** switch under
  **Paired Devices** in Remote Access settings. It is on by default, also for
  devices paired before this feature. Starting also needs send access, because
  the first message is a send.
- **Retries.** If the phone does not get an answer, **Start** sends the same
  request again, and the Mac returns the session it already started instead of
  starting another. The Mac remembers a started request for 10 minutes and
  until Toastty quits. Changing the workspace, message, attachments, agent, model, or
  effort makes a new request. You cannot cancel the sheet while the Mac is
  starting a session.

Starting needs updates on both sides. The Mac advertises the `session_start`
capability for `POST /api/session.start.options` and `POST /api/session.start`.
Start options also report `supportsAttachments`. When it is true, the phone
uses the native-only `POST /api/session.start-with-attachments` route. Older
Macs still accept text-only starts and show an update hint for attachments.
The upload requires send access, the **Start sessions** permission, and a
`Content-Length` header. The encoded request is limited to 12 MiB.
An older Mac does not, so the phone hides **+**. If you turn **Start sessions**
off and then run an older Toastty build on the Mac, that build does not know
the switch: it rewrites the device record without it, and the switch is on
again when you return to a newer build.

### Creating a task

Tap **+** on the Home screen, or in the **Tasks** tab's navigation bar, to
create a [task](tasks.md), as the Mac's quick entry panel does. Write the task, attach photos or files with **Attach**, and
tap **Create**. The Mac saves the task at once and runs its setup: it makes
the task space and starts the agent there. The sheet closes when the Mac has
saved the task. On the Mac the task appears at once; on the phone it appears
when its task space does.

- **Workspace** lists the Mac's open top-level workspaces. It starts on the
  workspace of the last quick entry task, as on the Mac.
- **Agent** sets the agent, model and effort together. Each agent has its own
  menu of models and efforts, with **Other…** for typing a model ID.
  **Frequent** shows the Mac's Frequent presets, or the `[defaults]` preset
  from `tasks.toml` before the first task. The Agent pill starts on the Mac's
  last quick entry preset. A task created from the phone counts toward
  Frequent and becomes the last quick entry workspace and preset on the Mac.
  Only agents whose sessions the phone can show are offered.
- **Text** is required, because the task's title comes from it. The same file
  types and limits as [Photos and files from iOS](#photos-and-files-from-ios)
  apply. The Mac copies the files into the task and deletes the uploads.
- **Permission.** Creating a task starts an agent, so it uses the device's
  **Start sessions** switch and send access, as starting a session does.
- **Retries.** If the phone does not get an answer, **Create** sends the same
  request again. The Mac stores the request ID with the task and returns that
  task instead of creating another, for as long as the task exists. Changing
  the task, its files, the workspace, or the agent makes a new request.

Task creation needs updates on both sides. The Mac advertises the
`task_create` capability for `POST /api/task.create.options` and
`POST /api/task.create`. With files attached, the phone uses the native-only
`POST /api/task.create-with-attachments` route, with the same upload checks
and 12 MiB limit as a session start. With an older Mac, **+** on Home starts a
session and shared content opens the new-session sheet. The Mac records the
task's source as Toastty Mobile; a Toastty build from before this change shows
it as created from the CLI.

#### To the coordinator

While the Mac has a coordinator (see
[Quick entry with the coordinator](tasks.md#quick-entry-with-the-coordinator)),
**+** opens the same sheet with the title **To Coordinator**, as the Mac's
quick entry panel has the label **To coordinator**. **Send** is the main
action: the Mac sends your text to the coordinator as a quick entry message,
and the coordinator chooses the project and the agent, asks you when it is
not sure, and creates the task.

- **Workspace and Agent start as Auto.** Auto leaves the choice to the
  coordinator. A value that you set goes with the message as your choice, and
  the first row of each menu sets the pill back to Auto. **Model** and
  **Effort** show after you choose an agent, and start on **Default**. A
  **Frequent** preset sets all three.
- **No project hint.** The Mac's panel also names the project that is selected
  in Toastty as a hint. The phone sends none: the sheet opens from Home or the
  Tasks tab, which show every project, and the Mac's selection says where you
  last worked on the Mac, not what you look at on the phone. Set Workspace to
  name a project.
- **Create** takes the place of **Send** once you set both Workspace and
  Agent: the coordinator has nothing left to choose, so the sheet, now titled
  **New Task**, makes the task directly, as it does without a coordinator. A
  line under the pills names the project and agent. Set either pill back to
  Auto and the action is **Send** again. A value you did not choose is never
  used for a create.
- **The message waits on the Mac** until the coordinator's prompt takes it,
  and never goes into a running turn, as for quick entry on the Mac. When the
  coordinator is not running or is starting, the sheet says so before you
  send. After a send, Home or the Tasks tab says **Sent to the coordinator**,
  or why the message waits, for example **Waits on your Mac: the coordinator
  is working**.
- **Files** follow the limits above. The Mac copies them into the
  coordinator's folder, with the names you gave them cleaned as on the Mac,
  and the message ends with their paths. The Mac deletes the uploads.
- **Permission** is the same as for creating a task: the coordinator makes a
  task from the message.
- **Retries.** If the phone does not get an answer, **Send** sends the same
  request again, and the Mac answers with the first result and sends nothing
  new. The Mac remembers each answer until it quits. After a relaunch, it
  finds a message that still waits by its ID, and a message with files by
  their copies; a message without files that the coordinator already took
  before the quit can be sent a second time.

The Mac advertises the `coordinator_send` capability for
`POST /api/coordinator.send`, and the native-only
`POST /api/coordinator.send-with-attachments` route with the task create
upload checks. While the Mac has a coordinator, the task create options carry
`coordinator` with the agent's state (`running`, `starting` or
`not_running`) and the number of waiting messages. The answer's `status` is
`sent`, `waiting` with a `reason` (`not_running`, `starting`, `working`,
`user_draft`, `prompt_not_open`, `not_saved`), or `rejected` with a `reason`,
such as `no_coordinator` when the Mac has no coordinator workspace now. The
sheet then shows the error and turns back into the New Task sheet. With an
older Mac, or with no coordinator, the sheet is as described above.

### Share to Toastty from other apps

In Photos, Safari, Files, or any app with a share sheet, tap **Share**, then
**Toastty**. Toastty opens the New Task sheet filled in, or the new-session
sheet when the Mac cannot create tasks. While the Mac has a coordinator, the
sheet sends to it ([To the coordinator](#to-the-coordinator)). Images, PDFs, and supported text files
become attachments. A link becomes the page title and URL in the text, and
shared text goes in the text as is. A new-session sheet starts on the same
workspace as **+** on Home. Check the workspace and agent, then tap **Create**
or **Start** as usual. Nothing goes to the Mac until you do.

The share applies the same limits as the attachment picker: up to four files,
8 MiB in total, with photos resized and re-encoded as JPEG. When you share more,
Toastty keeps what fits and the sheet says how many items it left out. Shared
content waits on the phone in Toastty's App Group container. The app deletes it
when the sheet opens, and deletes unopened content after 30 minutes.

The sheet waits when it cannot open right away: while another New Task or
new-session sheet is open, before the Mac connects, or while the phone is not paired. It
opens when that ends, or the next time you open Toastty within 30 minutes. If
iOS does not let the share open Toastty, the share sheet says so; open Toastty
yourself. A notification you tap goes first, and the shared sheet waits for
the next time you open Toastty.

Toastty Mobile reconnects automatically after transient network loss and
reloads from Toastty's current snapshots when it detects an event gap. For a
brief app switch, it requests up to 10 seconds of background time to preserve
a live connection. iOS can end that time early. On return, sends stay disabled
until Toastty verifies the retained connection or reconnects. Keep Toastty
running and Remote Access enabled; Tailscale Serve alone cannot reach a stopped
local gateway.

## Workspace panels and file previews

Open a workspace in Toastty Mobile to see its sessions first, followed by
**Task Spaces** when present, then **Open Panels**.
The list includes the right-side panels from every desktop tab in that
workspace, including tabs that are not selected and panels in a hidden
sidebar. Each row identifies its owning desktop tab. Panels are ordered by
their latest known opening or update time, with a relative age beside the
title. The list initially shows four panels; use **Show more** to see the rest
and **Show less** to collapse it. Under **All**, workspaces containing open
panels remain available even when they have no sessions. **Active** lists only
workspaces with a working, ready, needs-approval, or error session, and ends
with a count of the idle sessions it hides. Closed panels are not a document
history.

Tap a panel to open a full page, then use Back to return to the workspace.
Local file links in conversations open preview sheets. Explicit line references reveal the
requested line. Previews use the saved file on the Mac; unsaved edits in a
desktop document editor are not transferred. The source viewer supports the
same text, Markdown source, code, and configuration formats as the desktop
viewer. Local HTML opens as a rendered browser preview with its permitted
supporting assets.

Scratchpads initially fit the screen width and start at the top. Scroll down
through tall content, pinch to zoom, pan to explore, and use **Fit** to return
to the width-fitted view at the top. Existing buttons and
other interactions inside a Scratchpad remain usable. Viewing a panel on the
phone does not focus or close its desktop panel, and the phone's zoom and
scroll position are independent. Close the sheet or return to the workspace,
then open the preview again to load current content from the Mac.

Use the **Panels** button in the chat header to open a panel from the
session's workspace in a sheet. Its menu lists the same panels, in the same
order and with the same titles, as the workspace page. A Scratchpad linked to
the session that is open in another workspace follows, under that workspace's
name. With only one panel, the button opens it directly. Close the sheet to
return to your chat; an unfinished message draft is preserved.
From a Scratchpad opened through the workspace list, use **Session** to open
the linked chat. Back returns to the Scratchpad, then to the workspace.
These links follow the exact live session association on the Mac. Standalone
Scratchpads and ended sessions do not gain inferred links to other sessions.

A card in the coordinator's chat shows its task's Scratchpads (see
[Scratchpads on a card](tasks.md#card-scratchpads)). A tap opens one in a
sheet over the chat, also after the task's space closed. The phone names the
task and the Scratchpad, and the Mac reads it only while the task's record
lists it, with the same limits as a Scratchpad panel.

Recency combines the desktop's recent panel activity with saved file
modification times. The desktop retains a limited history, so older panels
may have no known time; those appear after dated panels without an age label.
Panels showing the same file or website can share its activity time.

Local-file panels whose files are confirmed missing are omitted from the
mobile list. This does not close their desktop tabs or retarget them to a
different file. Permission errors and inconclusive checks do not hide panels.

File previews require a native paired device with read access. A conversation
link is resolved using the conversation's recorded working directory on the
Mac. Access covers three kinds of files: files inside the conversation's
containing Git repository, or the recorded directory when it is not in a
repository; files already open in panels of the same workspace; and files the
agent itself linked in that conversation, wherever they are, such as a sibling
worktree or a `/tmp` scratch file. The Mac decides that last kind from its own
copy of the conversation, so the phone can only open links the agent wrote.
Links in your own messages do not grant access. An agent-linked absolute path
still opens when the conversation has no recorded working directory.
A missing working directory does not fall back to the
Mac's current directory or home directory, and the filesystem root and home
directory cannot become broad preview roots.
Recorded working directories and open-panel paths must refer directly to
their files or directories. Custom symlink paths do not grant remote preview
access; open the resolved path on the Mac instead. Standard macOS path aliases
such as `/tmp` remain supported.

The source viewer also opens `.patch` and `.diff` files and extensionless
text files such as a `Makefile` as plain text. Dotfiles, `.env` files reached
only through an agent link, and binary files stay unavailable.

An open HTML file also permits supported web assets within its containing
directory. This includes local stylesheets, scripts, images, fonts, and media;
it does not grant access to arbitrary neighboring documents or hidden files.
Paths that escape the allowed directory, including through symlinks, are
rejected. An HTML file reached only through an agent link does not serve
assets when it sits directly in the home directory or the filesystem root.

When a preview fails, the Mac log records why: the failure stage, the reason,
whether the reference was absolute or relative, its extension, whether a
working directory was recorded, and which access rule applied or was tried.
File paths and contents are never logged. Local HTML runs separately from the gateway credentials, with
network connections, forms, and embedded frames blocked. This can prevent a
local page that depends on external services from working completely.

A regular website panel opens its URL in an independent mobile browser
session; desktop cookies and page state are not copied.

A development server on the Mac's own address, such as `http://localhost:5173`
or `http://127.0.0.1:8082`, cannot be opened as the phone's `localhost`. When
the phone previews one, Toastty adds a tailnet-only Tailscale Serve mapping on
the same port number, forwarding to `127.0.0.1:<port>`, and sends the phone
`https://<mac>.ts.net:5173/…`. Serve passes the `ts.net` host name on, so a
dev server that checks hosts must allow it, for example Vite's
`server.allowedHosts: ['.ts.net']`. The Toastty capabilities skill tells agents
to set this up. Only plain `http` servers listening on IPv4 loopback can be
previewed; HTTPS servers and `[::1]` addresses still show as unavailable. If
the port already has a Serve mapping straight to the server, Toastty uses it
as is; any other mapping on that port is left alone and the preview stays
unavailable.

Toastty removes the mappings it created once no right-panel browser shows that
port, when the last phone disconnects, and when Remote Access turns off. It
records them so the next launch removes any left behind by a quit or crash.

The Mac must remain connected while loading previews. Missing content,
unsupported previews, and files exceeding the preview size limits show an
unavailable message. Hosts without the preview capabilities continue to
support conversations; update Toastty on the Mac to enable previews.

## Mac and phone compatibility

The Mac and the phone can be updated in either order. Pairing, the connection,
sessions, replies and approvals work in every combination. The features
that came with tasks need both sides, and the notification service for task
alerts. A new Mac with an older phone means a Toastty Mobile build from before
tasks; an older Mac means Toastty 0.9.x.

| Feature | New Mac, older phone | Older Mac, new phone |
| --- | --- | --- |
| Sessions, replies, approvals | As before | As before |
| Task board (All \| Needs you, the Tasks tab) | The phone ignores the board and keeps its list | **All \| Active** with no tab bar, and a card that asks you to update Toastty on the Mac ([Tasks](#tasks)) |
| Coordinator tab | The phone lists the coordinator's workspace as an ordinary one | No Coordinator tab |
| Critical tasks (a production outage) | The task shows in its stage's place, without the red row and bar | No critical rows or bar |
| **+** on Home and Share to Toastty | Start a session | Start a session; shared content opens the new-session sheet ([Creating a task](#creating-a-task)) |
| Task actions: Merge, Archive…, Mark Done, Delete | Not offered | The task's detail stays read-only ([Acting on tasks](#acting-on-tasks)) |
| Done checkbox on a task's space while its pull request is open | The Mac refuses the mark, and the phone says it could not update it. A task space without a task record keeps its checkbox | As before |
| Task alerts | The alert text shows; a tap only opens the app, and no banner shows while the app is open ([Task alerts](#task-alerts)) | Session alerts only |

Task alerts also need a notification service version that accepts them. An
older one refuses them, and the Mac sends the session's Ready alert instead.
Production-down alerts need a newer notification service and, for the Time
Sensitive level, a phone build with that entitlement; see
[Production-down alerts](#production-down-alerts).

## Privacy and security

- Remote Access is tailnet-private only when your Tailscale Serve and tailnet
  ACL configuration keep it private. Do not publish the loopback gateway
  through Funnel, a public reverse proxy, port forwarding, or another ingress.
- Tailscale terminates HTTPS. The hop from Tailscale Serve to Toastty is plain
  HTTP confined to loopback.
- While a phone previews a local development server, that server is reachable
  from your whole tailnet on its port, not only from the paired phone, with no
  Toastty pairing check in front of it. Previewing a local server from the
  phone is what turns this on.
- Toastty stores only a SHA-256 hash of each browser or native credential,
  never the credential itself. Browser profiles paired by earlier builds hold
  their credential in an HttpOnly cookie; the native app receives its Bearer
  credential only in the successful pairing response. Neither kind belongs in
  URLs.
- The phone receives normalized conversation metadata and events, including
  message text, concise tool activity, state, workspace/panel placement, and
  working directories when present. It does not receive raw provider JSONL or
  raw terminal frames.
- Answerable Claude questions include their question text, options, optional
  previews, and accepted answers. The phone sends option identifiers and custom
  answer text; the Mac applies them only to the exact pending question through
  Claude's hook response. This does not grant tool permissions or change
  Claude's permission settings.
- Answering a Claude permission request needs a native paired device with send
  access and the **Approve requests** switch on. Newly paired native devices
  have this switch on by default. Existing devices keep their saved setting;
  if approval is off, turn it on under **Remote Access → Paired Devices** on
  the Mac. The phone sends only the identifier of one decision the Mac offered.
  Each request still needs a decision from the user. Claude's
  suggested permission changes stay in the hook process on the Mac; **Always
  allow** applies the chosen suggestion unchanged, which can save a rule in
  Claude's settings files. Accepted and refused decisions are recorded in the
  audit log with the device.
- Marking a task space done or flagging a session needs a native paired device
  with send access. Each changes only that one mark, and each change is
  recorded in the audit log with the device that made it.
- Starting a session needs a native paired device with send access and the
  **Start sessions** switch on. The device chooses only an existing workspace,
  a configured agent profile, a model, an effort level, and the first message
  or attached files. The Mac chooses the saved file paths.
  The Mac checks the permission again immediately before it sends the command
  to the terminal. Accepted and refused starts are recorded in the audit log
  with the device, without the message text.
- Acting on a task needs a native paired device with send access and the
  **Task actions** switch on, which is on by default. The device sends only a
  task ID, the name of an action the Mac offered, and for an archive whether
  to close the pull request. The Mac reads the switch again when the action
  runs and refuses any action its current list for that task does not offer.
  Discarding uncommitted changes, deleting unpushed commits, and Merge
  Without Checks are not available remotely. Each action and refusal is
  recorded in the audit log with the device.
- Creating a task has the same requirements as starting a session. The device
  chooses only an open top-level workspace, an agent profile, a model, an
  effort level, the task text, and attached files. The Mac checks the
  permission again before it stores the files and before it saves the task.
  Accepted and refused creates are recorded in the audit log with the device,
  without the task text.
- A message to the coordinator has the same requirements as creating a task.
  The device chooses only an open top-level workspace, an agent profile, a
  model, an effort level, the text, and attached files; the Mac writes
  Toastty's first line itself. The Mac checks the permission again before it
  stores the files and directly before it types or saves the message. Sent,
  waiting and refused messages are recorded in the audit log with the device,
  without the text.
- Workspace snapshots also include open-panel titles, tab placement, and
  file or URL metadata. A native client fetches document contents, Scratchpad
  HTML, and permitted local HTML assets only when needed for a preview. These
  content endpoints do not accept legacy browser-cookie credentials.
- Toastty keeps a bounded local audit log of remote-security actions. Entries
  may include timestamps, device IDs or names, and rejection reasons, but not
  message text, prompts, or credential values.
- Pairing failures and invalid credentials are rate-limited. Presented origins
  outside the exact allowlist are rejected on every route.

If a phone is lost or a previously paired browser profile may be compromised,
revoke that device from the Mac. Revocation is persisted before Toastty closes
every active stream for that device; revoke-all covers browser and native
devices. Disabling Remote Access closes the listener and all active
subscriptions and cancels a native offer, but retains paired-device credentials
for the next time you enable it. The Tailscale Serve mapping remains configured;
it cannot reach Toastty while the local gateway is stopped.
When you no longer need the tailnet URL, remove only its root HTTPS mapping
on your Mac so other Serve paths remain intact. Replace `443` with the port
in your saved Tailnet origin when it has a custom port:

```bash
tailscale serve --https=443 --set-path=/ off
```

See [Toastty Privacy and Local Data](privacy-and-local-data.md) for the local
files associated with Remote Access.
