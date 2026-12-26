import Foundation

/// What went wrong, as Settings › Agents says it: in English (user #4061), whoever said it — the service of any version,
/// another node's app, the system in the Mac's language. A known message has its own words; one that is not known but
/// plainly of a kind (no network, timed out, refused) has the kind's; any other is `unknown`. What was said is kept in
/// `original`, for the tooltip.
public struct SettingsSaid: Equatable, Sendable {
    public static let unknown = "Something went wrong"

    public let text: String
    /// The words as they came, where they are not the ones shown.
    public let original: String?

    public init(_ raw: String) {
        let said = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = Self.english(said)
        self.text = text
        original = text == said ? nil : said
    }

    public init(text: String, original: String? = nil) { self.text = text; self.original = original }

    static func english(_ said: String) -> String {
        guard isChinese(said) else { return said }
        for prefix in prefixes where said.hasPrefix(prefix) { return prefix + english(String(said.dropFirst(prefix.count))) }
        for (pattern, words) in messages {
            guard let found = match(pattern, said) else { continue }
            return found.enumerated().reduce(words) { text, group in
                // What a message carries of another one (`无法连接服务：<why>`) is said in English as well.
                text.replacingOccurrences(of: "{\(group.offset + 1)}", with: group.element).replacingOccurrences(of: "<\(group.offset + 1)>", with: inner(group.element))
            }
        }
        for (pattern, words) in kinds where said.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil { return words }
        return unknown
    }

    /// Chinese words of its own: a name in Chinese inside an English sentence (`there is a profile named 工作 already`)
    /// is not.
    private static func isChinese(_ said: String) -> Bool {
        guard let first = said.range(of: "\\p{Han}", options: .regularExpression) else { return false }
        if prefixes.contains(where: said.hasPrefix) { return true }
        let before = said[..<first.lowerBound].split(whereSeparator: { !$0.isLetter && $0 != "'" })
        return before.count < 4
    }

    /// A reason inside a message, after a colon: nothing where it is not known.
    private static func inner(_ said: String) -> String {
        let text = english(said.trimmingCharacters(in: .whitespacesAndNewlines))
        return text.isEmpty || text == unknown ? "" : ": \(text)"
    }

    private static func match(_ pattern: String, _ said: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: "^(?:\(pattern))[。.]?$", options: [.dotMatchesLineSeparators]),
              let found = regex.firstMatch(in: said, range: NSRange(said.startIndex..., in: said)) else { return nil }
        return (1..<max(1, found.numberOfRanges)).map { Range(found.range(at: $0), in: said).map { String(said[$0]) } ?? "" }
    }

    static let prefixes = ["Couldn't read the profiles: ", "Couldn’t read what can be copied from Default: "]

    /// Whole messages. `{n}`: what the message names, as it is; `<n>`: a reason, in English, after a colon.
    static let messages: [(String, String)] = [
        // The client's own (DaemonClient.swift).
        ("无法连接服务：(.*)", "Couldn’t reach the AgentSwitch service<1>"),
        ("服务返回 (\\d+)：(.*)", "The AgentSwitch service answered {1}<2>"),
        ("服务不支持 .*", "This AgentSwitch service is too old for this. Update it, then try again"),
        ("已经不在了：.*", "It’s no longer there"),
        ("无法解析服务的响应：.*", "Couldn’t read the AgentSwitch service’s answer"),
        // Keys and addresses (daemon profiles/apiKeys.ts, profiles/store.ts, api/profiles.ts).
        ("地址不是一个 http\\(s\\) 地址", "The address isn’t an http(s) address"),
        ("请填写地址", "Enter an address"),
        ("请选一个模型", "Choose a model"),
        ("这个地址返回的是网页，不是 API。.*", "This address answers with a web page, not an API. Check it (OpenAI-style addresses usually end in /v1)"),
        ("这个地址没有模型 (.+?)，是不是 (.+?)？它列出的有：.*", "This address has no model {1}. Did you mean {2}?"),
        ("这个地址没有模型 (.+?)？它列出的有：.*", "This address has no model {1}"),
        ("这个配置还没有 API key|这个配置没有 API key|没有 API key", "This profile has no API key yet"),
        ("地址换到了另一个站点，.*", "The address is on another site. Enter the API key for it as well"),
        ("这个配置的地址换到了另一个站点，.*", "The profile’s address moved to another site. Reopen the terminal"),
        ("API key 请以密文提供", "The API key wasn’t encrypted, so it wasn’t saved"),
        ("无法打开 API key（加密存储不可用）", "Couldn’t open the API key: encrypted storage is unavailable"),
        ("这个 API key 打不开（它是为 (.+) 保存的），请重新填写", "Couldn’t open the API key saved for {1}. Enter it again"),
        ("这不像一个 API key", "This doesn’t look like an API key"),
        ("这个配置的 key 或地址刚刚被改过，.*", "The key or address was just changed elsewhere, so this wasn’t saved. Check it and save again"),
        ("Grok 的 Default 不能用 API key，.*", "Grok’s Default can’t use an API key. Create a new profile"),
        ("auth\\.json 不是有效的 JSON", "auth.json isn’t valid JSON"),
        ("auth\\.json 需要 OPENAI_API_KEY 或完整的登录 tokens", "auth.json needs OPENAI_API_KEY or complete sign-in tokens"),
        // Terminals in the way.
        ("终端尚未退出，请稍后重试", "A terminal is still closing. Try again in a moment"),
        ("请先结束使用这个 Profile 的 Codex 终端，.*", "Close the Codex terminals that use this profile first"),
        ("请先结束使用 Default 的 Claude 终端，.*", "Close the Claude terminals that use Default first"),
        ("有终端还在用这个配置：先结束它们", "Close the terminals that use this profile first"),
        // Proxies (daemon browser/exits.ts).
        ("这个配置没有自己的代理", "This profile has no proxy of its own"),
        ("代理是通的，但几个出口查询都没有给出地址，.*", "The proxy works, but its exit address couldn’t be found"),
        ("没有查到出口|没有可用的出口查询", "Couldn’t find the exit address"),
        ("经这个代理连不出去（(.*)）", "Couldn’t connect through this proxy<1>"),
        ("无法打开代理的密码（加密存储不可用）", "Couldn’t open the proxy’s password: encrypted storage is unavailable"),
        ("代理的密码打不开，请重新填写", "Couldn’t open the proxy’s password. Enter it again"),
        ("代理地址须写作 .*", "Write the proxy as scheme://host:port (http, https, socks4 or socks5)"),
        ("代理密码请以密文提供", "The proxy’s password wasn’t encrypted, so it wasn’t saved"),
        ("带密码的代理需要用户名", "A proxy with a password needs a user name"),
        ("不是可用的直连规则：(.*)", "Not a Direct rule: {1}"),
        ("直连规则最多 100 条", "Up to 100 Direct rules"),
        // Health (daemon profiles/health.ts, profileHealthProviders.ts).
        ("连接与鉴权成功，返回 (\\d+) 个模型", "Connected. {1} models listed"),
        ("鉴权被拒绝（HTTP (\\d+)）", "The address refused this API key ({1})"),
        ("供应商未提供可用的模型列表，.*", "The address lists no models, so the key couldn’t be checked"),
        ("接口返回 HTTP (\\d+)", "The address answered {1}"),
        ("无法连接 API，.*", "Couldn’t reach the address. Check it and the proxy"),
        ("检查失败或超时，.*", "The check failed or timed out. Check the sign-in and the proxy, then try again"),
        ("此 agent 尚不支持订阅检查，.*", "This agent’s plan can’t be checked, or it isn’t installed"),
        ("尚未登录，.*", "Not signed in. Sign in from a terminal of this profile"),
        ("CLI 没有返回可识别的登录状态", "Couldn’t tell whether it is signed in"),
        ("CLI 当前未使用 Claude 订阅登录，.*", "Not signed in with a Claude plan, so there is no usage to read"),
        ("无法读取 Codex 订阅用量，.*", "Couldn’t read Codex’s usage. Check the sign-in and the proxy"),
        ("无法读取 Antigravity 订阅用量，.*", "Couldn’t read Antigravity’s usage. Check the sign-in and the proxy"),
        ("未取得用量窗口，.*", "No usage was given, so the plan couldn’t be checked"),
        ("已连接，至少一个用量窗口已耗尽", "Connected. At least one usage limit is reached"),
        ("已连接，订阅用量读取成功", "Connected"),
        // ACP (daemon terminals/acp.ts, api/settings.ts).
        ("ACP 的开关在 Mac 上改，.*", "ACP can only be changed on the Mac"),
        ("没有这个 agent", "No such agent"),
        ("这台机器上没有装这个 agent", "This agent isn’t installed on this machine"),
        ("这个 agent 走 ACP 还没有接完，.*", "This agent can’t use ACP yet"),
        ("先安装它的 ACP 适配程序", "Install its ACP adapter first"),
        ("这个 agent 不需要安装适配程序", "This agent needs no adapter"),
        ("npm 没有运行起来：.*ENOENT.*", "npm wasn’t found. Install Node.js, then try again"),
        ("npm 没有运行起来：(.*)", "Couldn’t run npm<1>"),
        ("安装没有成功（npm 退出 ([^）]*)）：(.*)", "The install failed (npm exited with {1})<2>"),
        // Add-ons (daemon profiles/addons.ts, profiles/claudeCopies.ts).
        ("(.+) 没有 MCP 服务器", "{1} takes no MCP servers"),
        ("一条命令，写在一行里", "Enter one command on one line"),
        ("引号没有配对", "A quote isn’t closed"),
        ("要以 (.+) 开头", "Start with {1}"),
        ("缺少服务名", "The server’s name is missing"),
        ("服务名只能用字母、数字、- 和 _", "A server’s name takes letters, digits, - and _ only"),
        ("(.+) 是 AgentSwitch 自己挂给每个终端的，换一个名字", "{1} is AgentSwitch’s own. Choose another name"),
        ("缺少启动命令或地址", "The command or address is missing"),
        ("所选内容不能包含符号链接或特殊文件|复制源已变为符号链接，.*", "It holds a symbolic link or a special file, so it can’t be copied"),
        ("找不到 MCP：(.+)|找不到可复制的[^：]*：(.+)", "Not found: {1}{2}"),
        ("Default 没有可复制的 CLAUDE\\.md", "Default has no CLAUDE.md to copy"),
        ("Default 没有可复制的模型或界面偏好", "Default has no model or appearance preferences to copy"),
        ("Default 没有设置状态栏", "Default has no status line"),
        ("这个配置里没有：(.+)", "This profile doesn’t have {1}"),
        // Another node (daemon api/agentsBoard.ts).
        ("这个节点上的 AgentSwitch 应用没有在运行，或者.*", "The AgentSwitch app isn’t running on that node, or is too old to manage from here"),
        ("这个节点上的 AgentSwitch 应用没有在运行", "The AgentSwitch app isn’t running on that node"),
        ("仅允许已配对节点执行代理管理操作", "Only paired nodes can manage agents"),
        // Versions (Agents/AgentTransfer, AgentNative, AgentStore, AgentArtifacts, AgentReleases, AgentExtras).
        ("不在允许的发布地址之内：(.*)", "Not an allowed download address: {1}"),
        ("发布地址上没有这个文件", "The file isn’t at the download address"),
        ("下载未完成（HTTP (\\d+)）", "The download didn’t finish (HTTP {1})"),
        ("下载未完成", "The download didn’t finish"),
        ("下载失败：(.*)", "The download failed<1>"),
        ("无法保存下载的文件：(.*)", "Couldn’t save the download<1>"),
        ("未能取得官方安装脚本：(.*)", "Couldn’t get the official install script<1>"),
        ("无法保存安装脚本", "Couldn’t save the install script"),
        ("(.*) 给出的不是安装脚本", "{1} didn’t answer with an install script"),
        ("(.*) 未给出发布信息", "{1} gave no release information"),
        ("(.*) 的答复过大", "{1}’s answer is too large"),
        ("下载的文件与官方校验值不符，.*", "The download doesn’t match the official checksum. It was discarded and nothing was changed"),
        ("下载的程序没有 (.+) 发行方的签名，已丢弃", "The download isn’t signed by {1}’s publisher. It was discarded"),
        ("下载的程序无法运行，或报告的版本不是 (.+)，已丢弃", "The download doesn’t run, or isn’t version {1}. It was discarded"),
        ("(.+) 已经安装", "{1} is already installed"),
        ("(.+) 没有安装", "{1} isn’t installed"),
        ("安装程序已运行，但没有找到 (.+) 的安装", "The installer ran, but {1} wasn’t found"),
        ("未能读取 (.+) 的正式版版本号，.*", "Couldn’t read {1}’s stable version. Check the network, then try again"),
        ("pi 需要 Node\\.js (\\S+) 或更新的版本，当前为 (.+?)，.*", "pi needs Node.js {1} or later (this is {2}). Install it, then install pi here"),
        ("pi 需要 Node\\.js (\\S+) 或更新的版本，.*", "pi needs Node.js {1} or later. Install it, then install pi here"),
        ("pi 只能安装在它自己的位置", "pi can only be installed in its own place"),
        ("这一项不是 (.+) 自己的安装，.*", "This isn’t {1}’s own install, so it can’t be changed here"),
        ("(.+) 的安装已有变化，请重新检查", "{1}’s install has changed. Check again"),
        ("更新程序已运行，但版本仍是 (.+)", "The updater ran, but the version is still {1}"),
        ("没有读到最新版本", "Couldn’t read the latest version"),
        ("更新超时|更新超时，已停止", "The update timed out"),
        ("安装超时，已停止", "The install timed out"),
        ("(?:更新失败|更新未完成)（退出码 (-?\\d+)）：(.*)", "The update failed (exit code {1})<2>"),
        ("(?:更新失败|更新未完成)（退出码 (-?\\d+)）", "The update failed (exit code {1})"),
        ("安装未完成（退出码 (-?\\d+)）：(.*)", "The install failed (exit code {1})<2>"),
        ("安装未完成（退出码 (-?\\d+)）", "The install failed (exit code {1})"),
        ("更新未完成：(.*)", "The update failed<1>"),
        ("安装未完成：(.*)", "The install failed<1>"),
        ("更新未能开始：(.*)", "The update couldn’t start<1>"),
        ("安装未能开始：(.*)", "The install couldn’t start<1>"),
        ("没有找到 (.+) 的安装", "{1}’s install wasn’t found"),
        ("有 (\\d+) 项未能删除：(.*)", "{1} couldn’t be deleted: {2}"),
        ("未能清除 (.+)：仍在运行，或无法删除", "Couldn’t remove {1}: still running, or can’t be deleted"),
        ("“(.*)”不是一个版本号", "“{1}” isn’t a version number"),
        ("未找到 (.+?)：(.*)", "{1} wasn’t found<2>"),
        ("(.+) 没有适用于这台 Mac 的发布文件", "{1} has no release for this Mac"),
        ("(.+) 不能安装到版本库", "{1} can’t be kept in several versions"),
        ("发布文件里没有 (.+) 的程序", "The release holds no {1} program"),
        ("这一项不在版本库中，不能在这里删除|路径不在版本库之内，未删除", "This isn’t one of AgentSwitch’s versions, so it wasn’t deleted"),
        ("(.+) 正在运行，请先关闭使用它的终端或任务", "{1} is running. Close the terminals or tasks that use it first"),
        ("发布文件无法读取|发布文件无法解开", "The release couldn’t be opened"),
        ("发布文件里有.*", "The release holds paths it shouldn’t. It was discarded"),
    ]

    /// Of a message not known as a whole, what kind of trouble it names (the system's own errors, in its language, too).
    static let kinds: [(String, String)] = [
        ("断开与互联网|没有网络|未连接(到)?互联网|网络不可用", "No Internet connection"),
        ("超时|timed out|ETIMEDOUT", "The connection timed out"),
        ("主机名|找不到服务器|ENOTFOUND", "The server’s name wasn’t found"),
        ("SSL|TLS|证书|安全连接", "Couldn’t make a secure connection"),
        ("未能连接|无法连接|连不上|连接已中断|网络连接|ECONNREFUSED|ECONNRESET", "Couldn’t connect"),
        ("HTTP 40[13]|鉴权", "The key was refused"),
        ("权限|EACCES|EPERM", "Permission denied"),
        ("空间不足|磁盘已满|ENOSPC", "The disk is full"),
    ]
}
