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

private enum RegistrationProvider: String, Decodable {
    case baidu, googleDrive

    var loginPrompt: String {
        return self == .baidu ? "请先登录百度网盘，再连接归档库。" : "请先连接 Google Drive，再打开归档库。"
    }

    func domainName(existing: String?, occupied: Set<String>, archiveID: String) -> String {
        // Keep an existing Baidu name, including the first domain's empty suffix.
        // macOS derives its CloudStorage path from the published display name.
        if self == .baidu, let existing = existing { return existing }
        let base = self == .baidu ? "" : "Google Drive 归档"
        let short = String(archiveID.prefix(8))
        let suffix = base.isEmpty ? short : base + " " + short
        let full = base.isEmpty ? archiveID : base + " " + archiveID
        if let existing = existing, [base, suffix, full].contains(existing) { return existing }
        if !occupied.contains(base) && !(self == .baidu && occupied.contains("百度文件夹归档")) { return base }
        return occupied.contains(suffix) ? full : suffix
    }
}

private struct RegistrationPairing: Decodable { let provider: RegistrationProvider? }

private func registerLibrary(_ reader: TreeConnection, provider: RegistrationProvider, createIfMissing: Bool, archiveFolderID: String?,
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
                    completion(.failure(treeError("请先在系统设置的 File Providers 中启用「百度归档」。"))); return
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
        guard domain.userEnabled else { visible(); return }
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
            let others = domains.filter { $0.identifier != id && $0.identifier.rawValue.hasPrefix("com.localtest.MacArchiveLab.library.") }
            let name = provider.domainName(existing: found?.displayName, occupied: Set(others.map { $0.displayName }),
                                           archiveID: reader.archiveID)
            if let found = found {
                let recorded = found.userInfo?["archiveProvider"] as? String
                guard matchesReader(found), recorded == nil || recorded == provider.rawValue else {
                    completion(.failure(treeError("本机归档连接与现有 Finder 位置不同。请恢复这台 Mac 原有的配对配置。")))
                    return
                }
                if found.displayName == name { refresh(found); return }
            }
            guard found != nil || createIfMissing else {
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

func runLibraryRegistration(_ path: String, createIfMissing: Bool = true, archiveFolderID: String? = nil) -> Never {
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            let bytes = path == "-" ? FileHandle.standardInput.readData(ofLength: 4096) : try Data(contentsOf: URL(fileURLWithPath: path))
            let writer = try TreeConnection.read(bytes)
            let provider = try JSONDecoder().decode(RegistrationPairing.self, from: bytes).provider ?? .baidu
            let reader = TreeConnection(port: writer.port, token: TreeArchive.digest(Data(("read:" + writer.token).utf8)),
                                        archiveID: writer.archiveID)
            registerLibrary(reader, provider: provider, createIfMissing: createIfMissing, archiveFolderID: archiveFolderID) { result in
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
