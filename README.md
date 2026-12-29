<a id="readme-top"></a>

<div align="center">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/hero-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/hero-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/hero-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset="assets/readme/hero-light.webp">
  <img src="assets/readme/hero-light.webp" width="100%" alt="Perch: Perch's orange bird, puffy and three-dimensional with chrome legs, perched on a puffy orange terminal whose chrome prompt blinks; it breathes, blinks and hops. Watch and steer your Claude Code sessions from your phone.">
</picture>

**Your Claude Code sessions, from your phone.**

[![Latest release](https://img.shields.io/github/v/release/BugCrush/perch-app?label=release&color=F7532B)](https://github.com/BugCrush/perch-app/releases/latest)
[![Licence: AGPL-3.0](https://img.shields.io/badge/licence-AGPL--3.0-E9A23B)](LICENSE)
![Platforms: Windows, macOS, Android](https://img.shields.io/badge/platforms-Windows%20%C2%B7%20macOS%20%C2%B7%20Android-161310)
![A Claude Code plugin](https://img.shields.io/badge/Claude%20Code-plugin-FF7A52)
[![Website: perch-ai.pages.dev](https://img.shields.io/badge/website-perch--ai.pages.dev-FCE6D1)](https://perch-ai.pages.dev)

[Website](https://perch-ai.pages.dev) · [Install](#install) · [How it works](#how-it-works) · [Features](#features) · [Privacy](#privacy-and-security) · [Report a bug](https://github.com/BugCrush/perch-app/issues/new/choose)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/screen-home-dark.png">
  <img src="assets/readme/screen-home-light.png" width="23%" alt="The home screen: three sessions need you, one is working, two machines online">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/screen-permission-dark.png">
  <img src="assets/readme/screen-permission-light.png" width="23%" alt="A conversation with a permission card: Claude wants to run a test command; Deny, Allow or Always allow">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/screen-question-dark.png">
  <img src="assets/readme/screen-question-light.png" width="23%" alt="Claude's question as a card, the first page of a deck of two questions">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/screen-board-dark.png">
  <img src="assets/readme/screen-board-light.png" width="23%" alt="The task board: projects, machines, and tasks in the backlog">
</picture>

<sub>Screens with made-up demo data.</sub>

<br><br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/BugCrush/perch-app/readme-assets/walker-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/BugCrush/perch-app/readme-assets/walker-light.svg">
  <img src="https://raw.githubusercontent.com/BugCrush/perch-app/readme-assets/walker-light.svg" width="880" alt="Perch, day by day: a grid of the project's commits per day, with Perch's bird hopping from one active day to the next">
</picture>

<sub>Perch's commits per day, redrawn on every push. The bird visits each day that saw work.</sub>

</div>

> **Perch is new.** [Tell us what breaks](https://github.com/BugCrush/perch-app/issues/new/choose): bugs, install trouble, ideas and first impressions are all welcome.

<details>
<summary><b>Contents</b></summary>

- [Why Perch](#why-perch)
- [Features](#features)
- [How it works](#how-it-works)
- [Install](#install)
- [Using Perch](#using-perch)
- [Updates](#updates)
- [Privacy and security](#privacy-and-security)
- [Troubleshooting](#troubleshooting)
- [FAQ](#faq)
- [Roadmap](#roadmap)
- [Build it yourself](#build-it-yourself)
- [Contributing](#contributing)
- [Licence](#licence)
- [Acknowledgments](#acknowledgments)

</details>

## Why Perch

Claude Code works for minutes at a time, then stops to ask something: may it run this command, does the plan look right, which of these options? If you have walked away, it waits.

Perch lets you watch and steer the Claude Code sessions running on your computers from an Android phone: see what every session is doing, answer Claude's questions and permission requests, send messages, start new sessions, and get a notification when Claude needs you or is done. It works with sessions you started in a terminal, not only ones Perch started.

## Features

<table>
<tr>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-sessions-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-sessions-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-sessions-dark.webp">
  <img src="assets/readme/feature-sessions-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Every session on every machine</b><br>
Live state (working, waiting for you, done), the conversation, <b>Stop</b>. Slash commands and file references work just as in the Claude Code terminal.
</td>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-cards-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-cards-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-cards-dark.webp">
  <img src="assets/readme/feature-cards-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Answer from anywhere</b><br>
Permission requests, plans and Claude's questions arrive as cards: <b>Allow</b>, <b>Deny</b>, <b>Approve</b>, or pick answers and <b>Submit</b>. Questions come as a deck: one page per question, then a summary with a single Submit.
</td>
</tr>
<tr>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-notify-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-notify-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-notify-dark.webp">
  <img src="assets/readme/feature-notify-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Notifications</b><br>
When a session needs an answer or finishes, and nothing while you are at the machine.
</td>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-start-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-start-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-start-dark.webp">
  <img src="assets/readme/feature-start-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Start sessions</b><br>
In any folder, with the model you want; the terminal opens on the machine.
</td>
</tr>
<tr>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-board-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-board-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-board-dark.webp">
  <img src="assets/readme/feature-board-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Task board</b><br>
Projects and tasks on your phone; run a task on a machine and get Claude's report back for review. <code>/perch</code> shows the same board inside Claude Code.
</td>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-attach-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-attach-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-attach-dark.webp">
  <img src="assets/readme/feature-attach-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Attachments</b><br>
Send a photo or a file from the phone into the session's folder.
</td>
</tr>
<tr>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-search-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-search-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-search-dark.webp">
  <img src="assets/readme/feature-search-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Search</b><br>
Every conversation on every machine.
</td>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-limits-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-limits-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-limits-dark.webp">
  <img src="assets/readme/feature-limits-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Usage limits</b><br>
When your plan's limit hits, choose to continue when it resets, wait, or switch account.
</td>
</tr>
<tr>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-private-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-private-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-private-dark.webp">
  <img src="assets/readme/feature-private-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Private by design</b><br>
The phone and the machine talk end-to-end encrypted. The relay that connects them away from home only passes sealed messages it cannot read. A new phone must be allowed at the machine (Allow, Watch only, Deny), and the app can be locked with your fingerprint, face or PIN.
</td>
<td width="64" align="center" valign="top">
<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/feature-drafts-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/feature-drafts-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/feature-drafts-dark.webp">
  <img src="assets/readme/feature-drafts-light.webp" width="56" alt="">
</picture>
</td>
<td valign="top">
<b>Drafts</b><br>
Kept per conversation until you send them.
</td>
</tr>
</table>

## How it works

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/how-it-works-3d-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/how-it-works-3d-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/how-it-works-3d-dark.webp">
  <img src="assets/readme/how-it-works-3d-light.webp" width="100%" alt="Animated diagram, in puffy 3D with hand-drawn arrows. The Perch app on an Android phone talks to the Perch host on your computer: directly and end-to-end encrypted on the same Wi-Fi, or away from home through a relay (a Cloudflare Worker) that passes only sealed messages it cannot read. The host reads your Claude Code sessions and transcripts and types your answers; the Perch plugin's hooks send it instant updates. Push notifications go from the relay through Firebase to the phone, sealed per device. Sealed chrome packets travel each route.">
</picture>

- **The Perch app** (Flutter, Android 7.0 or newer) is what you hold.
- **The Perch host** is a small background program on each computer (Windows 10/11 x64 or macOS on Apple Silicon) that starts when you log in. It reads Claude Code's own session list and transcripts, types your answers into the terminals, and gets instant updates from Claude Code hooks.
- **The Perch plugin** for Claude Code ships those hooks and the `/perch` command, and installs and updates the host from this repository's Releases.
- **At home**, on the same Wi-Fi, the phone talks to the host directly. **Away from home** it goes through a relay, a Cloudflare Worker that only forwards sealed messages. Push notifications go host → relay → Firebase Cloud Messaging → phone, sealed for each device.

<p align="right"><a href="#readme-top">back to top ↑</a></p>

## Install

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/install-3d-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/install-3d-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/install-3d-dark.webp">
  <img src="assets/readme/install-3d-light.webp" width="100%" alt="Install in three steps, as small 3D toys. One: in Claude Code on the computer, add the plugin marketplace BugCrush/perch-app and install perch@perch; the Perch host installs in the background. Two: on the phone, install the Perch APK (perch-<version>.apk) from the latest release. Three: in Claude Code, /perch, Pair your phone; scan the QR code with the phone's camera; choose Allow at the computer.">
</picture>

**What you need:** Claude Code on the machine · **Windows 10 or 11 (x64)** or **macOS on Apple Silicon** · an **Android phone**, Android 7.0 or newer (no iPhone app yet). On the same Wi-Fi Perch works on its own; **away from home** it goes through a shared relay, which needs an **invite code** ([request one](https://github.com/BugCrush/perch-app/issues/new?template=5-invite.yml)).

### 1. On each computer: the Claude Code plugin

In Claude Code, run:

```
/plugin marketplace add BugCrush/perch-app
/plugin install perch@perch
```

Then start a new Claude Code session. In the background the plugin downloads the Perch host for your system from this repository's Releases, checks its SHA-256 checksum, sets it to start when you log in, and starts it. It takes about a minute the first time and prints nothing; its log is `%APPDATA%\perch\setup.log` (Windows) or `~/.perch/setup.log` (Mac).

Turn on automatic updates once: `/plugin` → **Marketplaces** → **perch** → **Enable auto-update**.

<details>
<summary><b>On a Mac:</b> two permissions</summary>

Perch needs two permissions a plugin cannot give itself:

- **System Settings → Privacy & Security → Accessibility**: turn on **Terminal** (and **Warp** if you use it), so Perch can type your answers into terminal sessions.
- When macOS asks whether **"sh" may control "Terminal"**, choose **Allow** (that is how the host starts at login).

</details>

### 2. On your phone: the app

Download `perch-<version>.apk` from the [latest release](https://github.com/BugCrush/perch-app/releases/latest) on your phone and open it. Android asks you to allow installing apps from your browser once.

On Samsung phones: if notifications arrive late while the screen is off, set **Settings → Apps → Perch → Battery** to **Unrestricted**.

### 3. Pair them

1. In Claude Code on the computer, type `/perch` and choose **Pair your phone**. A QR code appears.
2. Scan it with your phone's camera: Perch opens and pairs. (Or in the app: **Add machine**, then scan.)
3. On the computer, Perch asks whether to let the phone in: choose **Allow** (or **Watch only** for a phone that may look but not act).

<details>
<summary><b>Away from home:</b> the invite code</summary>

If `/perch` says **"this relay needs an invite code"**, choose **Enter invite code**, type the code you were sent (`perch-xxxx-xxxx-xxxx`) and **Save**. No code yet? [Request one](https://github.com/BugCrush/perch-app/issues/new?template=5-invite.yml). On the same Wi-Fi everything works without it.

</details>

<p align="right"><a href="#readme-top">back to top ↑</a></p>

## Using Perch

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/a-day-with-perch-dark.svg">
  <img src="assets/readme/a-day-with-perch-light.svg" width="100%" alt="A day with Perch, in four drawings: Claude asks to run a command while you are away; your phone buzzes; you answer Allow from the card; Claude carries on and you hear when it is done.">
</picture>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/using-perch-3d-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/using-perch-3d-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/using-perch-3d-dark.webp">
  <img src="assets/readme/using-perch-3d-light.webp" width="100%" alt="A tour of the app in five small 3D phones: every session with its state (working, needs you, done); answering cards (Allow, Approve a plan, Submit a question deck); starting a session in a folder with a model; the board, where Run on sends a task to a machine and Claude's report comes back to Review; Stop, and a push when Claude is done or needs you.">
</picture>

- **Sessions** — open a machine to see its sessions. Tap one for its conversation; type to send it a message; **Stop** interrupts it.
- **Slash commands and file references** — they work just as in the Claude Code terminal: `/` lists the session's commands (built-in, your own, the project's, skills and plugins) and `@` the files in its folder.
- **Cards** — when Claude asks something, a card appears in the conversation (and as a notification). Questions come as a deck: one page per question, then your answers and **Submit**.
- **New session** — on a machine, **New session**, pick the folder and model; a terminal opens there.
- **Board** — projects and tasks. **Run on…** sends a task to a machine (a new session, or one that is idle); when Claude is done the task moves to **Review** with its report. In Claude Code, `/perch` lists the same board and can start a task in the current session.
- **Attachments** — the paperclip beside the message field (and in **New session**) sends a photo or a file, up to 20 MB, to the session's folder (`perch-attachments/`, kept out of git); Claude looks at it with your message.
- **Search** — every conversation on every machine.
- **Usage limit** — when the limit hits, the card offers **Continue when available**, **Wait** or **Switch account**.
- **Devices** — on the phone, the machine's menu lists the paired devices; remove one to lock it out.

## Updates

- **Computer**: with auto-update on, Claude Code updates the plugin, and the plugin moves the host to the new version when it is idle.
- **Phone**: the app says **Update available** when a newer release is out; tap **Download**.

## Privacy and security

- Messages between the phone and the machine are end-to-end encrypted with keys made at pairing; each phone has its own key.
- The relay (a Cloudflare Worker) only forwards sealed messages and stores short-lived counters and push tokens. Notifications are sealed too: Google's push service carries text it cannot read.
- A new phone must be allowed at the machine before it sees anything. Your Claude login and tokens stay on your machine.

<p align="right"><a href="#readme-top">back to top ↑</a></p>

## Troubleshooting

- **The phone does not find the machine**: run `/perch` on the computer; if it says the host is not running, start a new Claude Code session (the plugin starts it) and look at `setup.log`.
- **Works at home but not away**: the relay needs your invite code (`/perch`), or the shared daily allowance is used up (it resets at 00:00 UTC).
- **Answers are not typed into a terminal on a Mac**: check the Accessibility permission above.

Please report problems in [Issues](https://github.com/BugCrush/perch-app/issues).

## FAQ

<details>
<summary><b>Where do I get an invite code?</b></summary>

[Request one with this form](https://github.com/BugCrush/perch-app/issues/new?template=5-invite.yml). The relay is shared and has a daily allowance, so codes are given out a few at a time, and each is sent to you privately. A code is personal; please don't share it, and never post it in an issue. On the same Wi-Fi as your computer you don't need one, and you can also [run your own relay](#build-it-yourself).

</details>

<details>
<summary><b>Does Perch work without the relay?</b></summary>

Yes. On the same Wi-Fi the phone talks to your computer directly; the relay is only for reaching it away from home.

</details>

<details>
<summary><b>Can the relay read my code or my conversations?</b></summary>

No. Everything between the phone and the computer is end-to-end encrypted with keys made at pairing. The relay forwards sealed messages it cannot open, and notifications are sealed for each phone, so Google's push service cannot read them either.

</details>

<a id="vs-remote-control"></a>

<details>
<summary><b>How is Perch different from Claude Code's Remote Control?</b></summary>

In short: Remote Control puts a session you chose onto your Claude account; Perch puts your whole machine on your phone.

| | Perch | Claude Code Remote Control |
|---|---|---|
| **Which sessions** | Every Claude Code session on the machine, in any terminal, with no opt-in | Only sessions started with `--rc`, `claude rc` or `/rc` (or with auto-connect on) |
| **Past conversations** | Listed, readable and searchable; resume, rename, delete | Not covered |
| **Where your conversation goes** | End-to-end encrypted with a key per phone: directly on your Wi-Fi, otherwise through a relay that cannot read it | Stored on Anthropic's servers while connected |
| **Who can connect** | A phone must be allowed at the machine (Allow, Watch only, Deny) | Anyone signed in to your claude.ai account |
| **Logins** | Any login Claude Code accepts; several accounts per machine; a paused session can move to another account | claude.ai login only (no API keys, setup tokens, Bedrock or Vertex); off for ZDR and HIPAA organisations; an admin switch on Team and Enterprise |
| **Usage limits** | Tracks the 5-hour and weekly limits: **Continue when available**, **Wait**, **Switch account** | `/usage` only |
| **Waiting questions** | Questions, permissions and plans wait until you answer | Other dialogs expire after 5 minutes |
| **New sessions from the phone** | In any folder on the machine (folder browser, name, model); the host starts on its own at log-in | Needs `claude rc` left running (server mode); sessions start in its folder or a new worktree |
| **Beyond chat** | A task board synced across your machines; **Stop all** | — |
| **Phones and browsers** | Android | iPhone, Android and any browser (claude.ai/code) |
| **Setup** | A plugin, a small host, the app, pairing (and an invite code away from home) | Built into Claude Code: nothing to install |
| **Reliability** | Reads the terminal and types into it, checked against each Claude Code version | Built into Claude Code, so it moves with it |
| **Extras** | Model switching, attachments, push notifications | Diff view, model and effort switching, forking a session, VS Code and Desktop as hosts |

Both need the computer to stay on, can start sessions from the phone, take attachments and send push notifications.

</details>

## Roadmap

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/readme/roadmap-3d-dark-still.webp">
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/readme/roadmap-3d-light-still.webp">
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/roadmap-3d-dark.webp">
  <img src="assets/readme/roadmap-3d-light.webp" width="100%" alt="Perch's flight path, a hand-drawn map with 3D landmarks. The trail so far: waiting to get back to the desk (before Perch); Perch is born on Windows and Android (November 2026); Perch on the Mac (November 2026); Perch 1.0 (26 November 2026); the beta with friends (from November 2026); Perch's website. You are here: the X that marks the spot, where Perch's bird sits by the treasure chest: the public launch, Perch for everyone.">
</picture>

- [x] Perch on Windows and Android
- [x] Perch on the Mac
- [x] Perch 1.0
- [x] The beta with friends
- [x] Perch's website: [perch-ai.pages.dev](https://perch-ai.pages.dev)
- [x] **Now:** the public launch, Perch for everyone

## Build it yourself

<details>
<summary>The source, the tests, your own relay</summary>

The source is all here: `packages/perch_host` (the host, Dart), `packages/perch_protocol` (the wire protocol), `apps/perch_app` (the app, Flutter), `relay/` (the Cloudflare Worker), and the plugin in `packages/perch_host/claude_plugin/perch`.

- Flutter 3.50 / Dart 3.14: run `flutter pub get` at the root, then `dart test` in `packages/*` and `flutter test` in `apps/perch_app`.
- Host: `dart run bin/perch_host.dart serve` in `packages/perch_host`.
- Your own relay: `npm ci` and `npx wrangler deploy` in `relay/` (a free Cloudflare account is enough), then `perch_host relay set <url>`. Push notifications need your own Firebase project (`google-services.json` for the app, the service-account key as the Worker secret `FCM_SERVICE_ACCOUNT`).
- The README's drawings: `npm ci` and `node build-art.mjs` in `tool/readme`; the commit walker is `tool/readme/walker.mjs` (plain Node).
- The README's 3D pictures (the banner, the feature icons, How it works, Install, Using Perch, the roadmap): `npm ci` in `tool/readme` and in `tool/readme/render3d`, then `node render.mjs` there. It renders with three.js in headless Chrome (no GPU needed) and encodes with libwebp's `img2webp` and `cwebp`.

</details>

## Contributing

Bug reports and ideas are welcome in [Issues](https://github.com/BugCrush/perch-app/issues). This repository is published from the project's working copy, so please open an issue before you send a pull request. Contributions are accepted under the same licence, the AGPL-3.0.

## Licence

Perch is free software under the [GNU Affero General Public License v3.0](LICENSE). If you run a modified Perch as a service for others, you must offer them its source.

## Acknowledgments

- [Flutter](https://flutter.dev) and Dart, for the app and the host.
- [Cloudflare Workers](https://workers.cloudflare.com), for the relay.
- [rough.js](https://roughjs.com) and [opentype.js](https://opentype.js.org), for the hand-drawn pictures in this README, and [three.js](https://threejs.org) for the 3D ones.
- The fonts, all under the SIL Open Font License: [Caveat](https://fonts.google.com/specimen/Caveat), [Newsreader](https://fonts.google.com/specimen/Newsreader), [Manrope](https://fonts.google.com/specimen/Manrope), [JetBrains Mono](https://www.jetbrains.com/lp/mono/).
- [shields.io](https://shields.io), for the badges.

<p align="right"><a href="#readme-top">back to top ↑</a></p>
