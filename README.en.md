<div align="center">

<img src="assets/AppIcon.png" width="80" alt="NotesCopilot icon" />

# NotesCopilot

**Select a sentence, tap M twice, then review and copy the translation.**<br>
**Need a first draft? With no text selected, tap M twice to ask, follow up, and copy your draft.**

A native writing tool for Apple Notes and other Mac apps. Connect your own cloud or local model.

[Download v2.21.0 for Apple silicon](https://github.com/m0nkee/notescopilot/releases/download/v2.21.0/NotesCopilot-2.21.0-arm64.dmg) · [Release notes](https://github.com/m0nkee/notescopilot/releases/tag/v2.21.0) · [SHA-256](https://github.com/m0nkee/notescopilot/releases/download/v2.21.0/NotesCopilot-2.21.0-arm64.dmg.sha256) · [简体中文](README.md)

</div>

## What can you do with a double M?

| What you're doing | Try this |
| --- | --- |
| **Revising a sentence** | Select a sentence in Apple Notes or a supported text field. Press `M` twice quickly, then `T` to translate. Copy the translation and paste it over the selected sentence or at the selection’s end in the original editor. |
| **Drafting at the cursor** | Place the cursor in an editor with no text selected. Press `M` twice, type “Draft an email confirming our meeting,” and press Return. Press `F` and ask “Make it Friday afternoon and keep the tone casual.” Copy the new result and paste it in the original editor. |
| **Reading a web page or chat reply** | Select a passage, press `M` twice, and choose Summarize, Explain, or Translate. Press `O` to switch between the original and the answer, or `C` to copy the version you're viewing. |

**Writing tools start in Apple Notes by default.** To use them in an Orca chat draft, a browser, or another app, go to **Settings → Commands & Expansion → Selection Writing Tools** and set **Scope** to **All Apps**. You can allow or exclude particular apps and pause the global tools.

**Historical address-bar acceptance in v2.15.0 (build 26).** In the Chrome or Safari address and search bar, select all or part of the text. From the result, press `R` to replace the selection or `A` to append after it. With just a cursor, press `M` twice to draft and `I` to insert at the original position. The browser keeps the address or search unsubmitted. Escape preserves the original input. Unselected address-bar text stays on your Mac. If the launcher is missing, leave the target window in front and choose **Check Current App** from the menu bar to see permissions, scope and available actions. [Local acceptance results](docs/validation/writing-tools-25.1.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/selection-launcher-dark.png">
  <img src="docs/images/selection-launcher-light.png" width="198" height="32" alt="The floating Copilot Writing Tools launcher showing the MM shortcut">
</picture>

**v2.16.0 adds Markdown previews and a resizable tool window.** Drag an edge or corner to resize the panel. Results and follow-ups keep your chosen size. Scroll above the action buttons to read a long result. [Narrow-window and writeback checks (Chinese)](docs/validation/tool-results-2.16.0.md)

### Skills & Memory (2.19)

The 2.22.0 release candidate shares one encrypted snippet library across Writing Tools, follow-ups, the AI panel, Notes slash commands, templates, Services and configured browser fields. Choose **Use Memory on Next Action** in the current workflow or **Use Local Memory…** in a Notes command confirmation. Each request starts with zero snippets selected. Pick up to two and check the materials and model before sending. Replies that use memory remain available in the current conversation. To continue from one, review and explicitly attach the previous draft. [Usage guide](docs/USAGE.md#copilot-共用本机记忆)

Select text, open Writing Tools, and click `+` beside the instruction field. Choose Draft a Reply, an enabled plain-text custom command, or enter your own instructions. Use **Settings → General & Diagnostics → Manage Local Memory** to save, search, edit, copy or delete encrypted snippets. Each draft starts with zero snippets selected. Choose up to two and expand **Materials** to verify what the request will include.

Choose an installed offline model in Ollama (11434) or LM Studio (1234) without an API key. Choose **Generate Locally** to generate once, then review, edit or copy the draft. Memory management and copying work when the service is unavailable. Ordinary writing continues to use its existing model settings.

### Explain a selection in context (2.14)

Select “eviction” and press `M` twice. Open **Explain Reference** next to **Explain** to see what the request includes. Explain starts with only the selection and instruction. You can choose verified fields for the source app, title, or nearby text. **Remember Explain options for this app** saves your choices across selections and upgrades.

Nearby text comes from the same editor and paragraph, at most one sentence on each side and 300 visible characters combined. Apple Notes uses the editor, range and verified note identity. Safari and Chrome rely on the active page’s accessibility elements, so title and nearby text availability varies. Orca can use a verified composer; neighboring chat messages are excluded. Read-only pages may provide fewer fields. An unbound Services selection sends only the selected text. Explain rechecks reference fields before sending. If those fields or the destination change, regenerate returns to the material chooser for confirmation. The app holds reference text in memory and omits optional fields containing links or paths. You can copy the explanation and paste it back into the host app. [Synthetic evaluation and host verification](docs/validation/explain-2.14.0.md)

### Working with a result

- After selecting text, press `M` twice or click the floating launcher. Choose Proofread, Polish, Shorten, Summarize, Translate, or Explain, or press `I` and type your own instruction. Translate defaults to English for Chinese text and to Simplified Chinese for other languages. For a different target, try “Translate into Japanese.”
- Results open in **Preview (P)**. Press **E** to edit the Markdown draft and **Esc** to preview your edits. With a source selection, **O** shows the original and **D** shows line-by-line changes. Press the same key again to return to the draft. While typing a draft or follow-up, letters and input-method keys go to the editor. **Copy Result** copies the current draft, including its Markdown.
- Copy the result and paste it in the original editor. Place the caret at the selection’s end to append or select the exact text you want to replace. `I`, `A` and `R` in result-panel command mode display these instructions. Press `G` to regenerate. [Shortcut table and compatibility](docs/validation/writeback-selected-end-review.md#english)
- Choose **Follow Up** to continue with the preceding questions and answers. A custom prompt started without a selection can first draft and then shorten, and a translation or polish result can keep refining terminology, tone, or length with `F`. If you edited the last answer, the follow-up uses your edited version. Press `B` to change tools and `Esc` to return to your draft. Stop Follow-up keeps the draft and the follow-up text.
- In Apple Notes, **Notes Formatting** also offers native headings, lists, and other formatting. Apps that support macOS text services can open the tools from **Services → Process Selected Text with NotesCopilot**. [Selection behavior and host compatibility (Chinese)](docs/WRITING-TOOLS.md)

![A Custom Prompt result with Preview (P), Edit (E), Original (O), and Show Changes (D) above the draft](docs/validation/result-shortcuts-2.16.1/custom-prompt-en.png)

## Install and try it

1. Use an **Apple silicon Mac running macOS 13 or later**. Download the DMG above, drag `NotesCopilot.app` to Applications, then open it from there. If macOS displays a security warning, see the last section.
2. Choose a model provider in Settings, enter credentials if required, then click **Test Connection** on the profile card. The test sends the sample message shown on the card. Supported providers include DeepSeek, Kimi, Qwen, OpenAI, OpenRouter, SiliconFlow, and custom OpenAI-compatible endpoints. You can also connect to local Ollama, LM Studio, llama.cpp, and vLLM services.
3. Enable NotesCopilot in **System Settings → Privacy & Security → Accessibility** so it can read selections and respond to the shortcut. Select a sentence in the body of an Apple Notes note and try `M`, `M`, `T`.

The menu bar provides access to the AI panel, library, and settings. In **Settings → General & Diagnostics**, check permissions and choose English, Simplified Chinese, or Follow System.

**In-app updates.** Starting with v2.13.0, choose **Download and Restart** from the menu bar, the update reminder, or **Settings → General & Diagnostics → Updates**. You can cancel during the download. NotesCopilot verifies the DMG’s SHA-256 checksum, the app version, and its code signature, then replaces the installed copy and starts the new version. It keeps the old copy until the new one starts successfully. If the installation location or permissions require a manual update, use Settings to find the downloaded DMG or visit the releases page. Automatic checks run daily by default. Installation starts when you choose it.

When upgrading from v2.12.0 or earlier, download the DMG using the existing update flow, quit NotesCopilot, then drag the new copy into Applications to replace the old one.

## Apple Notes and menu bar features

| Feature | What it does |
| --- | --- |
| **AI panel** · `⇧⌘Space` | Chat about the current note, a selection, or an attachment. Stream answers, switch between rendered Markdown and source, read code blocks, tables, and checklists, copy the result, or save it as a new note. Each model has settings for temperature, output limit, and reasoning effort. The panel restores the most recent chat and keeps partial output if you stop generation. Changing the note source or model profile starts a new chat. |
| **Slash commands and text expansion** | Type `/` in Notes, filter by `/ai`, `/markdown`, `/templates`, or `/tools`, then use the arrow keys and Return to run a command. If a template and command share a name, choose one in the menu. A direct AI command uses its instruction and the verified source text. Pending materials and conversation history stay in the main panel. |
| **Templates** | Insert reusable content from the **Templates** folder in Apple Notes or from local templates. Include dates, selected text, input prompts, and AI variables. Notes templates refresh when edited and take precedence over local templates with the same name. |
| **Note Library** | Search notes locally, filter by folder or tag, see highlighted matches, preview Markdown, and export notes. |
| **Links with page titles** | Paste a URL in Notes and type a space to turn it into a link labeled with the page title. |

![NotesCopilot model settings for cloud and local providers](docs/images/preview-magpie.png)

## Permissions and data

- **Accessibility** enables the selection button, Double M, Notes slash commands, and text expansion. **Notes Automation** is used to create new notes and verify targets for supported template actions. **Full Disk Access** is used for the note library and Notes templates. You can type a task in the AI panel and copy the result without granting these permissions.
- A model request starts when you choose a tool or submit an instruction. Selection tools send the instruction and selected text. Explain can include the reference fields selected next to that tool. The main panel shows the model, destination, and materials next to Generate. A standalone prompt sends your question, and follow-ups include recent turns from that conversation. The main AI panel can include note content, recent conversation, or attachments depending on the context you choose. API keys are stored in local app preferences with your model profiles.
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

**Double M does nothing in another app.** Check that the scope is **All Apps**, that your app is allowed, and that the installed copy of NotesCopilot has Accessibility permission. A single `M` types normally. With the built-in macOS Pinyin input method, finish composing or choosing a candidate before tapping `M` twice within 0.35 seconds. You can also click the selection button or use macOS Services. Secure text fields are skipped.

**Which text does Copy use?** Copy Result copies the full current draft, including edits and Markdown syntax. In Original Selection, `C` and Copy Original Selection copy the original text. During editing, `⌘C` copies the highlighted text. Paste the result in the source app to apply it.

**I can't see the menu bar icon.** Press `⇧⌘Space` to bring up the AI panel, or reopen NotesCopilot from Applications to restore its window.
