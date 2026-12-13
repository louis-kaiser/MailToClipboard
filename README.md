<p align="center">
  <img src="Sources/AppIcon-1024.png" width="112" alt="MailToClipboard icon">
</p>

<h1 align="center">MailToClipboard</h1>

<p align="center">
  Copy selected Apple Mail messages as Markdown — formatting included.<br>
  Select mail in Mail, press <b>⌃⌥⌘C</b>, paste anywhere.
</p>

---

MailToClipboard is a tiny macOS menu-bar app for when you have hundreds of
emails to get out of Apple Mail cleanly. It copies the selected mail
body/bodies to your clipboard as Markdown, with bold, italic, links,
headings, lists, quotes, code and tables preserved.

No window, no Dock icon — just a menu-bar icon and one shortcut.

## Features

- **⌃⌥⌘C in Apple Mail** copies the selected mail(s) instantly
- **Markdown + HTML clipboard**: plain-text/markdown destinations get
  Markdown source (`**bold**`, `_italic_`, `[link](url)`); WYSIWYG editors
  (TipTap/ProseMirror) parse the HTML flavor into real formatting
- **HTML-first conversion**: each mail's HTML part is converted to Markdown
  (inline styles like `font-weight:bold` included); plain-only mails are
  copied as-is
- **Multiple mails** joined with a `---` separator, duplicate copies collapsed
- **Private by design**: reads only the mail you selected, only when you
  trigger it. No network, no storage, no tracking

## Install

**Download:** grab `MailToClipboard.zip` from the
[latest release](../../releases), unzip, and put `MailToClipboard.app` in
`/Applications`. The app is ad-hoc signed (no paid developer account), so on
first launch macOS Gatekeeper may require a right-click → **Open**.

**Or build from source** (macOS 13+, Apple silicon, Command Line Tools —
no full Xcode needed):

```sh
git clone https://github.com/louis-kaiser/MailToClipboard.git
cd MailToClipboard
./build.sh --install   # builds, self-tests, signs, copies to /Applications
open /Applications/MailToClipboard.app
```

## Use

1. In **Apple Mail**, select one or more mails in the message list.
2. Press **⌃⌥⌘C** while Mail is the frontmost app — or click the menu-bar
   icon and choose **Copy selected mail**.
3. Paste with **⌘V** anywhere: TextEdit, your Markdown editor, Notes, a doc…
   Plain-text destinations see Markdown; WYSIWYG/rich destinations render
   the formatting directly.

> Only a passage highlighted? Select it in the reading pane and press ⌘C —
> that's still the fastest path for partial quotes.

### Clipboard contents

| Destination | Representation | You see |
| --- | --- | --- |
| Markdown editor / source view | Markdown (`public.utf8-plain-text`) | `**bold**`, `_italic_`, `[text](url)` |
| WYSIWYG editor (TipTap, …) | HTML (`public.html`) | real bold/italic/link/list marks |

Underline has no representation in pure Markdown, so it is kept as text in
Markdown and as `<u>` in the HTML flavor. Headers and attachments are not
copied; inline images become their alt text.

## Permissions

Only one, asked by macOS on first use: **Automation → Apple Mail** (“allow
MailToClipboard to control Mail”). The app needs it to read the selected
mail. Click **Allow**, then retry. No Accessibility permission, no network.

## Troubleshooting

- **Nothing happens on ⌃⌥⌘C** — Is Mail frontmost and is a mail selected?
  The shortcut only fires inside Mail. The menu-bar panel shows the current
  status after every attempt.
- **“No mail selected”** — Select a mail in the message list first. If a
  permission dialog is hiding behind Mail, allow it and retry.
- **App won't open (Gatekeeper)** — Right-click the app → **Open** once.
- **Menu-bar icon missing** — On notched Macs it may be hidden behind the
  notch area; click there to reveal it, or quit and relaunch the app.

## Uninstall

```sh
pkill -x MailToClipboard
rm -rf /Applications/MailToClipboard.app
tccutil reset AppleEvents com.mailtoai.mailtoclipboard
defaults delete com.mailtoai.mailtoclipboard
```

## Development

The whole app is one Swift file (`Sources/main.swift`) plus an icon and an
Info.plist. `build.sh` compiles it with `swiftc`, runs the built-in
self-tests (`--self-test`: HTML→Markdown conversion, MIME parsing,
de-duplication), and ad-hoc signs it.

The app icon is an Apple **Icon Composer** package
(`Sources/AppIcon.icon`: layered SVG artwork + `icon.json` — solid black
background with a single rounded-envelope layer, Liquid Glass
shadow/specular/translucency). When a full Xcode install is present,
`build.sh` compiles it with `actool` into `Assets.car`
(`CFBundleIconName`, macOS 26+ Liquid Glass); otherwise the committed
`Sources/AppIcon.icns` fallback is used. Edit the icon in Icon Composer
(Xcode → Open Developer Tool → Icon Composer) and rebuild.

```sh
./build.sh            # -> build/MailToClipboard.app
./build.sh --install  # -> /Applications/MailToClipboard.app
```

Notable detail: for items of Mail's `selection`, direct property access
(`content of m`) fails on current macOS (“Can't make item 1 of selection
into type specifier”); asking inside `tell m … end tell` works. The
AppleScript in `MailScript` uses that form.

## License

[MIT](LICENSE) — free to use, modify, and publish. Icon source included
(`Sources/AppIcon.icon`, `Sources/AppIcon-1024.png`, `Sources/AppIcon.icns`).
