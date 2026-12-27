import Foundation

/// Local rules that model output cannot change.
enum Policy {
    /// Never captured, opened or operated.
    static let blocked: Set<String> = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "org.keepassxc.keepassxc", "com.lastpass.LastPass",
        // The system's own password and permission dialogs. Only the user answers these.
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.LocalAuthentication.UIAgent", "com.apple.coreauthd",
    ]

    /// Return sends a message here, whatever buttons are visible.
    static let chats: Set<String> = [
        "com.tencent.xinWeChat", "com.tencent.qq", "com.tencent.WeWorkMac", "com.alibaba.DingTalkMac",
        "com.electron.lark", "com.bytedance.macos.feishu", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "net.whatsapp.WhatsApp", "com.hnc.Discord",
        "com.microsoft.teams2",
    ]

    /// Return runs a command here.
    static let consoles: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "com.microsoft.VSCode", "com.apple.ScriptEditor2",
    ]

    /// What an action could do that the user may not want. It needs no approval if the user's own words asked for it.
    enum Risk: CaseIterable {
        case send, submit, publish, delete, quit, discard, replace, edit, install, uninstall, move, run
        /// Cannot be taken back, costs money or gives something access. Always needs approval.
        case final

        /// Whether doing it twice for one request would be a mistake that others see.
        var once: Bool { [.send, .submit, .publish].contains(self) }

        /// Names of buttons.
        fileprivate var names: String {
            switch self {
            case .send: "发送|send"
            case .submit: "提交|submit"
            case .publish: "发布|发表|publish|post"
            case .delete: "删除|移除|废纸篓|delete|remove|trash"
            case .quit: "退出|quit"
            case .discard: "不存储|不保存|放弃|discard|don.t save"
            case .replace: "替换|replace"
            case .install: "安装|install"
            case .uninstall: "卸载|uninstall"
            case .move, .run, .edit: "(?!)"
            case .final: "抹掉|清空|清倒|立即删除|永久|支付|付款|购买|下单|转账|还原|关机|重新启动|注销|登出|退出登录|退出账号|确认|同意|允许|授权|退订"
                + "|erase|empty|permanently|immediately|pay|buy|purchase|order|checkout|check out|transfer|reset|sign out|log out"
                + "|shut down|restart|confirm|agree|accept|allow|authorize|unsubscribe"
            }
        }

        /// Words with which the user asks for it.
        fileprivate var requests: String {
            switch self {
            case .send: "发送|发给|发到|发过去|发出去|发[一个条]|发消息|发信息|发微信|发邮件|给.{1,12}发|回复|send|reply"
            case .submit: "提交|submit"
            case .publish: "发布|发表|发帖|发朋友圈|publish|post"
            case .delete: "删|移除|去掉|丢掉|扔|[移丢放拖][到进入].{0,4}废纸篓|delete|remove|trash"
            case .quit: "退出|关闭|关掉|关了|quit|close|exit"
            case .discard: "不要?保存|不要?存|不用保存|别保存|放弃|discard|don.?t save|without saving"
            case .replace: "替换|覆盖|换成|replace|overwrite"
            case .edit: "替换|覆盖|[换改]成|改为|改掉|更正|纠正|replace|change|correct"
            case .install: "安装|install"
            case .uninstall: "卸载|uninstall"
            case .move: "移动|[移挪拖放][到进]|整理|归类|move|drag|put"
            case .run: "运行|执行|跑|run|execute"
            case .final: "(?!)"
            }
        }
    }

    /// Latin words must stand alone, also next to Chinese ones.
    private static func has(_ words: String, in text: String) -> Bool {
        let pattern = words.split(separator: "|").map { $0.first?.isASCII == true && $0.first?.isLetter == true ? "(?<![a-z])\($0)(?![a-z])" : String($0) }
        return text.range(of: pattern.joined(separator: "|"), options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Long names are content such as an article title, not a command. The trash by itself only opens.
    static func risks(_ name: String) -> Set<Risk> {
        guard name.count <= 24, !["废纸篓", "trash"].contains(name.lowercased()) else { return [] }
        return Set(Risk.allCases.filter { has($0.names, in: name) })
    }

    /// A check box only sets an option. "Replace" in a search bar, which has a button for the next match, edits text and can be
    /// undone. Anywhere else it may overwrite a file.
    static func risks(_ name: String, role: String, beside names: [String]) -> Set<Risk> {
        var risks = risks(name)
        if ["AXCheckBox", "AXRadioButton"].contains(role) { return risks.intersection([.final]) }
        if risks.contains(.replace), names.contains(where: findsNext) {
            risks.remove(.replace)
            risks.insert(.edit)
        }
        return risks
    }

    /// Whether a button with this name goes to the next match of a search, or to the one before.
    static func findsNext(_ name: String) -> Bool { has("查找下一个|下一个|find next|next match", in: name) }
    static func findsPrevious(_ name: String) -> Bool { has("查找上一个|上一个|find previous|previous match", in: name) }

    /// `buttons` are the names of those that Return or space may press.
    static func risks(keys: String, bundle: String, buttons: [String]) -> Set<Risk> {
        let parts = keys.split(separator: "+").map(String.init)
        guard let key = parts.last else { return [.final] }
        let modified = parts.count > 1, pressed = buttons.reduce(into: Set<Risk>()) { $0.formUnion(risks($1)) }
        switch key {
        case "return", "enter":
            if chats.contains(bundle) { return pressed.union([.send]) }
            if consoles.contains(bundle) { return pressed.union([.run]) }
            return modified ? pressed.union([.send]) : pressed
        case "space": return modified ? [] : pressed
        case "delete", "backspace", "forwarddelete":
            // With another key it empties the trash or deletes at once.
            return parts.contains("cmd") ? (parts.count > 2 ? [.final] : [.delete]) : []
        case "q": return parts.contains("cmd") ? (parts.count > 2 ? [.final] : [.quit]) : []
        case "d": return parts.contains("cmd") && parts.contains("shift") ? [.send] : []
        default: return []
        }
    }

    /// Whether the user's own words ask for all of this. "Do not send it" does not.
    static func asked(for risks: Set<Risk>, in said: String) -> Bool {
        risks.allSatisfy { has($0.requests, in: $0 == .discard ? said : wanted(said)) }
    }

    private static func wanted(_ said: String) -> String {
        said.replacingOccurrences(of: "(不要|不用|不能|不许|先不|别|don.?t|do not|never)[^，。,.;；\n]{0,12}", with: " ",
                                  options: [.regularExpression, .caseInsensitive])
    }

    static func askedToSave(_ said: String) -> Bool {
        !has(Risk.discard.requests, in: said) && has("保存|存储|存盘|存一下|存到|存成|另存|save", in: wanted(said))
    }

    static func asksToExplain(_ said: String) -> Bool {
        has("讲|解释|说明|总结|概括|分析|比较|对比|评价|看|读|告诉|什么|哪|怎|几|多少|为何|吗|呢|？|\\?|explain|summari[sz]e|why|what|which|how|describe|tell|compare|review|read", in: said)
    }

    /// Keys that are meant to be pressed several times in a row.
    static func repeats(keys: String) -> Bool {
        ["up", "down", "left", "right", "tab", "delete", "backspace", "forwarddelete", "pageup", "pagedown", "space", "return", "enter"].contains(keys)
    }

    static func saves(keys: String) -> Bool { ["cmd+s", "shift+cmd+s", "cmd+shift+s"].contains(keys) }

    /// Whether a button or menu item with this name writes a file or asks where to.
    static func saves(_ name: String) -> Bool {
        name.range(of: "^(仍要)?(存储|保存|save)(为| as| anyway)?(…|\\.\\.\\.)?$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
