import FileProvider
import Foundation

private struct LibraryStepError: LocalizedError {
    let step: String
    let cause: NSError

    var errorDescription: String? {
        // NSError.userInfo may contain local paths or request information; keep only error codes.
        var codes = [String]()
        var next: NSError? = cause
        for _ in 0..<4 {
            guard let error = next else { break }
            codes.append("\(error.domain) \(error.code)")
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return step + "失败（" + codes.joined(separator: " → ") + "）。" + cause.localizedDescription
    }
}

private extension FinderArchiveProvider {
    var loginPrompt: String {
        return self == .baidu ? "请先登录百度网盘，再连接归档库。" : "请先连接 Google Drive，再打开归档库。"
    }

    func domainName(existing: String?, occupied: Set<String>, archiveID: String) -> String {
        // Keep an existing Baidu name, including the first domain's empty suffix.
        // macOS derives its CloudStorage path from the published display name.
        if self == .baidu, let existing = existing { return existing }
        let short = String(archiveID.prefix(8))
        if let existing = existing, ["", short, archiveID].contains(existing) { return existing }
        if !occupied.contains("") && !(self == .baidu && occupied.contains("百度文件夹归档")) { return "" }
        return occupied.contains(short) ? archiveID : short
    }
}

enum LibraryRegistrationMode {
    case register, existing, legacyGoogleURL, hideLegacyGoogle
    var legacyGoogle: Bool { self == .legacyGoogleURL || self == .hideLegacyGoogle }
}

private struct RegistrationPairing: Decodable { let provider: FinderArchiveProvider? }

private func registerLibrary(_ reader: TreeConnection, provider: FinderArchiveProvider,
                             mode: LibraryRegistrationMode, archiveFolderID: String?,
                             completion: @escaping (Result<String, Error>) -> Void) {
    let id = NSFileProviderDomainIdentifier("com.localtest.MacArchiveLab.library." + reader.archiveID)
    func fail(_ step: String, _ error: Error) {
        completion(.failure(LibraryStepError(step: step, cause: error as NSError)))
    }
    if let folder = archiveFolderID {
        do { try LibraryConnection(access: reader).validateArchiveRoot(folder) }
        catch { fail("核对云端文件夹清单", error); return }
    }
    func matchesReader(_ domain: NSFileProviderDomain) -> Bool {
        guard let data = domain.userInfo?["libraryReader"] as? Data,
              let existing = try? TreeConnection.read(data) else { return false }
        return existing.archiveID == reader.archiveID && existing.port == reader.port && existing.token == reader.token
    }
    func refresh(_ domain: NSFileProviderDomain) {
        guard let manager = NSFileProviderManager(for: domain) else {
            completion(.failure(NSFileProviderError(.providerNotFound))); return
        }
        func visible() {
            if let folder = archiveFolderID {
                guard domain.userEnabled else {
                    let host = mode.legacyGoogle ? FinderArchiveProvider.baidu : provider
                    completion(.failure(treeError("请先在系统设置的 File Providers 中启用「" + host.displayName + "」。"))); return
                }
                let item = NSFileProviderItemIdentifier(folder)
                manager.getUserVisibleURL(for: item) { url, error in
                    if let error = error { fail("向 Finder 查询归档文件夹位置", error); return }
                    guard let url = url, url.isFileURL else {
                        completion(.failure(treeError("Finder 未返回已归档文件夹的位置。"))); return
                    }
                    NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { actual, domainID, error in
                        if let error = error { fail("向 Finder 复核文件夹身份", error); return }
                        guard actual == item, domainID == id else {
                            completion(.failure(treeError("Finder 返回的文件夹与所选归档不匹配。"))); return
                        }
                        completion(.success("registered=1 userEnabled=1\nLIBRARY_ID=" + reader.archiveID +
                                            "\nITEM_ID=" + folder + "\nOPEN_URL=" + url.absoluteString))
                    }
                }
                return
            }
            manager.getUserVisibleURL(for: .rootContainer) { url, _ in
                var status = "registered=1 userEnabled=" + (domain.userEnabled ? "1" : "0")
                if let url = url, url.isFileURL { status += "\nOPEN_URL=" + url.absoluteString }
                completion(.success(status))
            }
        }
        guard domain.userEnabled, mode != .legacyGoogleURL else { visible(); return }
        manager.signalEnumerator(for: .workingSet) { error in
            if let error = error { fail("通知 Finder 刷新归档项目", error); return }
            manager.signalEnumerator(for: .rootContainer) { error in
                if let error = error { fail("通知 Finder 刷新归档根目录", error); return }
                visible()
            }
        }
    }

    func find(_ allowAdding: Bool) {
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
            if let error = error { fail("读取 Finder 归档位置列表", error); return }
            let found = domains.first { $0.identifier == id }
            if mode.legacyGoogle {
                guard let legacy = found else {
                    if mode == .hideLegacyGoogle { completion(.success("legacyPresent=0")) }
                    else { completion(.failure(treeError("未找到原有的 Google 归档位置。"))) }
                    return
                }
                let marker = legacy.userInfo?["archiveProvider"]
                let short = String(reader.archiveID.prefix(8))
                let historicalNames = ["", short, reader.archiveID, "Google Drive 归档",
                                       "Google Drive 归档 " + short, "Google Drive 归档 " + reader.archiveID]
                guard matchesReader(legacy), marker as? String == "googleDrive" ||
                        (marker == nil && historicalNames.contains(legacy.displayName)) else {
                    completion(.failure(treeError("原 Finder 位置没有匹配的 Google 归档身份和本机配对。"))); return
                }
                if marker == nil && mode == .hideLegacyGoogle && allowAdding {
                    // v0.8 saved only the reader. Authenticate the running bridge
                    // and its library UUID before hiding an unmarked domain.
                    // The URL operation already authenticated its per-root catalog.
                    do {
                        _ = try ProviderLibrary.decode(LibraryConnection(access: reader).catalog(), archiveID: reader.archiveID)
                    } catch { fail("核对原 Google 位置的本机连接和归档库", error); return }
                }
                if mode == .legacyGoogleURL { refresh(legacy); return }
                if legacy.isHidden { completion(.success("legacyPresent=1 hidden=1")); return }
                guard allowAdding else { completion(.failure(treeError("系统尚未确认原 Google 位置已隐藏。"))); return }
                // Updating the existing registered domain preserves its files and backing store.
                legacy.isHidden = true
                NSFileProviderManager.add(legacy) { error in
                    if let error = error { fail("隐藏原 Google 归档位置", error); return }
                    find(false)
                }
                return
            }
            let others = domains.filter { $0.identifier != id && $0.identifier.rawValue.hasPrefix("com.localtest.MacArchiveLab.library.") }
            let name = provider.domainName(existing: found?.displayName, occupied: Set(others.map { $0.displayName }),
                                           archiveID: reader.archiveID)
            if let found = found {
                let recorded = found.userInfo?["archiveProvider"] as? String
                guard matchesReader(found), recorded == provider.rawValue || (recorded == nil && provider == .baidu) else {
                    completion(.failure(treeError("本机归档连接与现有 Finder 位置不同。请恢复这台 Mac 原有的配对配置。")))
                    return
                }
                if found.displayName == name { refresh(found); return }
            }
            guard found != nil || mode == .register else {
                completion(.failure(treeError("未找到已注册的归档位置。"))); return
            }
            guard allowAdding else { completion(.failure(treeError("系统尚未确认 Finder 归档位置的名称。"))); return }
            do {
                let domain = NSFileProviderDomain(identifier: id, displayName: name)
                if let found = found {
                    // Adding the same identifier updates its name and hidden state in place.
                    domain.userInfo = found.userInfo
                    domain.isHidden = found.isHidden
                } else {
                    _ = try ProviderLibrary.decode(LibraryConnection(access: reader).catalog(), archiveID: reader.archiveID)
                    let data = try JSONEncoder().encode(reader)
                    domain.userInfo = provider == .googleDrive ?
                        ["libraryReader": data, "archiveProvider": provider.rawValue] : ["libraryReader": data]
                }
                NSFileProviderManager.add(domain) { error in
                    if let error = error { fail("向 Finder 登记归档位置", error); return }
                    find(false)
                }
            } catch { completion(.failure(error)) }
        }
    }
    find(true)
}

func runLibraryRegistration(_ path: String, mode: LibraryRegistrationMode = .register, archiveFolderID: String? = nil) -> Never {
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            let bytes = path == "-" ? FileHandle.standardInput.readData(ofLength: 4096) : try Data(contentsOf: URL(fileURLWithPath: path))
            let writer = try TreeConnection.read(bytes)
            let provider = try JSONDecoder().decode(RegistrationPairing.self, from: bytes).provider ?? .baidu
            guard let host = FinderArchiveProvider.packaged,
                  mode.legacyGoogle ? host == .baidu && provider == .googleDrive : host == provider else {
                fputs("所选归档库与此 Finder 扩展不匹配。\n", stderr); exit(1)
            }
            let reader = TreeConnection(port: writer.port, token: TreeArchive.digest(Data(("read:" + writer.token).utf8)),
                                        archiveID: writer.archiveID)
            registerLibrary(reader, provider: provider, mode: mode, archiveFolderID: archiveFolderID) { result in
                switch result {
                case .success(let status): print(status); fflush(stdout); exit(0)
                case .failure(let error):
                    let cause = (error as? LibraryStepError)?.cause ?? error as NSError
                    if cause.domain == NSFileProviderErrorDomain && cause.code == NSFileProviderError.Code.notAuthenticated.rawValue {
                        fputs(provider.loginPrompt + "\n", stderr)
                    } else {
                        fputs(error.localizedDescription + "\n", stderr)
                    }
                    exit(1)
                }
            }
        } catch { fputs("本机归档配对参数无效。\n", stderr); exit(1) }
    }
    dispatchMain()
}
