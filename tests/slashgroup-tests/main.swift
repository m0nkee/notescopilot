// 斜杠面板分组展示 + 格式检查命令 单元测试
// 编译：swiftc -o slashgroup-tests main.swift ../../src/Chat.swift ../../src/Slash.swift ../../src/SlashSuggest.swift ../../src/NotesBridge.swift ../../src/FrontmostTracker.swift ../../src/FormatBridge.swift ../../src/TemplateEngine.swift ../../src/SelectionAI.swift
// 运行：./slashgroup-tests
import Foundation
import AppKit

var pass = 0, fail = 0
func check(_ cond: Bool, _ name: String) {
    if cond { pass += 1; print("PASS  \(name)") }
    else { fail += 1; print("FAIL  \(name)") }
}

// ---- 0. 命令缓存与自定义 AI 命令 ----
do {
    let first = buildSlashCommands()
    let second = buildSlashCommands()
    check(first.map(\.id) == second.map(\.id), "命令清单缓存复用同一批实例")
    let oldCommands = CustomAICommandStore.commands
    let oldTemplates = TemplateStore.templates
    defer {
        CustomAICommandStore.commands = oldCommands
        TemplateStore.templates = oldTemplates
    }
    CustomAICommandStore.commands = [
        CustomAICommand(name: "weekly", prompt: "请整理成周报"),
        CustomAICommand(name: "disabled", prompt: "不会出现", enabled: false)
    ]
    let commands = buildSlashCommands()
    let weekly = commands.first { $0.name == "weekly" }
    check(weekly?.group == .ai && weekly?.alias == "weekly", "自定义 AI 命令进入 AI 分组并可按别名输入")
    if case .run(let instruction)? = weekly?.action {
        check(instruction.prompt(for: "") == "请整理成周报", "自定义 AI 命令保留原提示词")
    } else { check(false, "自定义 AI 命令保留原提示词") }
    check(commands.contains { $0.name == "disabled" } == false, "禁用的自定义命令不出现在命令面板")
    CustomAICommandStore.commands = oldCommands
    check(buildSlashCommands().contains { $0.name == "weekly" } == false, "删除自定义命令后立即失效缓存")
    CustomAICommandStore.commands = [
        CustomAICommand(name: "bad name", prompt: "invalid"),
        CustomAICommand(name: "slash/name", prompt: "invalid"),
        CustomAICommand(name: "back\\slash", prompt: "invalid"),
        CustomAICommand(name: "weekly", prompt: "first"),
        CustomAICommand(name: "WEEKLY", prompt: "duplicate"),
        CustomAICommand(name: "polish", prompt: "conflict")
    ]
    let filteredCommands = buildSlashCommands()
    check(!filteredCommands.contains { $0.name == "bad name" || $0.name == "slash/name" || $0.name == "back\\slash" },
          "自定义命令拒绝空格和斜杠")
    check(CustomAICommand.hasValidName("weekly", existing: [CustomAICommand(name: "WEEKLY", prompt: "x")]) == false
          && !filteredCommands.contains { $0.detail.contains("first") || $0.detail.contains("duplicate") },
          "自定义命令名不允许重复")
    check(!filteredCommands.contains { $0.name == "polish" && $0.detail.contains("conflict") },
          "自定义命令不覆盖内置命令")
}

do {
    let defaults = UserDefaults.standard
    let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
    var preferences = previous
    let command = buildSlashCommands().first { $0.alias == "polish" }

    preferences[L10n.preferenceKey] = AppLanguage.english.rawValue
    defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
    check(command?.displayName == "Polish" && command?.detail == "Make the text clearer and more professional",
          "缓存命令可显示英文标题和说明")
    check(AXSlashWatcher.matchSlashToken("/polish")?.id == command?.id
          && AXSlashWatcher.matchSlashToken("/润色")?.id == command?.id,
          "英文界面下沿用英文别名和中文命令名")

    preferences[L10n.preferenceKey] = AppLanguage.simplifiedChinese.rawValue
    defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
    check(command?.displayName == "润色" && command?.detail == "让文字更通顺专业"
          && AXSlashWatcher.matchSlashToken("/polish")?.id == command?.id,
          "切回中文即时更新原有命令清单且保留英文别名")
}

do {
    let previousTemplates = TemplateStore.templates
    let previousCommands = CustomAICommandStore.commands
    defer {
        TemplateStore.templates = previousTemplates
        CustomAICommandStore.commands = previousCommands
    }
    let staticPolish = TemplateNote(name: "polish", content: "synthetic static template")
    TemplateStore.templates = [staticPolish]
    CustomAICommandStore.commands = (1...7).map { CustomAICommand(name: "polish\($0)", prompt: "synthetic \($0)") }
    let commands = buildSlashCommands()
    check(SlashQuery.isReservedTemplateName("polish", commands: commands) &&
          SlashQuery.isReservedTemplateName("po-lish", commands: commands) &&
          SlashQuery.isReservedTemplateName("templates", commands: commands),
          "现有命令、正规化别名和分类键均保留")
    check(AXSlashWatcher.matchAXSlashTail("正文 /polish ") == nil &&
          AXSlashWatcher.matchAXSlashTail("正文 /pol ") == nil &&
          AXSlashWatcher.activeSlashQuery("正文 /polish ") == "/polish ",
          "同名固定模板不能静默发送 AI，按空格后仍可显式选择")
    let rows = SlashSuggestPanel.buildRows(AXSlashWatcher.suggestCandidates(for: "/polish "))
    check(SlashSuggestPanel.initialCmdRow(for: "/polish ", rows: Array(rows.prefix(9)), commands: commands) == nil &&
          SlashQuery.requiresExplicitSelection("/pol", commands: commands),
          "冲突建议用完整候选判断，截断界面不产生默认执行行")
    for query in ["/polish", "/POLISH ", "/PoL", "/POL "] {
        let choices = AXSlashWatcher.suggestCandidates(for: query)
        check(choices.count == 9 && choices.contains { $0.group == .template },
              "长菜单可滚动发现同名模板 \(query)")
    }
    check(AXSlashWatcher.matchAXSlashTail("正文 /POLISH\n") == nil &&
          AXSlashWatcher.matchAXSlashTail("正文 /PoL\t") == nil &&
          AXSlashWatcher.matchAXSlashTail("正文 /PoLiSh7 ")?.cmd.name == "polish7",
          "大小写混用的空格和回车只直接触发唯一的精确命令")
    let template = AXSlashWatcher.suggestCandidates(for: "/templates polish").first
    if case .insertTemplate(let selected)? = template?.action {
        check(selected == staticPolish, "同名旧模板保留并能从模板分类显式选用")
    } else {
        check(false, "同名模板应仍可选择")
    }
    check(AXSlashWatcher.matchAXSlashTail("正文 /summarize ")?.cmd.group == .ai,
          "无冲突的斜杠命令继续直接执行")
    TemplateStore.templates = [.init(name: "daily", content: "exact template")]
    CustomAICommandStore.commands = [.init(name: "dailyAI", prompt: "prefix only")]
    let dailyCommands = buildSlashCommands()
    let daily = AXSlashWatcher.suggestCandidates(for: "/DAILY")
    let dailyRows = SlashSuggestPanel.buildRows(daily)
    let highlighted = SlashSuggestPanel.initialCmdRow(for: "/DAILY", rows: dailyRows, commands: dailyCommands)
    if let highlighted, case .cmd(let command) = dailyRows[highlighted] {
        check(command.group == .template && daily.first?.id == command.id,
              "精确模板仍优先于同前缀 AI，即使 Notes 把 AI 分组排在前面")
    } else { check(false, "精确模板应该高亮") }
}

// ---- 1. group 由 action 推导 ----
do {
    let cmds = buildSlashCommands()
    check(cmds.first { $0.name == "润色" }?.group == .ai, "润色 → AI 优化组")
    check(cmds.first { $0.name == "标题样式" }?.group == .markdown, "标题样式 → Markdown 格式组")
    check(cmds.first { $0.name == "表格" }?.group == .markdown, "表格 → Markdown 格式组")
    check(cmds.first { $0.name == "新会话" }?.group == .tool, "新会话 → 工具组")
    check(cmds.first { $0.name == "设置" }?.group == .tool, "设置 → 工具组")

    let old = TemplateStore.templates
    defer { TemplateStore.templates = old }
    TemplateStore.templates = [TemplateNote(name: "Sign-off", content: "——", builtin: true)]
    check(buildSlashCommands().first { $0.name == "Sign-off" }?.group == .template, "用户模板 → 模板组")
}

// ---- 2. 新增「格式检查」命令 ----
do {
    let cmd = buildSlashCommands().first { $0.name == "格式检查" }
    check(cmd != nil, "格式检查命令存在")
    check(cmd?.group == .ai, "格式检查归 AI 优化组")
    check(cmd?.alias == "format", "格式检查别名 format")
    let prompt = cmd.map { cmd -> String in
        if case .run(let p) = cmd.action { return p.prompt(for: "") } else { return "" }
    } ?? ""
    check(prompt.contains("格式问题") && prompt.contains("不要直接改写"), "格式检查提示词完整（列清单不改写）")
}

// ---- 3. buildRows 分组头与排序（注入已知模板保证 4 组齐全）----
do {
    let old = TemplateStore.templates
    defer { TemplateStore.templates = old }
    TemplateStore.templates = [TemplateNote(name: "Sign-off", content: "——", builtin: true)]
    let cmds = buildSlashCommands()
    let rows = SlashSuggestPanel.buildRows(cmds)
    let headers = rows.enumerated().filter { $0.element.isHeader }
    check(headers.count == 4, "全量命令产生 4 个分组头")
    // 分组顺序 = displayOrder
    let order = headers.compactMap {
        if case .header(let g) = $0.element { return g } else { return nil }
    }
    check(order == SlashGroup.displayOrder, "分组顺序与 displayOrder 一致")
    // 每个分组头后面紧跟命令行，无空组
    var ok = true
    for (i, _) in headers where i + 1 >= rows.count || rows[i + 1].isHeader { ok = false }
    check(ok, "每个分组头后至少一条命令")
    // 第一条命令行索引
    check(SlashSuggestPanel.firstCmdRow(in: rows) == 1, "首个命令行 = 索引 1（头后）")
}

// ---- 4. 键盘导航跳过分组头 ----
func navTests() {
    let old = TemplateStore.templates
    defer { TemplateStore.templates = old }
    TemplateStore.templates = [TemplateNote(name: "Sign-off", content: "——", builtin: true)]
    let rows = SlashSuggestPanel.buildRows(buildSlashCommands())
    // 取 Markdown 组头（第二个分组头）
    let headerIdx = rows.indices.filter { rows[$0].isHeader }
    guard headerIdx.count >= 2 else { check(false, "至少两个分组头"); return }
    let mdHeader = headerIdx[1]
    check(true, "MD 组头存在（索引 \(mdHeader)）")
    // 从 AI 组最后一条命令 ↓ 应跳过 MD 组头直达 MD 第一条命令
    let cross = SlashSuggestPanel.nextCmdRow(from: mdHeader - 1, delta: +1, rows: rows)
    check(cross == mdHeader + 1, "↓ 跨组跳过分组头（\(mdHeader-1) → \(cross ?? -1)）")
    let back = SlashSuggestPanel.nextCmdRow(from: mdHeader + 1, delta: -1, rows: rows)
    check(back == mdHeader - 1, "↑ 跨组跳过分组头")
    check(SlashSuggestPanel.nextCmdRow(from: rows.count - 1, delta: +1, rows: rows) == nil,
          "末行 ↓ 无下一命令行（nil）")
    check(SlashSuggestPanel.nextCmdRow(from: 0, delta: -1, rows: rows) == nil,
          "首行 ↑ 无上一命令行（nil）")
}
do { navTests() }

// ---- 5. 空查询各分组取前 5 ----
do {
    let list = AXSlashWatcher.suggestCandidates(for: "/")
    let groups = Dictionary(grouping: list, by: \.group)
    check(groups[.ai]?.count == 5, "空查询 AI 组 5 条")
    check(groups[.markdown]?.count == 5, "空查询 Markdown 组 5 条")
    check(groups[.tool]?.count == 5, "空查询 工具组 5 条")
    check(groups[.template] == nil || (groups[.template]?.count ?? 0) <= 5, "模板组 ≤5 条")
}

// ---- 6. 过滤查询仍可命中格式检查 ----
do {
    let old = TemplateStore.templates
    let oldNotes = TemplateStore.notesTemplates
    defer {
        TemplateStore.templates = old
        TemplateStore.updateNotesTemplates(oldNotes)
    }
    TemplateStore.updateNotesTemplates([])
    TemplateStore.templates = (1...12).map { TemplateNote(name: "Entry-\($0)", content: "body \($0)") }
    let category = AXSlashWatcher.suggestCandidates(for: "/templates")
    check(category.count == 12 && category.allSatisfy { $0.group == .template },
          "/templates 列出全部模板，超过默认五项与八项上限")
    let commands = buildSlashCommands()
    if let translate = AXSlashWatcher.matchSlashToken("/translate"), case .run(let instruction) = translate.action {
        check(instruction == .translate && translate.detail == WritingInstruction.translationHint,
              "/translate 的动作和说明都使用自动翻译方向")
    } else { check(false, "缺少 /translate AI 指令") }
    for (query, group) in [("/template", SlashGroup.template), ("/模板", .template), ("/模版", .template),
                           ("/ai", .ai), ("/markdown", .markdown), ("/tools", .tool), ("/工具", .tool)] {
        let result = AXSlashWatcher.suggestCandidates(for: query, limit: 1)
        check(result.count == commands.filter { $0.group == group }.count && result.allSatisfy { $0.group == group },
              "\(query) 展示完整分类并支持别名")
    }
    check(AXSlashWatcher.suggestCandidates(for: "/templates Entry").count == 12
          && AXSlashWatcher.suggestCandidates(for: "/templates Entry-12").map(\.name) == ["Entry-12"],
          "分类名后空格筛选模板，结果仍不截断")
    check(SlashQuery.candidates(for: "/templates", commands: commands).map(\.name) == category.map(\.name),
          "面板与 Notes 正文共用分类筛选结果")
    check(AXSlashWatcher.activeSlashQuery("正文 /templates ") == "/templates "
          && AXSlashWatcher.activeSlashQuery("正文 /templates Entry-12") == "/templates Entry-12",
          "分类后的空格继续保留菜单及筛选词")
    TemplateStore.templates.append(TemplateNote(name: "Daily Report", content: "daily body"))
    check(AXSlashWatcher.suggestCandidates(for: "/templates daily report").map(\.name) == ["Daily-Report"],
          "分类内可按含空格的原模板标题筛选")
    TemplateStore.templates.append(TemplateNote(name: "templates", content: "reserved category"))
    check(AXSlashWatcher.matchSlashToken("/templates") == nil
          && AXSlashWatcher.matchAXSlashTail("/templates ") == nil
          && AXSlashWatcher.matchAXSlashTail("/templates\n") == nil,
          "分类名即使与模板重名也不会由空格或回车直接执行")
    let rows = SlashSuggestPanel.buildRows(category)
    let initial = SlashSuggestPanel.initialCmdRow(for: "/templates", rows: rows, commands: commands)
    check(initial == nil, "分类列表初始不选中模板，直接回车不执行首项")
    var cursor = initial
    var visited: [String] = []
    while let next = SlashSuggestPanel.nextCmdRow(from: cursor, delta: 1, rows: rows) {
        cursor = next
        if case .cmd(let command) = rows[next] { visited.append(command.name) }
    }
    check(visited == category.map(\.name), "分类列表下方向键可遍历全部十二个模板并跳过标题")
    let last = SlashSuggestPanel.nextCmdRow(from: initial, delta: -1, rows: rows)
    check(last == rows.count - 1, "未选中时上方向键可从最后一个模板开始导航")
    let refreshedCommands = buildSlashCommands()
    let exact = SlashQuery.candidates(for: "/Entry-12", commands: refreshedCommands, limit: 8)
    check(SlashSuggestPanel.initialCmdRow(for: "/Entry", rows: rows, commands: commands) == nil &&
          SlashSuggestPanel.initialCmdRow(for: "/Entry-12", rows: SlashSuggestPanel.buildRows(exact),
                                           commands: refreshedCommands) == 1 &&
          SlashSuggestPanel.initialCmdRow(for: "/Entry-12", rows: rows, commands: refreshedCommands) == nil,
          "多个前缀项需要明确选择，唯一精确命令可保留默认选择")
}

do {
    check(AXSlashWatcher.suggestCandidates(for: "/format").contains { $0.name == "格式检查" }, "/format 命中格式检查")
    check(AXSlashWatcher.suggestCandidates(for: "/格式检查").contains { $0.name == "格式检查" }, "中文命令名命中")
    check(AXSlashWatcher.matchSlashToken("/format")?.name == "格式检查", "matchSlashToken 命中格式检查")
}

// 英文别名同时用于菜单展示、前缀筛选和 Notes 正文执行，不保留拼音别名。
do {
    let old = TemplateStore.templates
    defer { TemplateStore.templates = old }
    TemplateStore.templates = []
    let commands = buildSlashCommands()
    let routes: [(name: String, legacy: String, english: String, instruction: String)] = [
        ("续写", "xuxie", "continue", "续写"),
        ("总结", "zongjie", "summarize", "要点"),
        ("翻译", "fanyi", "translate", "翻译成英文"),
        ("润色", "runse", "polish", "润色"),
        ("解释", "jieshi", "explain", "关键概念"),
        ("扩写", "kuoxie", "expand", "扩展"),
        ("要点", "yaodian", "keypoints", "Markdown 列表"),
        ("标题", "biaoti", "titles", "3 个候选标题"),
    ]
    for route in routes {
        check(commands.first { $0.name == route.name }?.alias == route.english,
              "\(route.name) 菜单展示英文别名 /\(route.english)")
        let suggested = AXSlashWatcher.suggestCandidates(for: "/" + route.english)
        let partial = AXSlashWatcher.suggestCandidates(for: "/" + String(route.english.prefix(3)))
        check(suggested.first?.name == route.name && partial.contains { $0.name == route.name && $0.alias == route.english },
              "/\(route.english) 完整与前缀查询筛选对应命令")
        let matched = AXSlashWatcher.matchSlashToken("/" + route.english.uppercased())
        let correctAction: Bool
        if let matched, case .run(let instruction) = matched.action {
            correctAction = matched.name == route.name && instruction.prompt(for: "会议记录").contains(route.instruction)
        } else { correctAction = false }
        check(correctAction, "/\(route.english) 不区分大小写并匹配对应 AI 动作")
        let tail = AXSlashWatcher.matchAXSlashTail("合成段落 /\(route.english) ")
        check(tail?.cmd.name == route.name && tail?.cmd.alias == route.english
              && tail?.deleteCount == route.english.count + 2,
              "/\(route.english) 加空格执行保留正确目标与删除长度")
        check(AXSlashWatcher.matchSlashToken("/" + route.legacy) == nil
              && !AXSlashWatcher.suggestCandidates(for: "/" + route.legacy).contains { $0.name == route.name },
              "旧拼音 /\(route.legacy) 不再匹配或筛选内置命令")
    }
    let aliases = commands.map { $0.alias.lowercased() }.filter { !$0.isEmpty }
    check(Set(aliases).count == aliases.count, "英文替换后所有内置别名互不冲突")
    let titleAction = AXSlashWatcher.matchSlashToken("/title")?.action
    if let titleAction, case .format(.title) = titleAction { check(true, "/title 保留 Notes 标题格式命令") }
    else { check(false, "/title 保留 Notes 标题格式命令") }
    let titleSuggestions = AXSlashWatcher.suggestCandidates(for: "/tit")
    check(titleSuggestions.contains { $0.alias == "titles" && $0.name == "标题" }
          && titleSuggestions.contains { $0.alias == "title" && $0.name == "标题样式" },
          "/tit 同时展示 AI 拟标题与 Notes 标题格式，完整命令各自可用")
}

// URL 路径不能抢先命中 /title 等命令并删掉用户的网址。
do {
    check(AXSlashWatcher.activeSlashQuery("https://example.com/title") == nil, "URL 路径不弹斜杠菜单")
    check(AXSlashWatcher.matchAXSlashTail("https://example.com/title ") == nil, "URL 路径与命令重名也不删除路径")
    check(AXSlashWatcher.matchAXSlashTail("https://title ") == nil, "URL 域名与命令重名也不触发")
    check(AXSlashWatcher.activeSlashQuery("www.example.com/body") == nil, "无协议 www URL 路径不弹菜单")
    check(AXSlashWatcher.matchAXSlashTail("段落 /title ")?.cmd.alias == "title", "普通行中斜杠命令仍可执行")
}

print("")
print(fail == 0 ? "全部通过：\(pass) 项" : "失败 \(fail) 项 / 共 \(pass + fail) 项")
exit(fail == 0 ? 0 : 1)
