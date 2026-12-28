import SwiftUI

/// Real service artwork, bundled with the app. Nothing is fetched at run time,
/// so opening a list never tells a third party which services someone uses.
/// A service without bundled artwork gets a neutral symbol, never a lookalike.
enum BrandIcon {
    static let bundled: Set<String> = [
        "adobe_marketing_agent", "ahrefs", "airtable", "amplitude", "apollo", "asana", "ashby",
        "better_stack", "box", "calendly", "canva", "cashfree_payments", "circleback", "clickhouse",
        "clickup", "cloudflare", "coinbase_agents", "coinbase_wallet", "confluence", "customerio",
        "datadog", "discord", "discordbot", "dropbox", "github", "gmail", "googlecalendar", "googledocs",
        "googlechat", "googledrive", "googlesheets", "googleslides", "googletasks", "granola", "greptile", "higgsfield",
        "homeassistant", "imessage", "intercom", "jira", "line", "linear", "matrix", "mattermost", "memelord", "metabase", "microsoftteams", "mintlify",
        "neon", "notion", "ntfy", "outlook", "pandadoc", "paypal", "peopledatalabs", "plaid", "plain", "posthog",
        "pylon", "railway", "ramp", "resend", "semrush", "sendgrid", "sentry", "signal", "simplex", "slack",
        "statsig", "stripe", "supabase", "telegram", "todoist", "turso", "twilio", "vercel", "whatsapp",
        "wispr_flow", "zoom",
        // Model and tool providers.
        "alibabacloud", "anthropic", "antigravity", "arcee", "azure", "bedrock", "brave", "cerebras",
        "claude", "cohere", "commandcode", "copilot", "deepinfra", "deepseek", "elevenlabs", "exa", "fal",
        "figma", "firecrawl", "fireworks", "gemini", "gmicloud", "google", "groq", "huggingface", "kilocode",
        "kimi", "lmstudio", "meta", "minimax", "mistral", "nebius", "nousresearch", "novita", "nvidia",
        "obsidian", "ollama", "openai", "opencode", "openrouter", "perplexity", "qwen", "searxng", "stepfun",
        "tavily", "tencentcloud", "together", "upstage", "vertexai", "x", "xai", "xiaomimimo", "zai"
    ]
    static let devices: Set<String> = ["calendar", "contacts", "reminders", "health", "home", "notes", "mail"]

    private static let aliases = [
        "outlookmail": "outlook", "outlookemail": "outlook", "microsoftoutlook": "outlook",
        "microsoftoutlookmail": "outlook", "microsoftoutlookemail": "outlook",
        "bluebubbles": "imessage", "photon": "imessage", "teams": "microsoftteams", "sms": "twilio",
        "whatsappcloud": "whatsapp", "hass": "homeassistant"
    ]
    private static let byKey = Dictionary(uniqueKeysWithValues: bundled.map { (key($0), $0) })

    private static func key(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The asset for a provider identifier or its exact display name. Whole
    /// names only: a partial match would put one company's mark on another.
    static func asset(for service: String) -> String? {
        var name = service.lowercased()
        if name.hasSuffix("_mcp") { name.removeLast(4) }
        let wanted = key(name)
        return byKey[aliases[wanted] ?? wanted].map { "brand_" + $0 }
    }

    /// Names Hermes gives model and tool providers. Kept apart from the service
    /// names, because "router" or "alibaba" means something else elsewhere.
    private static let providerAliases = [
        "nous": "nousresearch", "nousportal": "nousresearch", "noussubscription": "nousresearch",
        "noussubscriptionbrowserusecloud": "nousresearch",
        "openaiapi": "openai", "openaicodex": "openai", "openaitts": "openai",
        "claudecode": "claude", "claudesubscriptiondirectsdkexperimental": "claude",
        "googlegemini": "gemini", "googlegeminitts": "gemini", "googleaiultra": "google",
        "antigravityoauth": "antigravity", "vertex": "vertexai",
        "xaioauth": "xai", "xaitts": "xai", "xaiapikey": "xai", "xaigrokoauthsupergrokpremium": "xai",
        "alibaba": "qwen", "alibabacn": "qwen", "qwenoauth": "qwen", "qwencloud": "qwen",
        "alibabacodingplan": "alibabacloud", "alibabacodingplancn": "alibabacloud",
        "alibabatokenplan": "alibabacloud", "alibabatokenplancn": "alibabacloud",
        "aigateway": "vercel", "azurefoundry": "azure", "commandcodeanthropic": "commandcode",
        "fireworksai": "fireworks", "gmi": "gmicloud", "kimicoding": "kimi", "kimicodingcn": "kimi",
        "metaai": "meta", "minimaxcn": "minimax", "minimaxoauth": "minimax",
        "nebiustokenfactory": "nebius", "novitaai": "novita", "ollamacloud": "ollama",
        "opencodego": "opencode", "opencodezen": "opencode", "opencodeconsole": "opencode",
        "router": "ramp", "tencenttokenhub": "tencentcloud", "tencenttokenplan": "tencentcloud",
        "xiaomi": "xiaomimimo", "mistralacp": "mistral", "mistralvoxtral": "mistral", "mistralvoxtraltts": "mistral",
        "deepinfratts": "deepinfra", "elevenlabsscribe": "elevenlabs", "firecrawlselfhosted": "firecrawl",
        "bravesearch": "brave", "bravesearchfree": "brave", "falai": "fal", "togetherai": "together",
        "copilotacp": "copilot", "githubcopilot": "copilot", "awsbedrock": "bedrock", "arceeai": "arcee"
    ]

    /// The mark for a model or tool provider, by the identifier or name Hermes uses.
    static func provider(_ names: String?...) -> String? {
        for name in names.compactMap({ $0 }) {
            if let known = providerAliases[key(name)] { return "brand_" + known }
            if let found = asset(for: name) { return found }
        }
        return nil
    }

    /// Words in a skill's own name that can only mean that service. Ordinary
    /// words that are also brands (line, signal, linear, box) are left out.
    private static let skillWords: Set<String> = [
        "airtable", "claude", "discord", "figma", "github", "gmail", "google", "homeassistant", "huggingface",
        "notion", "obsidian", "ollama", "openai", "slack", "stripe", "supabase", "telegram", "todoist", "vercel", "whatsapp"
    ]

    static func skillAsset(for name: String) -> String? {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if words.first == "hermes" { return "brand_nousresearch" }
        if words.contains("xurl") || words.contains("twitter") { return "brand_x" }
        return words.first(where: skillWords.contains).map { "brand_" + $0 }
    }

    /// What a skill is about, from the words in its name and its category.
    static func skillSymbol(for name: String, category: String?) -> String {
        let words = Set((name + " " + (category ?? "")).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let symbols: [(Set<String>, String)] = [
            (["findmy", "maps", "location", "travel"], "location"),
            (["calendar", "booking", "schedule"], "calendar"),
            (["email", "mail", "inbox"], "envelope"),
            (["icloud", "cloud"], "icloud"),
            (["money", "finance", "budget", "tax"], "creditcard"),
            (["price", "shop", "shopping", "product"], "cart"),
            (["gif", "photo", "image", "design", "creative"], "photo"),
            (["video", "youtube"], "film"),
            (["music", "spotify", "audio", "song"], "music.note"),
            (["doctor", "health", "fitness", "psychology"], "heart"),
            (["security", "privacy", "unbroker"], "lock.shield"),
            (["gemeente", "government", "digid"], "building.columns"),
            (["weekly", "planning", "review", "plan"], "checklist"),
            (["reply", "style", "conversational", "writing", "message", "messaging"], "text.bubble"),
            (["computer", "desktop"], "cursorarrow.rays"),
            (["adhd", "focus"], "brain"),
            (["gateway", "ops", "server", "devops", "mcp"], "server.rack"),
            (["triage", "debug", "failure", "progress"], "stethoscope"),
            (["code", "native", "tests", "software", "development", "contract", "probe"], "chevron.left.forwardslash.chevron.right"),
            (["agents", "agent", "delegation", "workflow", "role", "roles"], "person.2"),
            (["find", "search", "research"], "magnifyingglass"),
            (["note", "notes", "document", "pdf", "docs"], "doc.text"),
            (["project", "projects", "registry"], "folder"),
            (["life", "coach", "migration"], "figure.walk"),
            (["skill", "skills", "factory", "meta"], "wand.and.stars")
        ]
        return symbols.first { !$0.0.isDisjoint(with: words) }?.1 ?? "puzzlepiece.extension"
    }

    static func deviceAsset(for name: String) -> String? {
        let wanted = name.lowercased()
        return devices.contains(wanted) ? "brand_apple_" + wanted : nil
    }
}

/// One service mark on the rounded tile every list uses.
struct BrandTile: View {
    let asset: String
    let size: CGFloat

    var body: some View {
        Image(asset)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }
}
