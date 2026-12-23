import Foundation
import AppKit
import Combine
import CryptoKit

private struct GitHubRelease: Decodable {
    let tagName: String
    let htmlUrl: String
    let body: String?
    let assets: [Asset]

    struct Asset: Decodable {
        let name: String
        let browserDownloadUrl: String
        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadUrl = "browser_download_url"
        }
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlUrl = "html_url"
        case body
        case assets
    }
}

struct UpdateReleaseInfo: Equatable {
    let tagName: String
    let dmgURL: URL?
    let sha256: String?
}

@MainActor
final class UpdateChecker: ObservableObject {

    static let shared = UpdateChecker()
    private init() {}

    static let repoSlug = "VGEAREN/Stockbar"

    @Published var isBusy   = false
    @Published var status   = ""

    /// 入口：点击"检查更新"后调用
    func checkAndUpdate() {
        guard !isBusy else { return }
        isBusy  = true
        status  = "正在检查…"
        Task { await run() }
    }

    // MARK: - 主流程

    private func run() async {
        // 1. 获取最新 release（优先 GitHub API；触发限流或异常时自动回退到 GitHub 网页接口）
        guard let release = await fetchLatestRelease() else {
            return finish("检查失败，请检查网络")
        }

        let latestTag = release.tagName
        let latest  = latestTag.hasPrefix("v") ? String(latestTag.dropFirst()) : latestTag
        let current = Self.currentVersion

        guard Self.isNewer(latest, than: current) else {
            logToFile("UpdateChecker: already up to date (current=\(current), latest=\(latest))")
            return finish("已是最新版本")
        }

        // 2. 找到 DMG 下载地址
        guard let downloadURL = release.dmgURL else {
            logToFile("UpdateChecker: no DMG asset found for \(latestTag)")
            return finish("未找到安装包")
        }

        // 3. 弹窗确认
        isBusy = false
        status = ""
        let confirmed = confirmUpdate(latest: latest, current: current)
        guard confirmed else { return }

        // 4. 下载 + 安装
        isBusy = true
        status = "正在下载 v\(latest)…"
        await downloadAndInstall(url: downloadURL, version: latest, expectedHash: release.sha256)
    }

    // MARK: - 获取最新版本信息

    private func fetchLatestRelease() async -> UpdateReleaseInfo? {
        if let apiInfo = await fetchLatestViaAPI() {
            return apiInfo
        }
        return await fetchLatestViaWeb()
    }

    private func fetchLatestViaAPI() async -> UpdateReleaseInfo? {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repoSlug)/releases/latest") else {
            return nil
        }
        var req = Self.makeRequest(url: url, accept: "application/vnd.github+json")
        req.timeoutInterval = 12
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                logToFile("UpdateChecker: GitHub API returned HTTP \(code), falling back to web")
                return nil
            }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let dmgURL = release.assets
                .first(where: { $0.name.lowercased().hasSuffix(".dmg") })
                .flatMap { URL(string: $0.browserDownloadUrl) }
            return UpdateReleaseInfo(
                tagName: release.tagName,
                dmgURL: dmgURL,
                sha256: Self.parseSHA256(from: release.body)
            )
        } catch {
            logToFile("UpdateChecker: GitHub API failed (\(error.localizedDescription)), falling back to web")
            return nil
        }
    }

    /// GitHub 网页端点回退：不受 REST API 60 次/小时匿名 IP 限流影响
    private func fetchLatestViaWeb() async -> UpdateReleaseInfo? {
        guard let latestURL = URL(string: "https://github.com/\(Self.repoSlug)/releases/latest") else {
            return nil
        }
        var req = Self.makeRequest(url: latestURL, accept: "application/json")
        req.timeoutInterval = 15

        let tagName: String
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(code),
                  let tag = Self.parseWebLatestTag(data: data, finalURL: response.url) else {
                logToFile("UpdateChecker: GitHub web fallback failed (HTTP \(code))")
                return nil
            }
            tagName = tag
        } catch {
            logToFile("UpdateChecker: GitHub web fallback error: \(error.localizedDescription)")
            return nil
        }

        let latest = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
        guard Self.isNewer(latest, than: Self.currentVersion) else {
            // 已经最新，无需再请求 assets 和 release 页面
            return UpdateReleaseInfo(tagName: tagName, dmgURL: nil, sha256: nil)
        }

        // 获取 DMG 下载链接（先查 expanded_assets，找不到再按标准命名兜底）
        var dmgURL: URL? = nil
        if let assetsURL = URL(string: "https://github.com/\(Self.repoSlug)/releases/expanded_assets/\(tagName)") {
            var assetsReq = Self.makeRequest(url: assetsURL, accept: "text/html")
            assetsReq.timeoutInterval = 15
            if let (htmlData, resp) = try? await URLSession.shared.data(for: assetsReq),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let html = String(data: htmlData, encoding: .utf8) {
                dmgURL = Self.parseDMGURL(fromExpandedAssets: html)
            }
        }
        if dmgURL == nil {
            dmgURL = URL(string: "https://github.com/\(Self.repoSlug)/releases/download/\(tagName)/Stockbar-\(tagName).dmg")
        }

        // 获取 release 页面提取 SHA-256 校验值
        var sha256: String? = nil
        if let tagURL = URL(string: "https://github.com/\(Self.repoSlug)/releases/tag/\(tagName)") {
            var tagReq = Self.makeRequest(url: tagURL, accept: "text/html")
            tagReq.timeoutInterval = 15
            if let (htmlData, resp) = try? await URLSession.shared.data(for: tagReq),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let html = String(data: htmlData, encoding: .utf8) {
                sha256 = Self.parseSHA256(from: html)
            }
        }

        logToFile("UpdateChecker: web fallback resolved tag=\(tagName), hasSHA256=\(sha256 != nil)")
        return UpdateReleaseInfo(tagName: tagName, dmgURL: dmgURL, sha256: sha256)
    }

    // MARK: - 下载安装

    private func downloadAndInstall(url: URL, version: String, expectedHash: String?) async {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("StockbarUpdate-\(UUID().uuidString)")
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // 下载 DMG
        let dmgPath = tempDir.appendingPathComponent("Stockbar.dmg")
        do {
            var req = Self.makeRequest(url: url, accept: "application/octet-stream")
            req.timeoutInterval = 120
            let (localURL, response) = try await URLSession.shared.download(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                logToFile("UpdateChecker: download returned HTTP \(code) for \(url.absoluteString)")
                return finish("下载失败")
            }
            try fm.moveItem(at: localURL, to: dmgPath)
        } catch {
            logToFile("UpdateChecker: download error: \(error.localizedDescription)")
            return finish("下载失败")
        }

        // SHA-256 校验
        if let expectedHash = expectedHash {
            guard let dmgData = try? Data(contentsOf: dmgPath) else {
                return finish("校验失败")
            }
            let actualHash = SHA256.hash(data: dmgData).map { String(format: "%02x", $0) }.joined()
            guard actualHash.lowercased() == expectedHash.lowercased() else {
                logToFile("UpdateChecker: SHA-256 mismatch, expected=\(expectedHash) actual=\(actualHash)")
                return finish("校验失败")
            }
            logToFile("UpdateChecker: SHA-256 verified OK")
        } else {
            logToFile("UpdateChecker: no SHA-256 in release body, skipping verification")
        }

        status = "正在安装…"

        // 挂载 DMG
        let mountPoint = tempDir.appendingPathComponent("vol").path
        try? fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
        guard shell("/usr/bin/hdiutil", "attach", dmgPath.path, "-mountpoint", mountPoint, "-nobrowse", "-quiet") == 0 else {
            return finish("挂载失败")
        }

        // 找到 .app
        let sourceApp = "\(mountPoint)/Stockbar.app"
        guard fm.fileExists(atPath: sourceApp) else {
            shell("/usr/bin/hdiutil", "detach", mountPoint, "-quiet")
            return finish("安装包异常")
        }

        // 复制到临时目录
        let newApp = tempDir.appendingPathComponent("Stockbar.app").path
        do {
            try fm.copyItem(atPath: sourceApp, toPath: newApp)
        } catch {
            shell("/usr/bin/hdiutil", "detach", mountPoint, "-quiet")
            return finish("复制失败")
        }
        shell("/usr/bin/hdiutil", "detach", mountPoint, "-quiet")

        // 写替换脚本并执行（使用位置参数避免路径注入）
        let currentApp = Bundle.main.bundlePath
        let script = """
        #!/bin/bash
        sleep 1
        rm -rf "$1"
        cp -R "$2" "$1"
        open "$1"
        rm -rf "$3"
        """
        let scriptPath = tempDir.appendingPathComponent("update.sh").path
        try? script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        shell("/bin/chmod", "+x", scriptPath)

        status = "正在重启…"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptPath, currentApp, newApp, tempDir.path]
        try? proc.run()

        NSApplication.shared.terminate(nil)
    }

    // MARK: - 确认弹窗

    private func confirmUpdate(latest: String, current: String) -> Bool {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "发现新版本 v\(latest)"
        alert.informativeText = "当前版本 v\(current)，是否立即更新？"
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: "暂不更新")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - 辅助 & 解析（供测试复用）

    private static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private static func makeRequest(url: URL, accept: String) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(accept, forHTTPHeaderField: "Accept")
        req.setValue("Stockbar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return req
    }

    func finish(_ msg: String, clearAfter nanoseconds: UInt64 = 3_000_000_000) {
        status = msg
        isBusy = false
        Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            if status == msg { status = "" }
        }
    }

    @discardableResult
    private func shell(_ args: String...) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: args[0])
        proc.arguments = Array(args.dropFirst())
        try? proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }

    /// 从 release body 或 release HTML 页面中提取 SHA-256 哈希值（格式: SHA-256: <64位hex>）
    nonisolated static func parseSHA256(from text: String?) -> String? {
        guard let text = text else { return nil }
        let pattern = #"SHA-256:\s*([0-9a-fA-F]{64})"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        let match = String(text[range])
        let components = match.split(separator: ":", maxSplits: 1)
        guard components.count == 2 else { return nil }
        return components[1].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从 GitHub web `/releases/latest` 的 JSON 响应或重定向后的 URL 提取 tagName
    nonisolated static func parseWebLatestTag(data: Data, finalURL: URL?) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tagName = json["tag_name"] as? String,
           !tagName.isEmpty {
            return tagName
        }
        if let path = finalURL?.path,
           let range = path.range(of: "/releases/tag/") {
            let tag = String(path[range.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !tag.isEmpty { return tag }
        }
        return nil
    }

    /// 从 GitHub `/releases/expanded_assets/<tag>` HTML 中提取 `.dmg` 下载地址
    nonisolated static func parseDMGURL(fromExpandedAssets html: String) -> URL? {
        let pattern = #"href="([^"]*\.dmg)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let pathRange = Range(match.range(at: 1), in: html) else {
            return nil
        }
        let href = String(html[pathRange])
        if href.hasPrefix("http://") || href.hasPrefix("https://") {
            return URL(string: href)
        }
        return URL(string: "https://github.com\(href)")
    }

    /// 逐段比较语义版本
    nonisolated static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").compactMap { Int($0) }
        let l = local.split(separator: ".").compactMap  { Int($0) }
        let len = max(r.count, l.count)
        for i in 0..<len {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}
