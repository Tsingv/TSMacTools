import Foundation

public enum RuleField: String, Codable, Sendable, CaseIterable, Identifiable {
    case bundleID
    case domain
    case titleContains
    case urlContains

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bundleID: L10n.tr("App Bundle ID", zh: "应用 Bundle ID")
        case .domain: L10n.tr("Website Domain", zh: "网站域名")
        case .titleContains: L10n.tr("Window Title Contains", zh: "窗口标题包含")
        case .urlContains: L10n.tr("URL Contains", zh: "URL 包含")
        }
    }

    var specificity: Int {
        switch self {
        case .bundleID: 0
        case .domain: 1
        case .titleContains, .urlContains: 2
        }
    }
}

public enum RuleSource: String, Codable, Sendable {
    case user
    case builtin
}

public struct Rule: Hashable, Sendable {
    public var field: RuleField
    public var pattern: String
    public var categoryKey: String
    public var source: RuleSource

    public init(field: RuleField, pattern: String, categoryKey: String, source: RuleSource) {
        self.field = field
        self.pattern = pattern.lowercased()
        self.categoryKey = categoryKey
        self.source = source
    }

    public func matches(_ context: ActivityContext) -> Bool {
        switch field {
        case .bundleID:
            // Built-in app rules don't override a browser tab that has a known domain,
            // so unknown websites still go to domain rules / AI / heuristics.
            guard source == .user || context.domain == nil else { return false }
            return context.bundleID.lowercased() == pattern
        case .domain:
            guard let domain = context.domain else { return false }
            return domain == pattern || domain.hasSuffix("." + pattern)
        case .titleContains:
            return context.title?.lowercased().contains(pattern) ?? false
        case .urlContains:
            return context.url?.lowercased().contains(pattern) ?? false
        }
    }
}

public struct RuleEngine: Sendable {
    private let ordered: [Rule]

    public init(rules: [Rule]) {
        ordered = rules.sorted { a, b in
            if a.source != b.source { return a.source == .user }
            if a.field.specificity != b.field.specificity { return a.field.specificity > b.field.specificity }
            return a.pattern.count > b.pattern.count
        }
    }

    public func match(_ context: ActivityContext) -> Rule? {
        ordered.first { $0.matches(context) }
    }
}

// MARK: - Heuristic Category Guess

public enum CategoryGuess {
    public static func category(for context: ActivityContext, appStoreCategory: String? = nil) -> String {
        if let domain = context.domain { return category(forDomain: domain) }
        guard let appStoreCategory else { return "miscellaneous" }
        if appStoreCategory.hasSuffix("games") { return "gaming" }
        return appCategories[appStoreCategory] ?? "miscellaneous"
    }

    static func category(forDomain domain: String) -> String {
        if domain.hasSuffix(".edu") || domain.contains(".edu.") { return "learning" }
        var labels = domain.split(separator: ".")
        if labels.count > 1 { labels.removeLast() }
        let words = Set(labels.flatMap { $0.split(separator: "-") }.map(String.init))
        for (category, keywords) in domainKeywords where !words.isDisjoint(with: keywords) {
            return category
        }
        return "browsing"
    }

    private static let appCategories: [String: String] = [
        "business": "productivity",
        "developer-tools": "code",
        "education": "learning",
        "entertainment": "entertainment",
        "finance": "finance",
        "graphics-design": "design",
        "healthcare-fitness": "personal",
        "lifestyle": "personal",
        "medical": "personal",
        "music": "entertainment",
        "news": "entertainment",
        "photography": "design",
        "productivity": "productivity",
        "reference": "research",
        "social-networking": "social_media",
        "sports": "entertainment",
        "travel": "personal",
        "utilities": "utility",
        "video": "entertainment",
        "weather": "utility",
    ]

    private static let domainKeywords: [(String, Set<String>)] = [
        ("email", ["mail", "webmail", "inbox"]),
        ("video_conferencing", ["meet", "meeting", "zoom", "webex"]),
        ("messaging", ["chat", "messenger"]),
        ("code", ["git", "gitlab", "dev", "developer", "developers", "api", "console", "localhost"]),
        ("documenting", ["docs", "doc", "wiki", "documentation", "manual", "handbook"]),
        ("learning", ["learn", "course", "courses", "academy", "school", "tutorial", "edu", "university", "study"]),
        ("research", ["search", "scholar", "paper", "papers", "journal", "dictionary", "translate"]),
        ("finance", ["bank", "banking", "pay", "invest", "stock", "stocks", "finance", "tax", "wallet"]),
        ("shopping", ["shop", "store", "mall", "buy", "deals", "cart", "outlet"]),
        ("gaming", ["game", "games", "gaming"]),
        ("entertainment", ["tv", "video", "videos", "movie", "movies", "film", "anime", "manga", "comic", "music", "radio", "live", "stream", "news"]),
        ("social_media", ["social", "forum", "bbs", "community"]),
        ("admin", ["account", "accounts", "login", "signin", "sso", "auth", "admin"]),
    ]
}

// MARK: - Built-in Rules Catalog

public enum BuiltinRules {
    private static func app(_ bundleID: String, _ category: String) -> Rule {
        Rule(field: .bundleID, pattern: bundleID, categoryKey: category, source: .builtin)
    }

    private static func site(_ domain: String, _ category: String) -> Rule {
        Rule(field: .domain, pattern: domain, categoryKey: category, source: .builtin)
    }

    public static let all: [Rule] = [
        // Code & Terminals
        app("com.apple.dt.Xcode", "code"),
        app("com.microsoft.VSCode", "code"),
        app("com.microsoft.VSCodeInsiders", "code"),
        app("com.todesktop.230313mzl4w4u92", "code"), // Cursor
        app("com.exafunction.windsurf", "code"),
        app("dev.zed.Zed", "code"),
        app("com.sublimetext.4", "code"),
        app("com.jetbrains.intellij", "code"),
        app("com.jetbrains.intellij.ce", "code"),
        app("com.jetbrains.pycharm", "code"),
        app("com.jetbrains.WebStorm", "code"),
        app("com.jetbrains.goland", "code"),
        app("com.jetbrains.CLion", "code"),
        app("com.jetbrains.rider", "code"),
        app("com.jetbrains.datagrip", "code"),
        app("com.google.android.studio", "code"),
        app("com.apple.Terminal", "code"),
        app("com.googlecode.iterm2", "code"),
        app("com.mitchellh.ghostty", "code"),
        app("net.kovidgoyal.kitty", "code"),
        app("dev.warp.Warp-Stable", "code"),
        app("com.github.wez.wezterm", "code"),
        app("org.alacritty", "code"),
        app("com.docker.docker", "code"),
        app("com.postmanlabs.mac", "code"),
        app("com.tinyapp.TablePlus", "code"),
        app("com.github.GitHubClient", "code"),
        app("com.sublimemerge", "code"),
        app("com.anthropic.claudefordesktop", "code"),
        app("com.openai.chat", "research"),
        site("github.com", "code"),
        site("gitlab.com", "code"),
        site("bitbucket.org", "code"),
        site("stackoverflow.com", "code"),
        site("developer.apple.com", "code"),
        site("developer.mozilla.org", "code"),
        site("npmjs.com", "code"),
        site("pypi.org", "code"),
        site("crates.io", "code"),
        site("pkg.go.dev", "code"),
        site("vercel.com", "code"),
        site("cloudflare.com", "code"),
        site("console.aws.amazon.com", "code"),
        site("console.cloud.google.com", "code"),
        site("localhost", "code"),
        site("127.0.0.1", "code"),

        // Design
        app("com.figma.Desktop", "design"),
        app("com.bohemiancoding.sketch3", "design"),
        app("com.adobe.Photoshop", "design"),
        app("com.adobe.illustrator", "design"),
        app("com.adobe.AfterEffects", "design"),
        app("com.adobe.PremierePro", "design"),
        app("com.apple.FinalCut", "design"),
        app("com.pixelmatorteam.pixelmator.x", "design"),
        site("figma.com", "design"),
        site("dribbble.com", "design"),
        site("behance.net", "design"),
        site("canva.com", "design"),

        // Writing & Documenting
        app("md.obsidian", "writing"),
        app("com.apple.Notes", "writing"),
        app("com.apple.iWork.Pages", "writing"),
        app("com.microsoft.Word", "writing"),
        app("net.shinyfrog.bear", "writing"),
        app("abnerworks.Typora", "writing"),
        app("com.ulyssesapp.mac", "writing"),
        app("notion.id", "documenting"),
        site("notion.so", "documenting"),
        site("docs.google.com", "writing"),
        site("confluence.atlassian.com", "documenting"),
        site("feishu.cn", "documenting"),
        site("yuque.com", "documenting"),

        // Product & Productivity
        app("com.linear", "product"),
        app("com.apple.iCal", "productivity"),
        app("com.apple.reminders", "productivity"),
        app("com.culturedcode.ThingsMac", "productivity"),
        app("com.todoist.mac.Todoist", "productivity"),
        app("com.apple.iWork.Numbers", "productivity"),
        app("com.apple.iWork.Keynote", "productivity"),
        app("com.microsoft.Excel", "productivity"),
        app("com.microsoft.Powerpoint", "productivity"),
        app("com.apple.Preview", "research"),
        site("linear.app", "product"),
        site("jira.atlassian.com", "product"),
        site("trello.com", "product"),
        site("asana.com", "product"),
        site("calendar.google.com", "productivity"),
        site("sheets.google.com", "productivity"),
        site("slides.google.com", "productivity"),

        // Research & Learning
        site("google.com", "research"),
        site("bing.com", "research"),
        site("duckduckgo.com", "research"),
        site("wikipedia.org", "research"),
        site("arxiv.org", "research"),
        site("scholar.google.com", "research"),
        site("chatgpt.com", "research"),
        site("claude.ai", "research"),
        site("gemini.google.com", "research"),
        site("perplexity.ai", "research"),
        site("coursera.org", "learning"),
        site("udemy.com", "learning"),
        site("leetcode.com", "learning"),
        site("leetcode.cn", "learning"),

        // Email & Messaging
        app("com.apple.mail", "email"),
        app("com.microsoft.Outlook", "email"),
        app("com.readdle.smartemail-Mac", "email"),
        app("com.superhuman.Electron", "email"),
        site("mail.google.com", "email"),
        site("outlook.live.com", "email"),
        site("mail.qq.com", "email"),
        site("mail.163.com", "email"),
        app("com.tinyspeck.slackmacgap", "messaging"),
        app("com.hnc.Discord", "messaging"),
        app("ru.keepcoder.Telegram", "messaging"),
        app("com.apple.MobileSMS", "messaging"),
        app("com.tencent.xinWeChat", "messaging"),
        app("com.tencent.qq", "messaging"),
        app("com.electron.lark", "messaging"),
        app("com.alibaba.DingTalkMac", "messaging"),
        app("net.whatsapp.WhatsApp", "messaging"),
        site("app.slack.com", "messaging"),
        site("discord.com", "messaging"),
        site("web.telegram.org", "messaging"),

        // Meetings & Video Conferencing
        app("us.zoom.xos", "video_conferencing"),
        app("com.microsoft.teams2", "video_conferencing"),
        app("com.apple.FaceTime", "video_conferencing"),
        app("com.tencent.meeting", "video_conferencing"),
        site("meet.google.com", "video_conferencing"),
        site("zoom.us", "video_conferencing"),
        site("teams.microsoft.com", "video_conferencing"),

        // Browsers (fallback only when no domain is extracted)
        app("com.apple.Safari", "browsing"),
        app("com.apple.SafariTechnologyPreview", "browsing"),
        app("com.google.Chrome", "browsing"),
        app("com.microsoft.edgemac", "browsing"),
        app("com.brave.Browser", "browsing"),
        app("org.mozilla.firefox", "browsing"),
        app("company.thebrowser.Browser", "browsing"),
        app("company.thebrowser.dia", "browsing"),

        // Utility
        app("com.apple.finder", "utility"),
        app("com.apple.systempreferences", "utility"),
        app("com.apple.ActivityMonitor", "utility"),
        app("com.raycast.macos", "utility"),
        app("com.runningwithcrayons.Alfred", "utility"),
        app("com.1password.1password", "utility"),

        // Entertainment, Social Media, Shopping, Gaming
        app("com.apple.Music", "entertainment"),
        app("com.spotify.client", "entertainment"),
        app("com.apple.TV", "entertainment"),
        app("com.valvesoftware.steam", "gaming"),
        site("youtube.com", "entertainment"),
        site("bilibili.com", "entertainment"),
        site("netflix.com", "entertainment"),
        site("twitch.tv", "entertainment"),
        site("douyu.com", "entertainment"),
        site("iqiyi.com", "entertainment"),
        site("x.com", "social_media"),
        site("twitter.com", "social_media"),
        site("reddit.com", "social_media"),
        site("weibo.com", "social_media"),
        site("xiaohongshu.com", "social_media"),
        site("zhihu.com", "social_media"),
        site("instagram.com", "social_media"),
        site("tiktok.com", "social_media"),
        site("douyin.com", "social_media"),
        site("facebook.com", "social_media"),
        site("threads.net", "social_media"),
        site("v2ex.com", "social_media"),
        site("news.ycombinator.com", "social_media"),
        site("amazon.com", "shopping"),
        site("taobao.com", "shopping"),
        site("tmall.com", "shopping"),
        site("jd.com", "shopping"),
        site("ebay.com", "shopping"),
    ]
}
