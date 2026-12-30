# Mochi

<p align="center">
  <img src="media/gif/mochi-working-4x.gif" alt="Mochi walking while Claude works" width="220">
</p>

<p align="center">
  <b>A pixel-art companion for <a href="https://claude.com/claude-code">Claude Code</a> on macOS.</b><br>
  She floats above your message box and tells you what every chat is doing, so you don't have to watch them.
</p>

<p align="center">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue">
  <img alt="macOS 13 or later" src="https://img.shields.io/badge/macOS-13%2B-lightgrey">
  <img alt="Swift and TypeScript" src="https://img.shields.io/badge/built%20with-Swift%20%26%20TypeScript-orange">
  <img alt="Status: work in progress" src="https://img.shields.io/badge/status-work%20in%20progress-yellow">
</p>

<p align="center">
  <a href="https://www.producthunt.com/products/mochi-8?embed=true&utm_source=badge-featured&utm_medium=badge&utm_campaign=badge-mochi-10" target="_blank" rel="noopener noreferrer">
    <img src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=mochi-8&theme=light" alt="Mochi - A pixel-art companion for Claude Code on macOS | Product Hunt" width="250" height="54">
  </a>
</p>

> **Work in progress.** Mochi works day to day, but parts are still changing, and some things may break. Feedback and issues are welcome.

<p align="center">
  <img src="media/screenshots/01-status.png" alt="Mochi in four poses: working, needs your OK, ready, and blocked" width="700">
</p>

**On this page:** [Quick start](#quick-start) · [What she does](#what-she-does) · [Shortcuts](#shortcuts) · [How it works](#how-it-works) · [Development](#development) · [Privacy](#privacy) · [Roadmap](#roadmap)

## Quick start

1. Install the Xcode command line tools: `xcode-select --install`. Mochi builds from source, so this is required.
2. Download this repository, open Claude Code in the folder, and say: *Follow CLAUDE-SETUP.md in this folder to set up Mochi.*
3. Mochi appears in the bottom-right corner of the screen. Allow notifications when macOS asks.

**Requirements:** macOS 13 or later (the Liquid Glass look needs macOS 26; earlier versions use a frosted style), Claude Code 2.1 or later with the Claude desktop app, and the Xcode command line tools. The app is not notarised yet, so macOS may show a warning the first time you open it.

<details>
<summary>Install by hand</summary>

The full steps, with checks, are in [CLAUDE-SETUP.md](CLAUDE-SETUP.md). In short:

```sh
# 1. Build the app where the plugin expects to find it
mkdir -p "$HOME/Documents/Claude Mods/Mochi Desktop"
cp -R mochi-desktop/. "$HOME/Documents/Claude Mods/Mochi Desktop/"
(cd "$HOME/Documents/Claude Mods/Mochi Desktop" && sh build.sh)
open "$HOME/Documents/Claude Mods/Mochi Desktop/Mochi.app"
```

```text
# 2. In a Claude Code chat, install the plugin (choose the user scope)
/plugin marketplace add <path to this folder>
/plugin install pet-mod@mochi
```

Then start a new chat and send a message. Mochi should show "Working", then "Ready".

</details>

## What she does

> The images below are drawn by the app's own views with made-up chats, not captured from a screen, so no real chat names appear. Liquid Glass can't be drawn off screen, so a frosted panel stands in for it. See [Development](#development) to regenerate them.

### She shows what each chat is doing

Her pose, her badge, and her colours tell you the state of your chats at a glance.

| Mochi | Meaning |
| --- | --- |
| Walking, dots on her badge | Claude is working |
| Wiggling, sound | Claude needs your OK or has a question |
| Hopping, green check | Claude has finished; she stays "ready" until your next message |
| Grey, squinting | A reply was interrupted or failed |

**Her mood follows your limit.** Past 70% of either limit her eyes get a lid, so she looks tired. With less than an hour left in the 5-hour window, a countdown sits on the right end of the usage bar. It is orange, then red in the last 30 minutes.

<p align="center">
  <img src="media/screenshots/02-mood-and-countdown.png" alt="Mochi with a usage label under 70%, past 70% with sleepy eyes, and with a countdown" width="560">
</p>

### You can answer from her card

When a chat asks for your OK, her card has **Allow** and **Deny** buttons, so you can answer without switching to Claude. It is laid out like Claude's own permission dialog: the question, the whole command or path in a box, and Deny and Allow once with their keys. The mode keys are listed only in chats that can switch modes.

Claude gives her about 8 seconds to answer before its normal prompt appears, so click quickly. Requests that only read or search files, or run read-only commands like `ls` or `git status`, never show a card; Claude still asks you in its own window. Turn the card off in her right-click menu, and the normal prompt shows at once.

<p align="center">
  <img src="media/screenshots/04-approval-card.png" alt="An approval card asking to allow a git push, with Deny and Allow once buttons" width="480">
</p>

By default she only pops up for a chat that needs your OK. Finished work, usage warnings and her thoughts go to her list, not to a card or sound. Turn on everything from her right-click menu.

<p align="center">
  <img src="media/screenshots/05-finished-and-usage-cards.png" alt="A finished-work card and a usage warning card" width="360">
</p>

### Every chat in one list

Click her to see your recent chats in boxes, grouped by what they are doing.

- **Running now** is always at the top, with the chats that are working right now.
- **Waiting** chats follow, with Allow and Deny under each one.
- **Finished** shows the latest ten, and **Resting** holds the rest.
- The list updates as chats change, and the heading counts the chats waiting for you. Click a box to open that chat in Claude.
- Every chat has its own coloured dot on its cards and its line in the list, so you can tell chats apart at a glance.
- Option-J, or a click on her red badge, opens the chat that has waited longest for your OK.

<p align="center">
  <img src="media/screenshots/06-chat-list.png" alt="Mochi's chat list, grouped into Running now, Waiting, Finished and Resting, with usage cards at the bottom" width="520">
</p>

### Plan usage

A label above her shows your 5-hour and weekly limits. Clicking it opens a box with the state (on track, getting high, almost out, or out of usage), both limits as bars, and when each one resets. **Refresh** asks Claude for the exact numbers, the same as `/usage`. If you are out of usage, the box shows when you can continue.

<p align="center">
  <img src="media/screenshots/07-usage-panel.png" alt="The usage box: on track, with the 5-hour and weekly limits as bars" width="400">
</p>

### Cursor

Mochi follows [Cursor](https://cursor.com) as well as Claude. Cursor's agent chats from the last seven days join her chat list and the briefs, and a click opens the chat in Cursor. While Cursor is in front, the label shows Cursor's cube and its included-usage percent, and the usage box shows that percent and when it resets. The reading comes from `~/.claude/mochi/cursor-usage.json`, which a small Cursor extension writes about once a minute. Mochi also keeps the window you are using clear: Claude and Cursor each hide unless they are the app in front.

### Kiro credits

While [Kiro](https://kiro.dev) is open, the label shows a ghost and the percent of your Kiro credits used. With Kiro and Cursor both open, the label shows both on one row and the battery on a second row. With Kiro and Claude both open, the label shows every open app (Claude, Cursor if it is open, and Kiro) instead of Claude alone. When an app closes, it drops off the label; when Kiro is closed, the label works as before. Clicking it opens the usage box with the credits left, a bar against the starting amount, and the days until the credits expire. It uses the same words as Claude's box (on track, getting high, almost out, out of usage). Her eyes get a lid past 70% used, as they do for Claude.

The credits update as you work, with no sign-in. Kiro writes an official reading to its own log every so often, and each chat turn records the credits it used when it ends. Mochi takes the last reading and subtracts the turns since, checking every 3 seconds while Kiro is open. Each new reading starts the count again. The count changes when a turn ends, not during it.

### Antigravity quota

While [Antigravity](https://antigravity.google) is open, the label shows Antigravity's arch mark and both **weekly** quota pools (`Gemini · Claude & GPT` — never jumping to the 5-hour burst), with Mochi's pill color and tiredness based on the lowest-used weekly pool so she stays green while at least one pool is available. She also tracks your daily weekly-cycle pace (`±12%` around active elapsed time, excluding the `Sat 12:00 → Sun 12:00` off-day window): showing `▲` on the pill with a sweat drop when you are over-using today, or `▼` with an ear sparkle when you have spare daily quota. When Antigravity is open alongside Claude, Cursor, or Kiro, the label shows every open app together, wrapping cleanly across two rows when needed, and clicking it opens a unified usage box with a flat Antigravity card (`Gemini` and `Claude & GPT` 5-hour and weekly meters) plus cards for the other open apps. Readings come from `agy usage --json` and are cached in `~/.claude/mochi/antigravity-usage.json`.

### Quick note and talk

Three round buttons appear under her when you move the pointer near her.

- **Pencil:** opens a small box. Press Enter to start a new Claude Code session with your note.
- **Microphone:** types what you say into the same box, using your Mac's speech recognition. Nothing is sent until you press Enter. The button turns red while she listens.
- **Scroll:** opens [her week and diary](#her-week-and-diary).

While a live chat is in **Auto** mode (a model decides which requests to approve), gold sparkles appear around her. They go away when the mode changes.

<p align="center">
  <img src="media/screenshots/03-buttons-and-auto.png" alt="Mochi with the note, talk and diary buttons, listening, and in Auto mode with gold sparkles" width="470">
</p>

### Her week and diary

The scroll button opens three tabs. **This week** shows the week's turns and approvals each day, that day's peak 5-hour usage, the most active chats, and your week limit. **Diary** shows twelve weeks as squares, the darker the busier, with the busiest day, active days and your streak. **Time** shows how long each chat was working and waiting for you, day by day and today, counted while Mochi is open. Mochi keeps a small daily count in `~/.claude/mochi/days.json`, with no chat content.

<p align="center">
  <img src="media/screenshots/14-time-tab.png" alt="The Time tab: working and waiting time for the week, day by day, and per chat today" width="380">
</p>

<p align="center">
  <img src="media/screenshots/08-this-week.png" alt="The This week tab: turns and approvals each day, and the most active chats" width="380">
  &nbsp;
  <img src="media/screenshots/09-diary.png" alt="The Diary tab: twelve weeks as squares, with the busiest day and your streak" width="380">
</p>

### Little thoughts

Now and then she thinks out loud in a bubble above her: how long is left in her 5-hour window, a warning near the limit, chats that are ready, or a fun fact. One at a time, only when nothing needs you, and she stays quiet when you ask her to.

<p align="center">
  <img src="media/screenshots/10-thoughts.png" alt="Three thought bubbles: time left, chats ready, and a fun fact" width="390">
</p>

### Morning brief and 6 PM wrap-up

Once a day she opens a brief under her. The morning brief shows at 8:00 AM, and the wrap-up at 6:00 PM. Each shows big numbers for what is waiting, running, and finished yesterday, what needs you, the latest sessions, a week chart and your usage. Kiro chats join with a ghost marker and Antigravity chats join with Antigravity's arch badge, and the wrap-up's week chart includes Antigravity, Claude, Cursor, and Kiro time in unified stacked bars. Claude, Cursor, Kiro, and Antigravity time are all counted in Yesterday and Today's wrap-up. A brief shows once a day when it first comes due, so a missed 8:00 still shows it. It stays until you close it with its cross, and a pin keeps it above other windows. Waiting chats in the brief underline when you hover over them, and a click opens the real chat in Claude.

The morning brief also includes an **Antigravity quota** tracker block (shown in both the morning brief and the 6 PM wrap-up) with a pace pill (`±12%` active-day corridor, damped over the first 2 active days after renewal so early readings don't spike; switches to teal **`bonus`** after a mid-cycle bonus reset), independent side-by-side countdowns for Gemini and Claude & GPT (`G` and `C/G`, showing `C/G fresh` when that pool just reset), overnight or today's delta (tracking each pool's own periodic and bonus resets separately), compact bars for Gemini Weekly (with an active-elapsed tick mark), Gemini 5-Hour, and Claude & GPT (matching purple bar with its own cycle tick, hidden when fresh), a forward **Gemini 7-day forecast** step graph starting with **`Today`** on the left (`Today`, `Wed 30`, `Thu 31`, ... with reset day highlighted in green, colored legend dots for **`This`**, **`Reset`**, **`Next`**, and **`Off`**, collision-free `Now` clock and green `Reset HH:mm` markers, `This cycle` daily step forecast with the projected `%` beside the reset dot, muted-slate `Next cycle` forecast starting fresh from `0%` after reset, and a shaded `Sat 12:00 → Sun 12:00` **`Off`** band where the forecast stays flat), and a **Compact / Graph** toggle persisted in your preferences. History is saved in `~/.claude/mochi/antigravity-usage-history.json` (up to 2,000 snapshots across 14 days).

The morning brief also lists **Today's schedule** from Claude and Kiro Crew, and what was **missed in the last day**. Point at one of these rows for the same actions as in Agents and schedules: open, hide, and for Kiro Crew jobs pause, resume or delete.

You can open either brief by hand, from her right-click menu or with a `mochi://brief` link. Add `?kind=evening` to the link for the wrap-up.

<p align="center">
  <img src="media/screenshots/12-morning-brief.png" alt="The morning brief: waiting, running and yesterday's time as big numbers, then the latest sessions" width="400">
  &nbsp;
  <img src="media/screenshots/13-wrap-up.png" alt="The 6 PM wrap-up: the day's working time, finished chats, approvals, usage and the latest sessions" width="400">
</p>

### Status ring, timers and agents

A ring round her status badge fills as a running chat gets through its estimate of how long the turn will take. The estimate is the longest of the last five finished turns. Past it, the timer shows elapsed time only. The ring turns green for a minute when the chat finishes.

A running chat shows how long it has run and the time left on its estimate, with a bar. Past the estimate, it shows the elapsed time only. Agents that a chat starts show beside her as dots, one for each agent running now. Click a dot to see that agent's task, how long it has run, and when it was last active.

<p align="center">
  <img src="media/screenshots/15-agents-box.png" alt="The Agents box: two agents running, each with its task, how long it has run and when it was last active" width="400">
</p>

### Agents and schedules

Right-click her and choose **Agents and schedules**, or click an agent's dot, for everything that runs without you typing, from Claude, Cursor and Kiro. Filters at the top show all three apps or one.

- **Running now:** Claude's agents, Cursor's cloud agents and Kiro Crew's runs.
- **Coming up:** today's scheduled runs from Claude and Kiro Crew, with the time left, or Paused.
- **Recent:** the last 24 hours, each marked ✓ Ran, Failed or **Missed**. Claude only runs scheduled tasks while its app is open, so a run due while it was closed shows as missed.

Each row shows its app's mark, and a click opens it where it came from: a Claude task opens the chat from its latest run, a Cursor cloud agent opens that agent in Cursor, and a Kiro Crew job opens Kiro Crew.

Point at a row and its time is replaced by its actions:

| Icon | What it does | Claude | Cursor | Kiro Crew |
| --- | --- | --- | --- | --- |
| Open | Opens it in its app | Yes | Yes | Yes |
| Hide | Takes it off Mochi. It still runs in its app | Yes | Yes | Yes |
| Pause, resume | Runs `kirocrew cron pause` or `resume` | | | Yes |
| Delete | Asks in the row, then runs `kirocrew cron remove` | | | Yes |

A hidden row turns into **Undo** for 5 seconds. "2 hidden · Show" at the bottom lists what you hid, with Show and Show all. Claude tasks and Cursor agents are deleted in their own apps: Mochi doesn't edit Claude's task files, and Cursor's agents and automations live on Cursor's servers.

### Chat inbox and skins for each chat

Every chat has its own pixel cat in the chat box, which works as an inbox. A chat that is working shows in orange, with the time at the right. Click a chat's cat to open its skin editor: choose a shell colour, a hat, eyewear, or an extra, or let Mochi pick one with **Surprise me**. A skin you pick from her right-click menu still shows on her, even with a body colour from Mochi Studio.

<p align="center">
  <img src="media/screenshots/16-skin-editor.png" alt="The chat skin editor: a preview of the chat's cat, with shell colours, hats, eyewear and extras to choose from" width="360">
</p>

### Menu bar, and closing or hiding her boxes

A menu bar item shows her face with the counts of chats that need you and chats that are working, and a list of the chats grouped by state. Right-click her and choose **Close all boxes** to close the brief, week panel, chat list, thoughts and cards at once. **Hide notifications** stops the cards, the chat list and her thoughts until you turn it back on.

### Quiet, and tidy

- **Quiet for 1 hour**, or **Quiet until I turn sounds back on**, from her right-click menu, silences her sounds, and the cards and Mac notifications for finished work. Questions and approval cards still show, and the same item ends the quiet early.
- She tidies up after herself: status files from chats untouched for a week, and answer files untouched for two weeks, are deleted at launch and every hour, so she stays quick.

### Make her yours

Seventeen skins, chosen from her right-click menu under **Skin**. Six everyday looks, one Halloween skin, and ten Christmas skins. The Christmas skins are added after the Halloween one, so the skins that chats already wear do not change.

<p align="center">
  <img src="media/images/skins-lineup.png" alt="All seventeen skins in three groups: Everyday (classic orange, midnight black, snow white, tuxedo, mint, lavender galaxy), Halloween, and Christmas (santa red, evergreen, gingerbread, candy cane, frosted blue, reindeer, tinsel gold, peppermint, winter night, sugar plum)" width="640">
</p>

**Mochi Studio** is a small app to change her body, eyes, accessory (none, bow, hat, or scarf), and name, with a live preview. It saves to the same file Mochi reads, opens with the look you saved, and previews her in the skin chosen in Mochi's menu, drawn the way Mochi draws it. Undo and redo (⌘Z and ⇧⌘Z) step back through every change.

<p align="center">
  <img src="media/screenshots/11-studio.png" alt="Mochi Studio: the pixel editor, body colours, and a live preview of Mochi wearing a bow" width="360">
</p>

## Shortcuts

These work from any app, even when Mochi is not in front.

| Key | What it does |
| --- | --- |
| F5 | Open a quick note |
| F6 | Start talking |
| F7 | Allow the request on her card |
| F8 | Deny it |
| F9 | Allow it and switch that session to **Accept edits**. Only from Manual, and only for that session. |
| F10 | Allow it and switch that session to **Auto**. From Manual or Accept edits, and only for that session. |
| Option-J | Open the chat that has waited longest for your OK |

- If more than one chat is waiting, an answer key answers none of them, and she asks you to click the card you mean.
- On a Mac the F-keys control brightness, volume and media unless you hold Fn. Control-Option-1 to 4 give the same four answers: 1 allows, 2 denies, 3 accepts edits, 4 switches to Auto.
- Switching modes needs a chat started after the plugin was updated. For an older chat, Mochi says so, and Allow and Deny still work.
- To try the keys without a real request, right-click her and choose **Test the approval keys**. A pretend request appears for 20 seconds, the keys answer it, and nothing is approved.

## How it works

```mermaid
flowchart LR
    C[Claude chat] -->|plugin reports status and events| F[~/.claude/mochi/]
    F -->|Mochi reads every second| M[Mochi on your screen]
    M --> L[Click her: list of every chat]
    M --> K[Cards beside her: finished, questions, approvals]
    M --> U[Usage label above her]
    U -->|click| CL[Runs /usage for exact numbers]
    M --> Q[Pencil: quick note, starts a session]
    M --> T[Microphone: speak into the note]
    K -->|Allow or Deny| A[answers/ file]
    A -->|plugin reads the answer| C
```

Mochi is built as a **mod** for Claude Code. A mod is a small TypeScript plugin that runs inside Claude Code and reacts to events, such as a chat finishing or a tool asking for approval. According to a [report from IT-Connect](https://www.it-connect.fr/claude-code-mods-plugins/), Anthropic announced mods on 1 October 2026, and they are enabled by default from Claude Code 2.1.287. That date comes from a single source, so check it against Anthropic's own documentation. Plugins, a related feature, were announced on [9 October 2025](https://anthropic.com/news/claude-code-plugins).

### Project layout

| Path | What it is |
| --- | --- |
| `pet-mod/` | The Claude Code plugin (TypeScript; its tests run with Bun). It reports what each chat is doing, and waits for her answer to an approval. Hooks are in `pet-mod/hooks/register.ts`. |
| `mochi-desktop/` | The macOS app that shows Mochi on your screen: one Swift file, `main.swift`, built with `build.sh`. |
| `mochi-studio/` | The macOS app for customising how Mochi looks (SwiftUI). |
| `media/` | Press and launch assets, and the screenshot renderer. See [media/README.md](media/README.md). |
| `docs/` | Images used in the docs. |
| `test.sh` | Runs every test and builds both apps. |

### What lives in `~/.claude/mochi/`

The plugin and the apps talk to each other only through plain files in this folder.

| File | What it holds |
| --- | --- |
| `sessions/<chat>.json` | The status and recent events each chat reports. The plugin writes it, Mochi reads it. |
| `answers/<chat>.json` | Your Allow or Deny, which the plugin picks up. |
| `presence.json` | Mochi tells the plugin she is here and which requests she is showing. The plugin waits for her answer only while she is. |
| `usage.json` | The newest plan-usage reading. |
| `days.json` | The daily counts behind This week and Diary, with no chat content. |
| `hidden-automations.json` | The agents and scheduled tasks you hid from Mochi, with their names. They still run in their apps. |
| `look.json` | Her look. Mochi Studio saves it, Mochi reads it. |
| `shortcuts.json` | Which global shortcuts macOS accepted (0 is accepted, anything else is an error code). |
| `mochi.log` | A log with times, so a failed step can be found afterwards. |

## Development

New work goes on the `dev` branch, with tests for each change. Every three days, `dev` is merged into `main` only if every test passes.

```sh
sh test.sh                        # all tests, then a build of both apps
sh mochi-desktop/build.sh         # builds mochi-desktop/Mochi.app
sh mochi-studio/build.sh          # builds mochi-studio/Mochi Studio.app
sh media/snapshots.sh             # redraws the README screenshots
```

`test.sh` runs the plugin's approval tests (`pet-mod/tests/approval.test.ts`, with Bun), Mochi Desktop's and Mochi Studio's logic tests (`mochi-desktop/tests/`, `mochi-studio/tests/`), and builds both apps. It ends with `ALL TESTS PASSED` when everything passes.

The desktop tests run against the real code: `test.sh` appends the test file to `main.swift`, cut just before the app starts. `media/snapshots.sh` uses the same trick to draw the real views with made-up data into `media/screenshots/`. Run it after you change how something looks, then commit the new images. It needs only the Xcode command line tools, and it reads nothing from `~/.claude/mochi`.

## Privacy

- Mochi writes files only in `~/.claude/mochi/`. It reads that folder, the Claude app's own folders, and the Cursor, Kiro, and Antigravity files below.
- For Antigravity, Mochi runs `agy usage --json` for quota limits (caching the latest reading in `~/.claude/mochi/antigravity-usage.json` and up to 14 days of pacing snapshots in `~/.claude/mochi/antigravity-usage-history.json`) and queries only conversation titles, timestamps, and idle state from `~/.gemini/antigravity/conversation_summaries.db` via `sqlite3`.
- For Cursor, Mochi reads the start and end of each agent transcript in `~/.cursor/projects/` for its title and state, your plan name, and the names and times of your cloud agents from Cursor's settings. It does not read Cursor's sign-in token.
- For Claude's scheduled tasks, Mochi reads each task's name, schedule, on/off switch and run times from the Claude app's files. It never reads the task's prompt.
- For Kiro, Mochi only reads. It reads the usage readings in Kiro's log (`~/Library/Application Support/Kiro/logs/`). From each chat in `~/.kiro/sessions/`, it reads the title, the state, the message times, and the credits each turn used. It never reads chat text or Kiro's sign-in token. From Kiro Crew's scheduled jobs (`~/.kiro/crew/crons.json`) it reads each job's name, schedule, state and run times, not its message. Mochi pauses, resumes or deletes a Kiro Crew job only when you click, by running Kiro Crew's own `kirocrew cron` command.
- Mochi's own code makes no network requests.
- The usage check runs the copy of Claude that comes with the app. That copy contacts Anthropic's servers to read your usage, the same way `/usage` does. Nothing is sent that you haven't already sent through Claude.

## Roadmap

- Real screen captures of Liquid Glass, the quick note box, and the right-click menu (the images above are drawn off screen)
- Sign and notarise the desktop app so it opens without warnings
- Support for Claude chats outside Claude Code

## Background

Claude didn't have a pet, so I made one for myself. I wanted a companion that lives alongside my work: one that tells me when things finish, asks for my attention when a chat needs me, and shows how much of my limit is left, without my having to watch every chat.

<details>
<summary>History: how Mochi grew</summary>

1. **A text pet in the side panel.** A small character with a status line, drawn with Claude Code's plugin system.
2. **A pet that walks.** It moved while Claude worked, and reacted when work finished or was blocked.
3. **A strip above the message box.** It moved out of the side panel, so it no longer took up space.
4. **Pixel art.** A 16×16 pixel cat with a status badge, later with a blinking, animated look.
5. **A floating app.** Mochi became her own small window that you can drag anywhere, with a list of every chat.
6. **Notification cards.** Finished work, questions, and approvals appear beside her as Liquid Glass cards that open their chat when clicked.
7. **Plan usage.** A label showing your 5-hour and weekly limits, and when you can continue.
8. **Skins.** Six looks to choose from.
9. **Mochi Studio.** A preview app for designing Mochi's look.
10. **Quick note and talk.** Two buttons under Mochi: type a note or speak it, and start a session with it.
11. **Allow or deny from Mochi, shortcuts, and undo.** Answer a chat's request from her card, open the note or talk from any app, and undo your painting in Mochi Studio.
12. **Jump, colours, and tidying.** A shortcut and badge click to reach the chat waiting for you, a colour dot for each chat, and old status files cleaned up.
13. **Quiet hour, and tidier files.** A right-click item that silences her for an hour, and old answer files cleaned up along with the status files.
14. **A clearer chat list and usage box.** Chats grouped by what they are doing, with the running and last finished session named at the top, larger text, and a usage box with bars and a Refresh button. Quiet can now last until you turn it off.
15. **Cursor.** Cursor chats in the list and briefs, Cursor's usage on the label, and Claude and Cursor hiding when the other is in front.
16. **Kiro.** Kiro credits on the label and in the usage box, updated live as you work, and Kiro chats and time in the morning brief and wrap-up.
17. **Agents and schedules.** Agents, scheduled tasks and cloud agents from Claude, Cursor and Kiro in one box and in the morning brief, each linked back to its app, with missed runs flagged, and Hide, Pause and Delete on the row.
18. **Antigravity.** Antigravity dual-pool quota on the pill, daily pacing cues (`▲`/sweat drop and `▼`/sparkle), compact 2-column and unified multi-app usage boxes, plus live Antigravity sessions and working time in the morning brief and 6 PM wrap-up.
19. **Customizable size.** Right-click → **Size** to scale Mochi, her usage pill, buttons, and badges from `0.5×` to `1.5×` with a live slider or presets.
20. **Forward 7-day forecast & reset accuracy.** Weekly quota on the Antigravity pill (no 5-hour jumps), recurring `Sat 12:00 → Sun 12:00` off-day schedule (`6.0` active days per cycle), independent periodic and mid-cycle bonus-reset tracking (plus fresh pool handling) for Gemini and Claude & GPT, smoothed post-renewal projections, and a clean forward step graph starting with `Today` on the left (distinct `Next` cycle color, colored legend dots, collision-free labels, and no bottom tip box).

</details>

## Licence

MIT. See [LICENSE](LICENSE).
