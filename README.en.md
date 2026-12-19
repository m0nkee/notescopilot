<div align="center">

<img src="assets/AppIcon.png" width="80" alt="NotesCopilot icon" />

# NotesCopilot

**Select a sentence, tap M twice, and put its translation right back where you were writing.**<br>
**Need a first draft? With no text selected, tap M twice to ask, follow up, and insert the answer at your cursor.**

A native writing tool for Apple Notes and other Mac apps. Connect your own cloud or local model.

[Download v2.16.3 for Apple silicon](https://github.com/m0nkee/notescopilot/releases/download/v2.16.3/NotesCopilot-2.16.3-arm64.dmg) · [Release notes](https://github.com/m0nkee/notescopilot/releases/tag/v2.16.3) · [SHA-256](https://github.com/m0nkee/notescopilot/releases/download/v2.16.3/NotesCopilot-2.16.3-arm64.dmg.sha256) · [简体中文](README.md)

</div>

## Local Chinese Proofreading (Preview)

Refine is off by default. Open **Settings → Commands & Expansion → Local Chinese Proofreading (Preview)** and choose **All eligible apps** or **Selected apps**. Refine checks committed Chinese the host editor can verify, including input method commits, paste, dictation, and text expansion. It skips protected fields, search and address bars, and apps excluded by privacy settings. Use the icon beside the editor or **Check Current App** in the status menu to see which sentences were checked or why checking is unavailable.

Hover over an underline or press `⌃⇧⌘P` to see live suggestions. In a list with several suggestions, select a row with `⌃⇧⌘1`, `⌃⇧⌘2` or `⌃⇧⌘3`. Press `⌃⇧⌘I` to insert the suggestion text or `⌃⇧⌘R` to replace the marked text. In TextEdit, select the exact marked text before pressing Tab as shown on the hover card. Browsers keep native Tab behavior. A verified edit can be undone. If the write cannot be verified, you can copy the corrected sentence. For a manual check, select text and choose **Proofread Selected Text Locally (Preview)** from the status menu. The installer uses a separate proofreading model. Missing files download on demand. You can also import a legacy app, installer, or the standalone archive. The fast checker works offline once the model has been verified and loaded.

The download above is the published v2.16.3. Its release notes describe that version’s host coverage and model installation. [Host coverage and upgrade instructions for the current source](docs/LOCAL-PROOFREADING.md#english-usage-and-upgrade)

## What can you do with a double M?

| What you're doing | Try this |
| --- | --- |
| **Revising a sentence** | Select a sentence in Apple Notes or a supported text field. Press `M` twice quickly, then `T` to translate. Press `R` to replace the sentence. To keep the original, place the caret at the end of the selection and press `⌃⇧⌘I` with the same result open. |
| **Drafting at the cursor** | Place the cursor in an editor with no text selected. Press `M` twice, type “Draft an email confirming our meeting,” and press Return. Press `F` and ask “Make it Friday afternoon and keep the tone casual.” Press `I` on the new result to insert it at the original cursor. |
| **Reading a web page or chat reply** | Select a passage, press `M` twice, and choose Summarize, Explain, or Translate. Press `O` to switch between the original and the answer, or `C` to copy the version you're viewing. |

**Writing tools start in Apple Notes by default.** To use them in an Orca chat draft, a browser, or another app, go to **Settings → Commands & Expansion → Selection Writing Tools** and set **Scope** to **All Apps**. You can allow or exclude particular apps and pause the global tools.

**Write back to the address bar in v2.15.0 (build 26).** In the Chrome or Safari address and search bar, select all or part of the text. From the result, press `R` to replace the selection or `A` to append after it. With just a cursor, press `M` twice to draft and `I` to insert at the original position. The browser keeps the address or search unsubmitted. Escape preserves the original input. Unselected address-bar text stays on your Mac. If the launcher is missing, leave the target window in front and choose **Check Current App** from the menu bar to see permissions, scope and available actions. [Local acceptance results](docs/validation/writing-tools-25.1.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/selection-launcher-dark.png">
  <img src="docs/images/selection-launcher-light.png" width="198" height="32" alt="The floating Copilot Writing Tools launcher showing the MM shortcut">
</picture>

**v2.16.0 adds Markdown previews and a resizable tool window.** Drag an edge or corner to resize the panel. Results and follow-ups keep your chosen size. Scroll above the action buttons to read a long result. [Narrow-window and writeback checks (Chinese)](docs/validation/tool-results-2.16.0.md)

### Explain a selection in context (2.14)

Select “eviction” and press `M` twice. Expand **Context** below the excerpt to preview what Explain will send. Starting in v2.14.1, **Source** defaults to on if you have no saved options for this app. It includes the app name and title when they can be verified. **Nearby text** appears only when the selection has verified text before or after it in the same paragraph. It defaults to off. Turn off **Title** to keep just the app name, or turn off **Source** to omit both. A Redis note title can help identify key eviction. If the paragraph mentions kubelet and Pods, enable **Nearby text** to help identify Kubernetes eviction. Press `E` to send. **Remember Explain options for this app** saves your choices across selections and upgrades.

Nearby text comes from the same editor and paragraph, at most one sentence on each side and 300 visible characters combined. Apple Notes uses the editor, range and verified note identity. Safari and Chrome rely on the active page’s accessibility elements, so title and nearby text availability varies. Orca can use a verified composer; neighboring chat messages are excluded. Read-only pages may provide fewer fields. An unbound Services selection sends only the selected text. Explain rechecks its reference before sending and regenerating and drops fields it can no longer verify. The app holds reference text in memory and omits optional fields containing links or paths. Write actions still target the original selection. [Synthetic evaluation and host verification](docs/validation/explain-2.14.0.md)

### Working with a result

- After selecting text, press `M` twice or click the floating launcher. Choose Proofread, Polish, Shorten, Summarize, Translate, or Explain, or press `I` and type your own instruction. Translate defaults to English for Chinese text and to Simplified Chinese for other languages. For a different target, try “Translate into Japanese.”
- Results open in **Preview (P)**. Press **E** to edit the Markdown draft and **Esc** to preview your edits. With a source selection, **O** shows the original and **D** shows line-by-line changes. Press the same key again to return to the draft. While typing a draft or follow-up, letters and input-method keys go to the editor. **Copy Result** copies the current draft, including its Markdown.
- In the result panel’s command mode, press `I` or `A` to insert and `R` to replace. Use `⌃⇧⌘I` and `⌃⇧⌘R` while editing a draft or follow-up, or with focus in the original field. If the original text is still selected, place the caret at the end of that selection and press `⌃⇧⌘I` with the same result open. Replace requires the verified original selection. For live proofreading, select the exact marked text. Press `G` to regenerate. [Shortcut table and compatibility](docs/validation/writeback-selected-end-review.md#english)
- Choose **Follow Up** to continue with the preceding questions and answers. A custom prompt started without a selection can first draft and then shorten, and a translation or polish result can keep refining terminology, tone, or length with `F`. If you edited the last answer, the follow-up uses your edited version. Press `B` to return to the instruction or tools.
- In Apple Notes, **Notes Formatting** also offers native headings, lists, and other formatting. Apps that support macOS text services can open the tools from **Services → Process Selected Text with NotesCopilot**. [Selection behavior and host compatibility (Chinese)](docs/WRITING-TOOLS.md)

![A Custom Prompt result with Preview (P), Edit (E), Original (O), and Show Changes (D) above the draft](docs/validation/result-shortcuts-2.16.1/custom-prompt-en.png)

## Install and try it

1. Use an **Apple silicon Mac running macOS 13 or later**. Download the DMG above, drag `NotesCopilot.app` to Applications, then open it from there. If macOS displays a security warning, see the last section.
2. Choose a model provider in Settings, enter credentials if required, and click **Save Profiles**. Supported providers include DeepSeek, Kimi, Qwen, OpenAI, OpenRouter, SiliconFlow, and custom OpenAI-compatible endpoints. You can also connect to local Ollama, LM Studio, llama.cpp, and vLLM services.
3. Enable NotesCopilot in **System Settings → Privacy & Security → Accessibility** so it can read selections and respond to the shortcut. Select a sentence in the body of an Apple Notes note and try `M`, `M`, `T`.

The menu bar provides access to the AI panel, library, and settings. In **Settings → General & Diagnostics**, test the model connection, check permissions, and choose English, Simplified Chinese, or Follow System.

**In-app updates.** Starting with v2.13.0, choose **Download and Restart** from the menu bar, the update reminder, or **Settings → General & Diagnostics → Updates**. You can cancel during the download. NotesCopilot verifies the DMG’s SHA-256 checksum, the app version, and its code signature, then replaces the installed copy and starts the new version. It keeps the old copy until the new one starts successfully. If the installation location or permissions require a manual update, use Settings to find the downloaded DMG or visit the releases page. Automatic checks run daily by default. Installation starts when you choose it.

When upgrading from v2.12.0 or earlier, download the DMG using the existing update flow, quit NotesCopilot, then drag the new copy into Applications to replace the old one.

## Apple Notes and menu bar features

| Feature | What it does |
| --- | --- |
| **AI panel** · `⇧⌘Space` | Chat about the current note, a selection, or an attachment. Stream answers, switch between rendered Markdown and source, read code blocks, tables, and checklists, and write rich text back to Notes. Each model has settings for temperature, output limit, and reasoning effort. The panel restores the most recent chat and keeps partial output if you stop generation. Changing the note source or model profile starts a new chat. |
| **Slash commands and text expansion** | Type `/` in Notes, filter by `/ai`, `/markdown`, `/templates`, or `/tools`, then use the arrow keys and Return to run a command. Save frequently used text as keyword expansions. |
| **Templates** | Insert reusable content from the **Templates** folder in Apple Notes or from local templates. Include dates, selected text, input prompts, and AI variables. Notes templates refresh when edited and take precedence over local templates with the same name. |
| **Note Library** | Search notes locally, filter by folder or tag, see highlighted matches, preview Markdown, and export notes. |
| **Links with page titles** | Paste a URL in Notes and type a space to turn it into a link labeled with the page title. |

![NotesCopilot model settings for cloud and local providers](docs/images/preview-magpie.png)

## Permissions and data

- **Accessibility** lets NotesCopilot read a selection, identify a writable cursor, handle shortcuts, and write back. **Automation** lets it confirm the active note and create or edit notes through Apple Events. The local library and Notes templates use **Full Disk Access** to read the Notes database.
- A model request starts when you choose a tool or submit an instruction. Selection tools send the instruction and selected text. A standalone prompt sends your question, and follow-ups include recent turns from that conversation. The main AI panel can include note content, recent conversation, or attachments depending on the context you choose. API keys are stored in local app preferences with your model profiles.
- When URL title conversion is enabled, the app visits the page to resolve its title. Shared local cookies or open browser tabs may be used as fallbacks. [User guide (Chinese)](docs/USAGE.md)

## Build from source

Use the Xcode command-line tools to build the native app. The default output is `build/NotesCopilot.app`. Set `NC_BUILD_OUTPUT` to choose another path or `NC_CODESIGN_IDENTITY` to choose a signing identity.

```bash
git clone https://github.com/m0nkee/notescopilot.git
cd notescopilot
./build.sh
scripts/run-tests.sh
scripts/check-ui.sh
scripts/check-startup.sh
```

In a graphical session with Accessibility permission, you can also check cross-app text fields, macOS Services, and the release package.

```bash
NC_TEST_INPUT_FIELDS=1 NC_TEST_SYSTEM_SERVICE=1 scripts/check-startup.sh
NC_BUILD_OUTPUT=build/release/NotesCopilot.app ./build.sh
scripts/package-dmg.sh
```

With an Apple-issued code signing identity, run `scripts/check-update-install.sh` to test installation, restart, and rollback in an isolated directory.

[Architecture (Chinese)](docs/ARCHITECTURE.md) · [Validation (Chinese)](docs/VALIDATION.md) · [Changelog](CHANGELOG.md) · [MIT license](LICENSE)

## Known limitations and troubleshooting

**macOS says it cannot check the app for malicious software on first launch.** The release is signed with an Apple Development certificate and has yet to receive Apple notarization. If you obtained the DMG from this project's GitHub release and its SHA-256 matches the checksum for that version, dismiss the initial alert with **Done**. Open **System Settings → Privacy & Security**, find NotesCopilot in the Security section, choose **Open Anyway**, and confirm the system prompt. This option appears after you attempt to open the app. [Apple's guide to opening apps on your Mac](https://support.apple.com/en-us/102445)

**Double M does nothing in another app.** Check that the scope is **All Apps**, that your app is allowed, and that the installed copy of NotesCopilot has Accessibility permission. A single `M` types normally. With the built-in macOS Pinyin input method, finish composing or choosing a candidate before tapping `M` twice. Secure text fields are skipped.

**I can copy the answer, but Append, Replace, or Insert is unavailable.** Read-only web pages and chat replies support reading and copying. To write, NotesCopilot must be able to verify the original editor, its contents, and the selection or cursor. Switching windows, moving the cursor, or editing the source can invalidate that target. Copy the answer, or reopen the tools at the intended position. Some custom editors expose limited information through macOS Accessibility.

**I can't see the menu bar icon.** Press `⇧⌘Space` to bring up the AI panel, or reopen NotesCopilot from Applications to restore its window.
