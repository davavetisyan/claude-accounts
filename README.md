# Claude Accounts

A small macOS app for using several Claude accounts at the same time. Click an
email to open the Claude desktop app as that account, or Claude Code in Terminal
as that account. Accounts run side by side and don't sign each other out.

## How it works

| Where | How each account is kept separate |
|---|---|
| Claude desktop app | A separate copy of the app with its own data folder (`--user-data-dir`) |
| Claude Code (Terminal) | Its own `CLAUDE_CONFIG_DIR` (`~/.claude-<account>`) |

The default account uses the normal folders, and the app never changes them.

- **Sign-in:** a new desktop copy can't receive the browser sign-in link, because
  macOS sends `claude://` links to the main Claude app. While an account waits to
  sign in, this app takes the `claude://` handler. Claude then uses its built-in
  Google sign-in window, or a browser link is passed on to the right copy. The
  handler goes back to Claude afterwards, after 10 minutes, or when this app quits.
- **Sessions and settings:** after the first sign-in, everything the main Claude
  app stored locally for that account is copied into the account's own folder.
  That covers Code and Cowork sessions, extensions, connector tool toggles,
  presets and preferences. The Cowork VM is an APFS clone, so it uses no extra
  disk space. Login data, cookies, tokens and device IDs are never copied.
- **Two-way sync:** after that, each account's sessions are kept the same in its
  own window and in the main app, deletions included. Sync runs every minute,
  when the window closes, and before it opens. The newest version of each file
  wins. A file deleted on one side is removed on the other, unless that copy
  changed since the last sync. Removed files go to `trash/`, and a sync that
  would delete suspiciously many files deletes nothing. Sync is skipped while
  the main app is signed in to that same account.
- **One place per account:** if an account window signs in to an account
  that's already used by the main app or another window, it's signed out
  (only its own login cookies are removed) and reopened at the sign-in page.
  If the main app signs in to an account that has its own window, you get a
  warning and that account's sync pauses.
- **Connectors:** claude.ai connectors belong to each account, so every window
  shows its own account's connectors.

## Build

Requires macOS 14+ and the Xcode command-line tools.

```bash
./build.sh            # builds build/Claude Accounts.app
./build.sh install    # also copies it to /Applications
```

To regenerate the icon:

```bash
swift Tools/make_icon.swift && iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns && rm -rf Resources/AppIcon.iconset
```

## Use

![Notch panel](preview/notch-open.png)

- **Notch:** move the mouse to the camera notch and the account list drops down
  from it. Click an email to switch, or click ⌨ for Terminal. When it's closed,
  clicks go through to whatever is underneath. On a screen without a notch, it
  shows as a small pill at the top center. You can turn it off with **Show in
  notch** in the app window.

- **Click an email** to open the Claude app as that account. If its window is
  already open, it comes to the front instead of opening another copy.
- **⌨** opens Claude Code in Terminal as that account.
- **Right-click** an account to sign in, bring sessions and settings over again,
  rename it, show its folders, or remove it from the list. Removing keeps its data.
- **Nicknames:** rename an account to a name without "@" (for example "Work") and
  that name is shown instead of its email, which keeps screenshots and videos private.
  Rename it back to its email to show the email again.
- **Add an account:** type its email at the bottom and click Add.

## Files

- **App data:** `~/Library/Application Support/ClaudeAccounts/`, which holds
  `accounts.json`, `profiles/`, `backups/` and `relay.log`. The log never records
  link queries.
- **Command line:** `ClaudeAccounts --import <slug>` copies an account's state
  from the main app. Close that account's window first.

## License

MIT. See [LICENSE](LICENSE).

Claude Accounts is an independent project and is not affiliated with or endorsed by Anthropic.
