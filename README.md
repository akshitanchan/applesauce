<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon.png">
    <img src="assets/icon-dark.png" alt="applesauce logo" width="128">
  </picture>
</p>

# applesauce

One MCP server for the Apple apps on your Mac.

[![akshitanchan/applesauce MCP server](https://glama.ai/mcp/servers/akshitanchan/applesauce/badges/score.svg)](https://glama.ai/mcp/servers/akshitanchan/applesauce)

![applesauce demo: an assistant plans a day with Calendar, Notes, Mail and Reminders (sample data)](assets/demo.gif)

applesauce is one small native program, written in Swift. It lets an AI assistant work with your Calendar, Reminders, Mail, Notes and Contacts. It can also run Shortcuts, search files with Spotlight, and use the clipboard. It talks to the assistant over MCP (the Model Context Protocol) on stdin and stdout.

- Needs macOS 14 or newer. Works on Apple silicon and Intel.
- No account, no cloud. Everything runs on your Mac.
- Mail search is fast when it can read the Mail index (see Full Disk Access below).
- Every error says what went wrong and how to fix it.

## Tools

68 tools in 9 modules, plus `doctor`.

| Module | Tools |
|---|---|
| calendar | `list_calendars`, `list_events`, `search_events`, `get_event`, `create_event`, `update_event`, `delete_event`, `delete_calendar` |
| reminders | `list_reminder_lists`, `create_reminder_list`, `list_reminders`, `search_reminders`, `get_reminder`, `create_reminder`, `update_reminder`, `complete_reminder`, `delete_reminder`, `delete_reminder_list` |
| mail | `list_accounts`, `list_mailboxes`, `search_mail`, `get_message`, `get_mail_attachment`, `create_draft`, `send_draft`, `send_mail`, `forward_message`, `reply`, `move_message`, `flag_message`, `mark_read`, `delete_message` |
| notes | `list_folders`, `search_notes`, `get_note`, `get_note_attachment`, `create_note`, `append_to_note`, `update_note`, `create_folder`, `move_note`, `delete_note`, `delete_folder` |
| contacts | `search_contacts`, `get_contact`, `create_contact`, `update_contact`, `delete_contact` |
| shortcuts | `list_shortcuts`, `run_shortcut` |
| spotlight | `search_files` |
| system | `get_clipboard`, `set_clipboard`, `notify`, `open`, `running_apps`, `quit_app`, `sqlite_query` |
| activity | `processes`, `process_info`, `cpu_status`, `memory_status`, `energy_status`, `disk_status`, `network_status`, `gpu_status`, `system_overview`, `signal_process` |
| always on | `doctor` |

### Activity tools

The activity tools work like Activity Monitor. They need no macOS permission.

- Each tool that reports a rate takes `interval_ms` (250 to 5000, default 1000). It reads twice and reports the change.
- `processes` shows memory as the physical footprint, the number that Activity Monitor shows. `power` is the watts that the kernel measured for the process. A value that macOS does not give is empty or "not available". It is never zero.
- macOS gives full readings only for processes of the current user. Processes of root show names but no numbers.
- `network_status` and `processes` with `sort=network` use `nettop`, which takes about 6 seconds.
- `signal_process` stops one process of the current user. It refuses system processes, other users' processes, the Claude desktop app and applesauce itself. `kill` needs `confirm: true` and a failed `term` in the last 60 seconds. Scheduled runs use `quit_app`, not this tool.

## Install

You need macOS 14 or newer. For the npm route you also need Node 18 or newer.

### Claude Code

```sh
claude mcp add applesauce -- npx -y applesauce
```

### Claude desktop with npx

Open `~/Library/Application Support/Claude/claude_desktop_config.json` and add this:

```json
{
  "mcpServers": {
    "applesauce": {
      "command": "npx",
      "args": ["-y", "applesauce"]
    }
  }
}
```

Restart Claude desktop. To add a flag, put it in `args`, for example `["-y", "applesauce", "--read-only"]`.

### Claude desktop with the .mcpb bundle

1. Download `applesauce-<version>.mcpb` from the GitHub releases page.
2. Double-click the file. Claude desktop opens an install dialog.
3. Click Install. The dialog has three settings: read-only mode, only these modules, turn off these modules.

### Any other MCP client

Run `npx -y applesauce`. It speaks MCP on stdin and stdout.

## Flags and environment variables

```
applesauce [serve] [options]   run the MCP server (default)
applesauce doctor [options]    show the state of each macOS permission and how to fix it
applesauce --version
applesauce --help
```

| Flag | Environment variable | Meaning |
|---|---|---|
| `--modules a,b` | `APPLESAUCE_MODULES` | Turn on only these modules. |
| `--disable a,b` | `APPLESAUCE_DISABLE` | Turn off these modules. |
| `--read-only` | `APPLESAUCE_READ_ONLY=1` | Hide every tool that changes data. |

Module names: `calendar`, `reminders`, `mail`, `notes`, `contacts`, `shortcuts`, `spotlight`, `system`, `activity`. A flag wins over its environment variable. An empty `APPLESAUCE_MODULES` means all modules.

## Permissions

macOS keeps your data private. The first time a tool needs an app, macOS shows a prompt. Click Allow. The prompt names applesauce, not your terminal or Claude.

| Permission | Used by | Notes |
|---|---|---|
| Calendars | calendar | Prompt on the first calendar tool. Full access, so events can be read and changed. |
| Reminders | reminders | Prompt on the first reminders tool. |
| Contacts | contacts | Prompt on the first contacts tool. One permission for reading, creating and changing contacts. |
| Automation for Mail | mail | Prompt on the first mail tool. If Mail is not running, applesauce opens it hidden in the background and leaves it open. |
| Automation for Notes | notes | Prompt on the first notes tool. If Notes is not running, the first notes tool starts it. |
| Full Disk Access | mail search, `sqlite_query` | Optional. Gives fast search over all mail, and lets `sqlite_query` read app databases in `~/Library`. |

Spotlight, Shortcuts, the clipboard and `open` need no permission of their own. The first `notify` asks to show notifications. Until you allow it, notifications still appear, with the Script Editor icon. After that they show the applesauce icon.

### Full Disk Access for fast Mail search

Without it, `search_mail` still works. It is slower, needs a mailbox, and looks at a date range only. With it, applesauce reads the Mail index directly, read-only.

1. Ask your assistant to run the `doctor` tool, or run `npx -y applesauce doctor` in a terminal. Copy the `binary:` path, up to and including `applesauce.app`.
2. Open System Settings, Privacy & Security, Full Disk Access.
3. Click `+`. Press Cmd+Shift+G and paste the path. Select `applesauce.app` and click Open.
4. Restart your AI app.

The same steps let `sqlite_query` read app databases, for example in `~/Library/Group Containers`. Without Full Disk Access, it says so and names the app to add.

### Apps that applesauce opens

- `open` with `app` and `hidden: true` starts an app in the background. `running_apps` lists the running apps and shows which ones applesauce started.
- applesauce records each app that it starts: with `open`, when a Mail tool opens Mail, and when a Notes tool starts Notes. An app that was already running is not recorded.
- `quit_app` quits only a recorded app by default, so a scheduled run can close what it opened and leave your apps alone.
- The record is in memory only. After applesauce restarts, it is empty, and `quit_app` refuses until applesauce starts the app again.

### Permissions reset after an update

applesauce has no paid Apple signing, only an ad-hoc signature. macOS ties a permission to the exact binary. After each update, macOS may ask again, and Full Disk Access must be added again. With `npx`, a new version is a new file, so the same applies.

After an update, ask your assistant to run the `doctor` tool, or run `npx -y applesauce doctor`. It shows each permission, its state, and the exact step that fixes it. If a permission shows as denied, open System Settings, Privacy & Security, find applesauce in the list, and turn it off and on again.

## Safety

- `--read-only` (or the read-only switch in the .mcpb dialog) hides every tool that changes data.
- `send_mail`, `forward_message` and `reply` send nothing unless the call has `confirm: true`. Without it they save a draft.
- `send_draft` sends a saved draft only with `confirm: true`. Without it, nothing is sent, and the result shows the subject, the sender, the recipients and the attachment names. Mail cannot send a saved draft directly. So applesauce builds a new plain text message from the draft, sends it, and then moves the old draft to the Trash. Formatting of a rich text draft is lost. A message outside a Drafts mailbox is refused.
- `delete_folder` (Notes), `delete_calendar` and `delete_reminder_list` delete only an empty container, and only with `confirm: true`. Each one refuses a container that holds anything, and says what it found. They also refuse the built-in, default, read-only, subscribed and birthday ones. `delete_calendar` looks for events from 10 years back to 10 years ahead. Events outside that range are not checked.
- `delete_contact` needs `confirm: true`. Without it, nothing is deleted, and the result shows the contact.
- Tools that delete, send or move mail are marked `destructiveHint: true`. Most MCP clients ask you before they run them.
- Tools that only read are marked `readOnlyHint: true`.
- `quit_app` asks an app to quit the normal way, so the app can save. It never force quits. By default it quits only an app that applesauce started. It never quits Finder, the Dock, Control Center, the Claude app or applesauce's own host.
- `sqlite_query` never changes a database. It opens the file read-only, turns on `query_only`, runs only one statement that SQLite reports as read-only, and refuses `ATTACH`, `VACUUM` and pragmas that set a value. It opens and closes the file on each call, and creates no files. Rows can hold text that other people wrote, so the tool tells the assistant to treat them as data.
- `run_shortcut` runs a shortcut, and a shortcut can do anything on your Mac. Turn off the `shortcuts` module if you do not want that.
- Every call has a time limit (30 seconds, and 120 seconds for a permission prompt).
- Attachments are saved only by `get_mail_attachment` and `get_note_attachment`. Both need `confirm: true` on every call, and `--read-only` hides them. A file is limited to 25 MB. It goes to `~/Library/Caches/applesauce/attachments` (private to your user) and is deleted after 24 hours.
- Contact notes are never read or written. macOS refuses to save a change to a contact that has a note, unless the app has a special Apple entitlement. `update_contact` and `delete_contact` then return an error and change nothing.

### What can be undone

| Action | Undo | Gate |
|---|---|---|
| Delete a note | Notes keeps it in Recently Deleted for 30 days. | none |
| Change the title or the body of a note (`update_note`) | The result has `previous_title` and `previous_body`, so the assistant can set them again. Formatting and rich content can change. | none |
| Delete up to 10 emails | Mail moves them to the Trash. | none |
| Delete more than 10 emails, or move them to Trash or Junk | Mail moves them to the Trash or Junk. | `confirm: true` |
| Delete emails that are already in the Trash | None. The delete is final. | `confirm: true` |
| Delete an event or a reminder | The result has a full copy, so the assistant can create it again (with a new id). | none |
| Delete all later occurrences of a recurring event | None. | `confirm: true` |
| Change all later occurrences of a recurring event (`update_event` with `span: "future"`) | None. | `confirm: true` |
| Change a contact with `update_contact` | The result has `previous` with the old values of the changed fields. | none |
| Delete a contact (`delete_contact`) | The result has a full copy and `recreate`, the arguments for `create_contact`. The note is not copied. The new contact has a new id. | `confirm: true` |
| Send a draft (`send_draft`) | None. The sent message cannot be called back. The old draft is in the Trash. | `confirm: true` |
| Delete an empty Notes folder (`delete_folder`) | Create the folder again with `create_folder`. Notes may keep a deleted folder in Recently Deleted for a while. | `confirm: true` |
| Delete an empty calendar (`delete_calendar`) | Nothing is lost except the name and the settings. The tools cannot create a calendar. | `confirm: true` |
| Delete an empty reminder list (`delete_reminder_list`) | The result has a copy of the list, so `create_reminder_list` can make it again. | `confirm: true` |

Without `confirm: true`, a gated call changes nothing and says why. Your assistant can still pass `confirm: true` by itself, so `--read-only` is the only hard block.

### Attachments

- `get_mail_attachment` and `get_note_attachment` save one attachment as a file and return its absolute path.
- Images (JPEG, PNG, GIF, WebP) are also returned as an image. HEIC is converted to JPEG. An image above 5 MB is scaled down for the result. The saved file stays as it is.
- PDF, plain text, RTF, DOC and DOCX files are also returned as text, cut at 100000 characters. A PDF without text (a scan) returns the path only. Other types return the path only.
- Mail attachments that Mail has not downloaded cannot be saved. Notes cannot save drawings, scans, tables and links. The call then fails with an error.
- `send_mail`, `create_draft` and `forward_message` can attach files with `attachments`, a list of absolute paths. A file must exist, be a regular file and be readable. The limits are 10 files, 25 MB for each file and 25 MB in all. Folders, app bundles and files in secret folders (`~/.ssh`, `~/Library/Keychains`, `~/.gnupg`, `~/.config/applesauce-mcp` and similar) are refused. Links are followed, and the real path is checked.
- `forward_message` includes the attachments of the original unless `include_attachments` is false. It copies them to `~/Library/Caches/applesauce/attachments`, where they stay for 24 hours. An attachment that cannot be fetched is skipped and listed in the result.
- `search_mail` and `flag_message` know the seven flag colors: red, orange, yellow, green, blue, purple and gray.

## Limits

- macOS 14 or newer.
- No paid Apple signing and no notarization. Permissions reset after an update (see above).
- Locked notes are not read.
- When a Mail or Notes tool needs its app, applesauce starts it in the background and leaves it open. `quit_app` can quit it later.
- The Intel slice is built but not tested on Intel hardware.

### Linux and Docker

applesauce needs macOS. The `Dockerfile` builds a Linux image for MCP directories that check servers in Docker. In that image applesauce starts and lists all its tools, and every tool call answers `UNSUPPORTED_PLATFORM`. `doctor` reports each permission as `unsupported`.

## Build from source

You need Xcode with Swift 6.1 or newer.

```sh
swift build
swift test
scripts/sign.sh .build/debug/applesauce   # needed for macOS to show permission prompts
```

Release build and packages:

```sh
scripts/build-universal.sh   # dist/applesauce, arm64 + x86_64, ad-hoc signed
scripts/pack-npm.sh          # dist/applesauce-<version>.tgz
scripts/pack-mcpb.sh         # dist/applesauce-<version>.mcpb
scripts/version.sh --check   # all version numbers agree
```

The version lives in `Sources/AppleSauceCore/Version.swift`. `Support/Info.plist`, `npm/package.json` and `mcpb/manifest.json` must match it.

## Credits

- The self-disclaim pattern, which makes the binary own its permission prompts, comes from apple-reminders-mcp ([source](https://github.com/high5-ventures/apple-reminders-for-claude)) by high5 ventures (MIT).
- Built on the [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk).

## License

MIT. See `LICENSE`.
