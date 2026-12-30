import SwiftUI
import AppKit
import Foundation

private let fm = FileManager.default

struct SiteMapping: Identifiable {
    let id = UUID()
    var site: String
    var remote: String
    var local: String
}

enum PullMode: String, CaseIterable, Identifiable {
    case both = "Database + public files"
    case databases = "Databases only"
    case files = "Public files only"
    var id: String { rawValue }
    var arguments: [String] {
        switch self { case .both: return []; case .databases: return ["--database-only"]; case .files: return ["--files-only"] }
    }
}

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

final class RefreshModel: ObservableObject {
    @Published var project: URL?
    @Published var mappings: [SiteMapping] = []
    @Published var expectedEnvironment = ""
    @Published var target = "all"
    @Published var mode: PullMode = .both
    @Published var log = ""
    @Published var busy = false
    @Published var status = "Choose your Drupal repository"
    @Published var error: String?
    private var process: Process?
    private let prefs = UserDefaults.standard

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = fm.homeDirectoryForCurrentUser.path
        let paths = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.ddev/bin", home + "/bin", home + "/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        env["PATH"] = (paths + [env["PATH"] ?? ""]).joined(separator: ":")
        env["NO_COLOR"] = "1"
        return env
    }

    init() {
        if let path = prefs.string(forKey: "lastProject"), fm.fileExists(atPath: path) {
            do { try load(URL(fileURLWithPath: path, isDirectory: true)) }
            catch { status = "Choose your Drupal repository"; self.error = error.localizedDescription }
        }
    }

    private func capture(_ executable: String, _ args: [String], at root: URL) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args; p.currentDirectoryURL = root; p.environment = environment
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func git(_ args: [String], at root: URL) throws -> String {
        let result = try capture("/usr/bin/git", args, at: root)
        guard result.0 == 0 else { throw AppFailure(result.1.isEmpty ? "Git command failed." : result.1) }
        return result.1
    }
    private func valid(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
    private func symlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }
    private func discovered(_ root: URL) throws -> [String] {
        let source = root.appendingPathComponent("docroot/sites", isDirectory: true)
        return try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
            .filter { !symlink($0) && fm.fileExists(atPath: $0.appendingPathComponent("settings.php").path) }
            .map { $0.lastPathComponent }.filter { valid($0, "^[A-Za-z0-9][A-Za-z0-9_.-]*$") && $0 != "all" }.sorted()
    }
    private func suggested(_ site: String) -> String {
        if site == "default" { return "db" }
        let value = site.lowercased().replacingOccurrences(of: "[^a-z0-9_]", with: "_", options: .regularExpression)
        return String(value.prefix(64))
    }

    func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Choose repository"
        if panel.runModal() == .OK, let selection = panel.url {
            do { try load(selection) } catch { self.error = error.localizedDescription }
        }
    }

    private func load(_ url: URL) throws {
        let resolved = try git(["rev-parse", "--show-toplevel"], at: url)
        let root = URL(fileURLWithPath: resolved, isDirectory: true).standardizedFileURL
        guard fm.fileExists(atPath: root.appendingPathComponent(".ddev/config.yaml").path),
              fm.fileExists(atPath: root.appendingPathComponent("docroot/sites").path) else {
            throw AppFailure("Choose an existing Git repository with .ddev/config.yaml and docroot/sites.")
        }
        let file = root.appendingPathComponent(".ddev/acquia-sites.local.csv")
        var rows: [SiteMapping] = []
        if fm.fileExists(atPath: file.path) {
            let content = try String(contentsOf: file, encoding: .utf8)
            for line in content.components(separatedBy: .newlines) {
                let clean = line.trimmingCharacters(in: .whitespaces)
                if clean.isEmpty || clean.hasPrefix("#") { continue }
                let parts = clean.components(separatedBy: ",")
                guard parts.count == 3 else { throw AppFailure("The existing site mapping contains a malformed row. Correct it before opening the project.") }
                rows.append(SiteMapping(site: parts[0], remote: parts[1], local: parts[2]))
            }
        } else {
            rows = try discovered(root).map { SiteMapping(site: $0, remote: "", local: suggested($0)) }
        }
        let config = root.appendingPathComponent(".ddev/config.local.yaml")
        var env = prefs.string(forKey: "environment:" + root.path) ?? ""
        if let contents = try? String(contentsOf: config, encoding: .utf8),
           let range = contents.range(of: "ACQUIA_ENVIRONMENT_ID=[A-Za-z0-9][A-Za-z0-9_.:-]*", options: .regularExpression) {
            env = String(contents[range].dropFirst("ACQUIA_ENVIRONMENT_ID=".count))
        }
        project = root; mappings = rows; target = "all"; expectedEnvironment = env
        prefs.set(root.path, forKey: "lastProject")
        status = "Project selected"
        log = ""
    }

    func discover() {
        guard let root = project else { return }
        do {
            for site in try discovered(root) where !mappings.contains(where: { $0.site == site }) {
                mappings.append(SiteMapping(site: site, remote: "", local: suggested(site)))
            }
            status = "Site directories detected"
        } catch { self.error = error.localizedDescription }
    }
    func remove(_ id: UUID) {
        mappings.removeAll { $0.id == id }
        if target != "all" && !mappings.contains(where: { $0.site == target }) { target = "all" }
    }

    private func verifyMapping(_ root: URL) throws {
        guard !mappings.isEmpty else { throw AppFailure("Add at least one Drupal site mapping.") }
        var sites = Set<String>(), remotes = Set<String>(), locals = Set<String>()
        let remotePattern = "^[a-z0-9][a-z0-9_]{0,63}$"
        for m in mappings {
            guard valid(m.site, "^[A-Za-z0-9][A-Za-z0-9_.-]*$"), m.site != "all",
                  valid(m.remote, remotePattern), !m.remote.hasPrefix("replace_"),
                  valid(m.local, remotePattern),
                  !["mysql", "information_schema", "performance_schema", "sys"].contains(m.local) else {
                throw AppFailure("Enter the actual Acquia and local database names for each site. Use lowercase letters, digits and underscores.")
            }
            guard sites.insert(m.site).inserted, remotes.insert(m.remote).inserted, locals.insert(m.local).inserted else {
                throw AppFailure("Every site, Acquia database and local database must be unique.")
            }
            let site = root.appendingPathComponent("docroot/sites").appendingPathComponent(m.site)
            guard fm.fileExists(atPath: site.appendingPathComponent("settings.php").path),
                  !symlink(site), !symlink(site.appendingPathComponent("files")) else {
                throw AppFailure("Missing settings.php or unsupported symlink for " + m.site)
            }
        }
        guard target == "all" || sites.contains(target) else { throw AppFailure("Select a mapped site.") }
    }

    private func localExclusions(_ root: URL) throws {
        let ignored = [".ddev/config.local.yaml", ".ddev/acquia-sites.local.csv", ".ddev/.downloads/", ".ddev/.refresh-acquia/"]
        let tracked = try git(["ls-files", "--"] + ignored, at: root)
        guard tracked.isEmpty else { throw AppFailure("Local-only files are already tracked by Git. Stop and remove them from tracking; rotate any exposed secrets.") }
        let path = try git(["rev-parse", "--git-path", "info/exclude"], at: root)
        let exclude = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
        guard !symlink(exclude) else { throw AppFailure("The local Git exclude file is a symlink. Review it manually.") }
        try fm.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = fm.fileExists(atPath: exclude.path) ? try String(contentsOf: exclude, encoding: .utf8) : ""
        let lines = old.components(separatedBy: .newlines)
        let additions = ignored.map { "/" + $0 }.filter { !lines.contains($0) }
        if !additions.isEmpty {
            let updated = old + "\n# refreshAcquia local-only configuration\n" + additions.joined(separator: "\n") + "\n"
            try updated.write(to: exclude, atomically: true, encoding: .utf8)
        }
        for path in [".ddev/config.local.yaml", ".ddev/acquia-sites.local.csv", ".ddev/.downloads/probe.sql.gz", ".ddev/.refresh-acquia/engine.sh"] {
            let result = try capture("/usr/bin/git", ["check-ignore", "-q", path], at: root)
            guard result.0 == 0 else { throw AppFailure("Git does not ignore " + path + ". Check your ignore rules.") }
        }
    }

    private func installEngine(_ root: URL) throws -> URL {
        guard !symlink(root.appendingPathComponent(".ddev")),
              !symlink(root.appendingPathComponent(".ddev/.refresh-acquia")),
              !symlink(root.appendingPathComponent(".ddev/.downloads")),
              !symlink(root.appendingPathComponent(".ddev/acquia-sites.local.csv")) else {
            throw AppFailure("Unsupported symlink in local DDEV configuration.")
        }
        try localExclusions(root)
        let dir = root.appendingPathComponent(".ddev/.refresh-acquia", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let output = dir.appendingPathComponent("engine.sh")
        guard !symlink(output), let resource = Bundle.main.url(forResource: "engine", withExtension: "sh") else {
            throw AppFailure("The bundled refresh engine is unavailable.")
        }
        try Data(contentsOf: resource).write(to: output, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: output.path)
        return output
    }

    private func writeMap(_ root: URL) throws {
        try verifyMapping(root)
        let file = root.appendingPathComponent(".ddev/acquia-sites.local.csv")
        let value = "# site directory,Acquia database,local database\n" +
            mappings.map { "\($0.site),\($0.remote),\($0.local)" }.joined(separator: "\n") + "\n"
        try value.write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        prefs.set(expectedEnvironment, forKey: "environment:" + root.path)
    }

    func save() {
        guard let root = project else { return }
        do {
            _ = try installEngine(root)
            try writeMap(root)
            status = "Mapping saved locally"
        } catch { self.error = error.localizedDescription }
    }
    func openConfig(global: Bool) {
        let file = global ? fm.homeDirectoryForCurrentUser.appendingPathComponent(".ddev/global_config.yaml") :
            project?.appendingPathComponent(".ddev/config.local.yaml")
        guard let url = file else { return }
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            error = "Configuration file does not exist. Create it in Terminal using the instructions in README.md: " + url.path
        }
    }
    func terminal() {
        guard let root = project else { return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", "Terminal", root.path]
        do { try p.run() } catch { self.error = error.localizedDescription }
    }

    private func append(_ text: String) {
        // Do not keep signed download query strings or ANSI control commands in logs.
        let stripped = text.replacingOccurrences(of: "\\x1B\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(https?://[^\\s?]+)\\?[^\\s]+", with: "$1?[redacted]", options: .regularExpression)
        log += stripped
        if log.count > 240_000 { log = String(log.suffix(200_000)) }
    }

    private func run(_ executable: String, args: [String], at root: URL, title: String, confirm: Bool = false) {
        guard !busy else { return }
        if executable == "/usr/bin/env" || executable == "/bin/bash" {
            let paths = (environment["PATH"] ?? "").components(separatedBy: ":")
            guard paths.contains(where: { !$0.isEmpty && fm.isExecutableFile(atPath: $0 + "/ddev") }) else {
                error = "DDEV was not found. Install it and ensure it is on your Mac PATH (Homebrew paths are supported)."; return
            }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
        p.currentDirectoryURL = root
        var env = environment
        env["REFRESH_ACQUIA_EXPECTED_ENVIRONMENT"] = expectedEnvironment
        env["REFRESH_ACQUIA_UI_CONFIRMED"] = confirm ? "1" : "0"
        p.environment = env
        let output = Pipe(), input = Pipe()
        p.standardOutput = output; p.standardError = output
        p.standardInput = input
        busy = true; status = title; process = p
        append("\n── " + title + " ──\n")
        do {
            try p.run()
            try? input.fileHandleForWriting.close()
        } catch {
            busy = false; status = "Failed to start"; process = nil; self.error = error.localizedDescription
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                let data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                let chunk = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async { self?.append(chunk) }
            }
            p.waitUntilExit()
            let code = p.terminationStatus
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.append("\n" + (code == 0 ? "Completed successfully." : "Stopped with exit code \(code). Review the log; partial changes may remain.") + "\n")
                self.busy = false; self.status = code == 0 ? "Completed" : "Command failed (\(code))"; self.process = nil
            }
        }
    }

    func startDDEV(restart: Bool = false) {
        guard let root = project else { return }
        let cmd = restart ? "restart" : "start"
        run("/usr/bin/env", args: ["ddev", cmd], at: root, title: "DDEV " + cmd)
    }
    func listDatabases() {
        guard let root = project else { return }
        do {
            let engine = try installEngine(root)
            run("/bin/bash", args: [engine.path, "--list-databases"], at: root, title: "List Acquia database names")
        } catch { self.error = error.localizedDescription }
    }
    func gitPull() {
        guard let root = project else { return }
        run("/usr/bin/git", args: ["pull", "--ff-only"], at: root, title: "Git pull (fast-forward only)")
    }
    func refresh(plan: Bool) {
        guard let root = project else { return }
        do {
            try verifyMapping(root)
            if !plan {
                guard valid(expectedEnvironment, "^[A-Za-z0-9][A-Za-z0-9_.:-]*$") else {
                    throw AppFailure("Enter the exact Acquia environment you intend to pull from.")
                }
                let names = target == "all" ? mappings.map { $0.site }.joined(separator: ", ") : target
                let alert = NSAlert()
                alert.alertStyle = .warning; alert.messageText = "Replace local data?"
                alert.informativeText = "Source: " + expectedEnvironment + "\nSites: " + names + "\nMode: " + mode.rawValue + "\n\nOnly proceed with authorized local development data. Local databases will be replaced; public files may be overwritten. The database snapshot does not back up files. No remote push is performed."
                alert.addButton(withTitle: "Refresh local data"); alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            let engine = try installEngine(root)
            try writeMap(root)
            var args = [engine.path, target] + mode.arguments
            if plan { args.append("--plan") }
            run("/bin/bash", args: args, at: root, title: plan ? "Preview selected mappings" : "Refresh " + (target == "all" ? "all sites" : target), confirm: !plan)
        } catch { self.error = error.localizedDescription }
    }
}

struct ContentView: View {
    @StateObject private var model = RefreshModel()

    private var hasProject: Bool { model.project != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.to.line.compact")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 48, height: 48)
                    .background(Color(red: 0.13, green: 0.32, blue: 0.46), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text("refreshAcquia").font(.system(size: 25, weight: .semibold))
                    Text("Drupal multisite refresh").font(.subheadline).foregroundColor(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundColor(.secondary)
            }
            .padding(20)
            Divider()

            HSplitView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        section("Workspace", icon: "folder") {
                            Text(model.project?.path ?? "No Git repository selected")
                                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                .foregroundColor(.secondary).lineLimit(3)
                            Button("Choose project…", action: model.chooseProject)
                                .buttonStyle(.borderedProminent)
                            HStack {
                                Button("Start DDEV") { model.startDDEV() }
                                Button("Restart") { model.startDDEV(restart: true) }
                            }
                            .disabled(!hasProject)
                            Button("Open project in Terminal", action: model.terminal).disabled(!hasProject)
                            Text("Start Rancher Desktop first. Run ddev auth ssh in Terminal before refreshing files.")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Divider()
                        section("Acquia environment", icon: "cloud") {
                            TextField("myapp.dev", text: $model.expectedEnvironment)
                                .textFieldStyle(.roundedBorder)
                            Text("Expected source; must match the active DDEV configuration.")
                                .font(.caption).foregroundColor(.secondary)
                            Button("Open global credentials…") { model.openConfig(global: true) }
                            Button("Open project config…") { model.openConfig(global: false) }
                                .disabled(!hasProject)
                            Button("List Acquia databases", action: model.listDatabases).disabled(!hasProject)
                        }
                        Divider()
                        section("Refresh", icon: "arrow.triangle.2.circlepath") {
                            Picker("Sites", selection: $model.target) {
                                Text("All mapped sites").tag("all")
                                ForEach(model.mappings) { row in Text(row.site).tag(row.site) }
                            }
                            Picker("Content", selection: $model.mode) {
                                ForEach(PullMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                            }
                            Button("Preview mappings") { model.refresh(plan: true) }
                                .disabled(!hasProject || model.mappings.isEmpty)
                            Button {
                                model.refresh(plan: false)
                            } label: {
                                Label("Refresh local data", systemImage: "arrow.down.circle")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!hasProject || model.mappings.isEmpty || model.expectedEnvironment.isEmpty)
                            Text("Local database snapshot is automatic. Back up local-only public files separately.")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Divider()
                        section("GitHub", icon: "arrow.triangle.branch") {
                            Button("Pull code (fast-forward only)", action: model.gitPull).disabled(!hasProject)
                            Text("Code updates remain separate from cloud database and file imports.")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .padding(18)
                    .disabled(model.busy)
                }
                .frame(minWidth: 295, idealWidth: 315, maxWidth: 355)
                VStack(spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Site mappings").font(.title2.weight(.semibold))
                            Text("Match each Acquia database to its own local Drupal site.").font(.callout).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Detect sites", action: model.discover)
                        Button("Save mappings", action: model.save).buttonStyle(.borderedProminent)
                    }
                    .padding(16)
                    .disabled(!hasProject || model.busy)

                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Text("SITE DIRECTORY").frame(width: 135, alignment: .leading)
                            Text("ACQUIA DATABASE").frame(maxWidth: .infinity, alignment: .leading)
                            Text("LOCAL DATABASE").frame(maxWidth: .infinity, alignment: .leading)
                            Color.clear.frame(width: 25, height: 1)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color(nsColor: .controlBackgroundColor))
                        Divider()
                        if model.mappings.isEmpty {
                            VStack(spacing: 9) {
                                Image(systemName: "square.stack.3d.up").font(.system(size: 30)).foregroundColor(.secondary)
                                Text("No site mappings").font(.headline)
                                Text(hasProject ? "Detect sites in docroot/sites to get started." : "Choose a project to detect its Drupal sites.")
                                    .font(.callout).foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach($model.mappings) { $row in
                                        HStack(spacing: 12) {
                                            Text(row.site).font(.system(.body, design: .monospaced))
                                                .lineLimit(1).help(row.site)
                                                .frame(width: 135, alignment: .leading)
                                            TextField("Actual Acquia DB", text: $row.remote)
                                                .textFieldStyle(.roundedBorder)
                                            TextField("Local DB", text: $row.local)
                                                .textFieldStyle(.roundedBorder)
                                            Button { model.remove(row.id) } label: {
                                                Image(systemName: "minus.circle").foregroundColor(.secondary)
                                            }.buttonStyle(.plain).help("Remove mapping, not the website").frame(width: 25)
                                        }
                                        .padding(.horizontal, 14).padding(.vertical, 9)
                                        Divider()
                                    }
                                }.padding(.bottom, 4)
                            }
                        }
                    }
                    .frame(minHeight: 150, idealHeight: 270, maxHeight: .infinity)
                    .disabled(model.busy)
                    Divider()
                    HStack {
                        Text("Activity log").font(.headline)
                        Spacer()
                        Button("Copy log") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.log, forType: .string)
                        }.disabled(model.log.isEmpty)
                        Button("Clear") { model.log = "" }.disabled(model.busy || model.log.isEmpty)
                    }.padding(12)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(model.log.isEmpty ? "Command output will appear here." : model.log)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(model.log.isEmpty ? .secondary : .primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Color.clear.frame(height: 1).id("end")
                            }.padding(12)
                        }
                        .onChange(of: model.log) { _ in proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .frame(minHeight: 160, idealHeight: 240, maxHeight: .infinity)
                    Divider()
                    HStack {
                        Image(systemName: "lock.shield").foregroundColor(.secondary)
                        Text("Download only · No cloud push · Credentials stay in DDEV")
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                    }.padding(10)
                }
                .frame(minWidth: 570, idealWidth: 740)
            }
        }
        .frame(minWidth: 915, minHeight: 690)
        .alert("refreshAcquia", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private func section<C: View>(_ title: String, icon: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@main
struct refreshAcquiaApp: App {
    var body: some Scene {
        Window("refreshAcquia", id: "main") {
            ContentView()
        }
        .defaultSize(width: 1090, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
