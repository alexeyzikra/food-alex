import AppKit
import Foundation
import Darwin
import WebKit
import UniformTypeIdentifiers

private let defaultServerPort = 4780

private func configuredServerPort() -> Int {
    if let raw = ProcessInfo.processInfo.environment["PORT"],
       let port = Int(raw),
       (1...65535).contains(port) {
        return port
    }
    return defaultServerPort
}

private let serverPort = configuredServerPort()
private let serverURL = URL(string: "http://127.0.0.1:\(serverPort)/")!
private let healthURL = "http://127.0.0.1:\(serverPort)/api/info"
private let serverLogPath = "~/Library/Logs/ChtoYaEl/server.log"

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, WKUIDelegate, WKNavigationDelegate, WKDownloadDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var overlayView: NSView!
    private var overlayIconView: NSImageView!
    private var overlayTitleLabel: NSTextField!
    private var overlayDetailLabel: NSTextField!
    private var overlayButtons: NSStackView!
    private var spinner: NSProgressIndicator!
    private var retryButton: NSButton!
    private var quitButton: NSButton!

    private var serverProcess: Process?
    private var serverOwned = false
    private var serverAvailable = false
    private var isQuitting = false
    private var projectURL: URL?
    private var logHandle: FileHandle?
    private var signalSources: [DispatchSourceSignal] = []
    private var attempt = 0
    private var pageLoading = false
    private var pageLoadTimeout: DispatchWorkItem?
    private var activeDownloads: [WKDownload] = []
    private var cancelledDownloads: Set<ObjectIdentifier> = []
    private var lastExternalOpenURL: URL?
    private var lastExternalOpenDate: Date?
    private let workQueue = DispatchQueue(label: "local.chto-ya-el.launch", qos: .userInitiated)

    /* ---------- Жизненный цикл ---------- */

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
        setupSignalHandlers()
        projectURL = findProjectURL()
        buildWindow()
        ensureServerAndLoad()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isQuitting = true
        stopOwnedServer()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        stopOwnedServer()
        activeDownloads.removeAll()
        logHandle?.closeFile()
        logHandle = nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, window != nil {
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /* ---------- Меню ---------- */

    private func setupSignalHandlers() {
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func setupMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem(title: "Что я ел", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Что я ел")
        let aboutItem = appMenu.addItem(
            withTitle: "О приложении «Что я ел»",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = NSApp
        appMenu.addItem(.separator())
        let hideItem = appMenu.addItem(
            withTitle: "Скрыть «Что я ел»",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hideItem.target = NSApp
        let hideOthersItem = appMenu.addItem(
            withTitle: "Скрыть остальные",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.target = NSApp
        let showAllItem = appMenu.addItem(
            withTitle: "Показать все",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAllItem.target = NSApp
        appMenu.addItem(.separator())
        let quitItem = appMenu.addItem(
            withTitle: "Выйти из «Что я ел»",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = NSApp
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem(title: "Файл", action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: "Файл")
        let openInSafariItem = fileMenu.addItem(
            withTitle: "Открыть в Safari",
            action: #selector(openInSafariAction),
            keyEquivalent: "o"
        )
        openInSafariItem.target = self
        openInSafariItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        let closeItem = fileMenu.addItem(
            withTitle: "Закрыть окно",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        closeItem.target = nil
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenuItem = NSMenuItem(title: "Правка", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Правка")
        let undoItem = editMenu.addItem(
            withTitle: "Отменить",
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        undoItem.target = nil
        let redoItem = editMenu.addItem(
            withTitle: "Повторить",
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        redoItem.target = nil
        editMenu.addItem(.separator())
        let cutItem = editMenu.addItem(
            withTitle: "Вырезать",
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        cutItem.target = nil
        let copyItem = editMenu.addItem(
            withTitle: "Копировать",
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        copyItem.target = nil
        let pasteItem = editMenu.addItem(
            withTitle: "Вставить",
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        pasteItem.target = nil
        let deleteItem = editMenu.addItem(
            withTitle: "Удалить",
            action: #selector(NSText.delete(_:)),
            keyEquivalent: ""
        )
        deleteItem.target = nil
        editMenu.addItem(.separator())
        let selectAllItem = editMenu.addItem(
            withTitle: "Выбрать всё",
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        selectAllItem.target = nil
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let viewMenuItem = NSMenuItem(title: "Вид", action: nil, keyEquivalent: "")
        let viewMenu = NSMenu(title: "Вид")
        let reloadItem = viewMenu.addItem(
            withTitle: "Обновить дневник",
            action: #selector(reloadAction),
            keyEquivalent: "r"
        )
        reloadItem.target = self
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let windowMenuItem = NSMenuItem(title: "Окно", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Окно")
        let minimizeItem = windowMenu.addItem(
            withTitle: "Свернуть",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        minimizeItem.target = nil
        let zoomItem = windowMenu.addItem(
            withTitle: "Развернуть",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        zoomItem.target = nil
        let fullScreenItem = windowMenu.addItem(
            withTitle: "Во весь экран",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        fullScreenItem.target = nil
        windowMenu.addItem(.separator())
        let frontItem = windowMenu.addItem(
            withTitle: "Перенести всё на передний план",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        frontItem.target = NSApp
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openInSafariAction) || menuItem.action == #selector(reloadAction) {
            return serverAvailable && !isQuitting
        }
        return true
    }

    /* ---------- Окно и WebView ---------- */

    private func buildWindow() {
        let contentRect = NSRect(x: 0, y: 0, width: 1180, height: 820)
        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Что я ел"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 720, height: 560)

        let content = window.contentView!

        let configuration = WKWebViewConfiguration()
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isHidden = true
        content.addSubview(webView)

        overlayView = NSView()
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.addSubview(overlayView)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlayView.addSubview(stack)

        overlayIconView = NSImageView()
        overlayIconView.image = NSApp.applicationIconImage
        overlayIconView.imageScaling = .scaleProportionallyUpOrDown
        overlayIconView.translatesAutoresizingMaskIntoConstraints = false
        overlayIconView.widthAnchor.constraint(equalToConstant: 72).isActive = true
        overlayIconView.heightAnchor.constraint(equalToConstant: 72).isActive = true

        overlayTitleLabel = NSTextField(wrappingLabelWithString: "")
        overlayTitleLabel.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        overlayTitleLabel.alignment = .center
        overlayTitleLabel.maximumNumberOfLines = 0
        overlayTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        overlayTitleLabel.widthAnchor.constraint(equalToConstant: 540).isActive = true

        overlayDetailLabel = NSTextField(wrappingLabelWithString: "")
        overlayDetailLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        overlayDetailLabel.textColor = .secondaryLabelColor
        overlayDetailLabel.alignment = .center
        overlayDetailLabel.maximumNumberOfLines = 0
        overlayDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        overlayDetailLabel.widthAnchor.constraint(equalToConstant: 540).isActive = true

        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        retryButton = NSButton(title: "Повторить", target: self, action: #selector(retryAction))
        retryButton.bezelStyle = .rounded
        retryButton.keyEquivalent = "\r"
        quitButton = NSButton(title: "Выйти", target: self, action: #selector(quitAction))
        quitButton.bezelStyle = .rounded
        overlayButtons = NSStackView(views: [retryButton, quitButton])
        overlayButtons.orientation = .horizontal
        overlayButtons.alignment = .centerY
        overlayButtons.spacing = 10
        overlayButtons.isHidden = true

        stack.addArrangedSubview(overlayIconView)
        stack.addArrangedSubview(overlayTitleLabel)
        stack.addArrangedSubview(overlayDetailLabel)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(overlayButtons)
        stack.setCustomSpacing(16, after: overlayIconView)
        stack.setCustomSpacing(8, after: overlayTitleLabel)
        stack.setCustomSpacing(16, after: overlayDetailLabel)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.topAnchor.constraint(equalTo: content.topAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            overlayView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: content.topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            stack.centerXAnchor.constraint(equalTo: overlayView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlayView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: overlayView.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: overlayView.trailingAnchor, constant: -32),
            stack.topAnchor.constraint(greaterThanOrEqualTo: overlayView.topAnchor, constant: 32),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: overlayView.bottomAnchor, constant: -32)
        ])

        let autosaveName = "ChtoYaElMainWindow"
        let restoredFrame = window.setFrameUsingName(autosaveName)
        window.setFrameAutosaveName(autosaveName)
        if !restoredFrame {
            window.center()
        }

        showStartingOverlay()
        window.makeKeyAndOrderFront(nil)
    }

    private func showStartingOverlay() {
        guard overlayView != nil else { return }
        webView.isHidden = true
        overlayView.isHidden = false
        overlayIconView.isHidden = false
        spinner.isHidden = false
        spinner.startAnimation(nil)
        overlayTitleLabel.stringValue = "Запускаем дневник…"
        overlayDetailLabel.stringValue = "Проверяем, не запущен ли он уже, и готовим окно."
        overlayButtons.isHidden = true
    }

    private func showLoadingPage(title: String, detail: String) {
        webView.isHidden = true
        overlayView.isHidden = false
        overlayIconView.isHidden = false
        spinner.isHidden = false
        spinner.startAnimation(nil)
        overlayTitleLabel.stringValue = title
        overlayDetailLabel.stringValue = detail
        overlayButtons.isHidden = true
    }

    private func showFailure(title: String, detail: String) {
        webView.isHidden = true
        overlayView.isHidden = false
        overlayIconView.isHidden = false
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        overlayTitleLabel.stringValue = title
        overlayDetailLabel.stringValue = detail
        overlayButtons.isHidden = false
        retryButton.isEnabled = true
    }

    private func showWebView() {
        overlayView.isHidden = true
        spinner.stopAnimation(nil)
        webView.isHidden = false
        window.makeFirstResponder(webView)
    }

    /* ---------- Запуск и подключение к серверу ---------- */

    private func ensureServerAndLoad() {
        guard !isQuitting else { return }
        if projectURL == nil {
            projectURL = findProjectURL()
        }

        attempt += 1
        let generation = attempt
        cancelPageLoadTimeout()
        pageLoading = false
        webView.stopLoading()

        // Если сервер запустило само приложение и он ещё работает, не перезапускаем
        // его и не теряем право остановить его при выходе.
        if serverOwned, let process = serverProcess, process.isRunning {
            serverAvailable = true
            loadDiary(generation: generation)
            return
        }
        if serverOwned {
            serverProcess = nil
            serverOwned = false
        }
        serverAvailable = false
        showStartingOverlay()

        guard let projectURL else {
            failStartup(
                "Не найдена папка проекта",
                detail: "Приложение должно лежать в папке проекта рядом с server.mjs и start.command. Верните его туда или запустите start.command."
            )
            return
        }

        workQueue.async { [weak self] in
            guard let self else { return }
            if self.isServerRunning() {
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.attempt, !self.isQuitting else { return }
                    self.serverAvailable = true
                    self.serverOwned = false
                    self.serverProcess = nil
                    self.loadDiary(generation: generation)
                }
                return
            }

            guard let nodeURL = self.findNode() else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.attempt, !self.isQuitting else { return }
                    self.failStartup(
                        "Не найден Node.js 24 или новее",
                        detail: "Для дневника нужен Node.js 24 или новее. Установите его с сайта nodejs.org и нажмите «Повторить». Можно также запустить start.command — он покажет подсказку."
                    )
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.attempt, !self.isQuitting else { return }
                self.launchServer(nodeURL: nodeURL, projectURL: projectURL, generation: generation)
            }
        }
    }

    private func launchServer(nodeURL: URL, projectURL: URL, generation: Int) {
        guard generation == attempt, !isQuitting else { return }
        serverAvailable = false

        let process = Process()
        process.executableURL = nodeURL
        process.arguments = [projectURL.appendingPathComponent("server.mjs").path]
        process.currentDirectoryURL = projectURL
        var environment = ProcessInfo.processInfo.environment
        environment["NO_OPEN"] = "1"
        environment["PORT"] = String(serverPort)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        if let logHandle = openLogFile() {
            process.standardOutput = logHandle
            process.standardError = logHandle
        }

        process.terminationHandler = { [weak self, weak process] _ in
            guard let self, let process else { return }
            DispatchQueue.main.async { [weak self] in
                self?.ownedProcessDidExit(process)
            }
        }

        do {
            try process.run()
        } catch {
            failStartup(
                "Не удалось запустить Node.js",
                detail: "Проверьте, что Node.js установлен и доступен, и нажмите «Повторить». Можно также запустить start.command."
            )
            return
        }

        serverProcess = process
        serverOwned = true
        waitForServer(process, generation: generation)
    }

    private func waitForServer(_ process: Process, generation: Int) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(12)

            while Date() < deadline {
                if self.isQuitting { return }
                if generation != self.attempt {
                    return
                }
                if self.isServerRunning() {
                    let stillRunning = process.isRunning
                    DispatchQueue.main.async { [weak self] in
                        guard let self, generation == self.attempt, !self.isQuitting else { return }
                        self.finishStartup(process: process, stillRunning: stillRunning, generation: generation)
                    }
                    return
                }
                if !process.isRunning {
                    break
                }
                Thread.sleep(forTimeInterval: 0.15)
            }

            if self.isQuitting || generation != self.attempt {
                return
            }

            // Сервер мог успеть ответить, пока процесс завершался (например,
            // дневник одновременно запустили через start.command).
            if self.isServerRunning() {
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.attempt, !self.isQuitting else { return }
                    self.finishStartup(process: process, stillRunning: false, generation: generation)
                }
                return
            }

            let timedOut = process.isRunning
            if timedOut {
                self.terminateProcess(process, grace: 1.5)
            }
            let log = self.readLogTail()
            let detail = self.serverFailureDetail(log: log, timedOut: timedOut)

            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.attempt, !self.isQuitting else { return }
                self.failStartup("Не удалось запустить дневник", detail: detail)
            }
        }
    }

    private func finishStartup(process: Process, stillRunning: Bool, generation: Int) {
        guard generation == attempt, !isQuitting else { return }
        if stillRunning {
            serverProcess = process
            serverOwned = true
        } else {
            if serverProcess === process {
                serverProcess = nil
            }
            serverOwned = false
        }
        serverAvailable = true
        loadDiary(generation: generation)
    }

    private func loadDiary(generation: Int) {
        guard generation == attempt, !isQuitting else { return }
        serverAvailable = true
        pageLoading = true
        cancelPageLoadTimeout()
        webView.stopLoading()
        showLoadingPage(
            title: "Открываем дневник…",
            detail: "Почти готово — загружаем страницу дневника."
        )
        let request = URLRequest(
            url: serverURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, generation == self.attempt, !self.isQuitting, self.pageLoading else { return }
            self.pageLoading = false
            self.webView.stopLoading()
            self.showFailure(
                title: "Дневник не открылся",
                detail: "Страница не загрузилась за 20 секунд. Нажмите «Повторить» или откройте дневник в Safari через меню «Файл»."
            )
        }
        pageLoadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
        webView.load(request)
    }

    private func cancelPageLoadTimeout() {
        pageLoadTimeout?.cancel()
        pageLoadTimeout = nil
    }

    private func failStartup(_ title: String, detail: String) {
        guard !isQuitting else { return }
        cancelPageLoadTimeout()
        pageLoading = false
        serverAvailable = false
        stopOwnedServer()
        showFailure(title: title, detail: detail)
    }

    private func failPage(_ title: String, detail: String) {
        guard !isQuitting else { return }
        cancelPageLoadTimeout()
        pageLoading = false
        showFailure(title: title, detail: detail)
    }

    private func ownedProcessDidExit(_ process: Process) {
        guard !isQuitting, serverOwned, serverProcess === process else { return }
        // Во время запуска этим занимается waitForServer: там ещё можно
        // подключиться к уже работающему дневнику.
        guard serverAvailable else { return }
        serverProcess = nil
        serverOwned = false
        serverAvailable = false
        cancelPageLoadTimeout()
        pageLoading = false
        webView.stopLoading()
        showFailure(
            title: "Сервер остановился",
            detail: "Дневник перестал работать, потому что локальный сервер завершился. Нажмите «Повторить», чтобы запустить его снова."
        )
    }

    private func stopOwnedServer() {
        guard serverOwned, let process = serverProcess else {
            serverProcess = nil
            serverOwned = false
            return
        }
        serverProcess = nil
        serverOwned = false
        process.terminationHandler = nil
        terminateProcess(process, grace: 3)
    }

    private func terminateProcess(_ process: Process, grace: TimeInterval) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(grace)
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    private func serverFailureDetail(log: String, timedOut: Bool) -> String {
        if log.contains("Порт") && log.contains("занят") {
            return "Порт \(serverPort) занят другой программой. Закройте её и нажмите «Повторить»."
        }
        if timedOut {
            return "Сервер не ответил за 12 секунд. Нажмите «Повторить» или запустите start.command — он покажет ошибку в окне Терминала. Журнал: \(serverLogPath)."
        }
        return "Сервер завершился с ошибкой. Нажмите «Повторить». Если не поможет, запустите start.command — он покажет причину в окне Терминала. Журнал: \(serverLogPath)."
    }

    /* ---------- WKWebView: навигация, файлы, загрузки ---------- */

    private func isLocalDiaryURL(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "about" {
            return url.absoluteString == "about:blank"
        }
        if scheme == "blob" {
            return url.absoluteString.hasPrefix("blob:http://127.0.0.1:\(serverPort)/")
                || url.absoluteString.hasPrefix("blob:https://127.0.0.1:\(serverPort)/")
        }
        guard scheme == "http" || scheme == "https" else { return false }
        return url.host?.lowercased() == "127.0.0.1" && url.port == serverPort
    }

    private func openExternalOnce(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return
        }
        let now = Date()
        if let lastURL = lastExternalOpenURL,
           let lastDate = lastExternalOpenDate,
           lastURL == url,
           now.timeIntervalSince(lastDate) < 1.0 {
            return
        }
        lastExternalOpenURL = url
        lastExternalOpenDate = now
        NSWorkspace.shared.open(url)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.shouldPerformDownload {
            if isLocalDiaryURL(url) {
                decisionHandler(.download)
            } else {
                openExternalOnce(url)
                decisionHandler(.cancel)
            }
            return
        }
        if isLocalDiaryURL(url) {
            decisionHandler(.allow)
            return
        }
        if navigationAction.targetFrame?.isMainFrame ?? true {
            openExternalOnce(url)
        }
        decisionHandler(.cancel)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           !isLocalDiaryURL(navigationResponse.response.url) {
            decisionHandler(.cancel)
            return
        }
        if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isQuitting, serverAvailable, isLocalDiaryURL(webView.url) else { return }
        pageLoading = false
        cancelPageLoadTimeout()
        showWebView()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(error)
    }

    private func handleNavigationFailure(_ error: Error) {
        guard !isQuitting else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        guard pageLoading else { return }
        failPage(
            "Не удалось открыть дневник",
            detail: "Сервер запущен, но страница не загрузилась. Нажмите «Повторить» или откройте дневник в Safari через меню «Файл»."
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isQuitting else { return }
        cancelPageLoadTimeout()
        pageLoading = false
        showFailure(
            title: "Дневник перестал отвечать",
            detail: "Окно дневника пришлось перезагрузить. Нажмите «Повторить», чтобы открыть его снова."
        )
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if isLocalDiaryURL(url) {
                webView.load(navigationAction.request)
            } else {
                openExternalOnce(url)
            }
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection

        // В дневнике два поля выбора файла: фотографии (несколько, image/*)
        // и резервная копия (один файл .json).
        if parameters.allowsMultipleSelection {
            panel.allowedContentTypes = [.image]
            panel.message = "Выберите фотографии (не больше пяти)."
            panel.prompt = "Добавить"
        } else {
            panel.allowedContentTypes = [.json]
            panel.message = "Выберите резервную копию дневника в формате JSON."
            panel.prompt = "Открыть"
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK {
                completionHandler(panel.urls)
            } else {
                completionHandler(nil)
            }
        }
        if window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        adoptDownload(download)
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        adoptDownload(download)
    }

    private func adoptDownload(_ download: WKDownload) {
        cancelledDownloads.remove(ObjectIdentifier(download))
        download.delegate = self
        activeDownloads.append(download)
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let panel = NSSavePanel()
        panel.title = "Сохранить резервную копию"
        panel.prompt = "Сохранить"
        panel.nameFieldStringValue = suggestedFilename
        panel.canCreateDirectories = true
        if suggestedFilename.lowercased().hasSuffix(".json") {
            panel.allowedContentTypes = [.json]
        }
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            guard let self else { return }
            if result == .OK, let url = panel.url {
                completionHandler(url)
            } else {
                self.cancelledDownloads.insert(ObjectIdentifier(download))
                completionHandler(nil)
            }
        }
        if window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        activeDownloads.removeAll { $0 === download }
        cancelledDownloads.remove(ObjectIdentifier(download))
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let identifier = ObjectIdentifier(download)
        activeDownloads.removeAll { $0 === download }
        if cancelledDownloads.remove(identifier) != nil {
            return
        }
        guard !isQuitting else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return
        }
        showAlert(
            title: "Не удалось сохранить файл",
            text: "Попробуйте ещё раз. Если окно сохранения закрыть без выбора места, файл не сохранится."
        )
    }

    private func showAlert(title: String, text: String) {
        guard !isQuitting else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Понятно")
        if window.isVisible {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /* ---------- Поиск проекта, Node.js, проверка сервера ---------- */

    private func findProjectURL() -> URL? {
        var candidates = [Bundle.main.bundleURL.deletingLastPathComponent()]
        if let fallback = Bundle.main.object(forInfoDictionaryKey: "ProjectPath") as? String, !fallback.isEmpty {
            candidates.append(URL(fileURLWithPath: fallback, isDirectory: true))
        }
        for candidate in candidates {
            let server = candidate.appendingPathComponent("server.mjs")
            let html = candidate.appendingPathComponent("index.html")
            if FileManager.default.fileExists(atPath: server.path),
               FileManager.default.fileExists(atPath: html.path) {
                return candidate
            }
        }
        return nil
    }

    private func findNode() -> URL? {
        let candidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            if let major = nodeMajorVersion(path), major >= 24 {
                return URL(fileURLWithPath: path)
            }
        }

        let shell = runCapture("/bin/zsh", ["-lc", "command -v node"])
        if shell.status == 0 {
            for line in shell.output.split(separator: "\n").map(String.init) {
                let path = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if path.hasPrefix("/"),
                   FileManager.default.isExecutableFile(atPath: path),
                   let major = nodeMajorVersion(path),
                   major >= 24 {
                    return URL(fileURLWithPath: path)
                }
            }
        }
        return nil
    }

    private func nodeMajorVersion(_ path: String) -> Int? {
        let result = runCapture(path, ["-p", "process.versions.node"])
        guard result.status == 0 else { return nil }
        let version = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = version.split(separator: ".").first, let major = Int(first) else { return nil }
        return major
    }

    private func isServerRunning() -> Bool {
        let result = runCapture("/usr/bin/curl", [
            "-sS",
            "--noproxy", "*",
            "--max-time", "1",
            "--connect-timeout", "0.4",
            "-H", "X-Diary-Request: 1",
            healthURL
        ])
        return result.status == 0 && result.output.contains("\"app\":\"chto-ya-el\"")
    }

    @discardableResult
    private func runCapture(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, "")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /* ---------- Лог сервера ---------- */

    private func logDirectoryURL() -> URL? {
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return nil
        }
        return library.appendingPathComponent("Logs/ChtoYaEl", isDirectory: true)
    }

    private func logFileURL() -> URL? {
        logDirectoryURL()?.appendingPathComponent("server.log")
    }

    private func openLogFile() -> FileHandle? {
        guard let directory = logDirectoryURL(), let file = logFileURL() else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            logHandle?.closeFile()
            logHandle = handle
            return handle
        } catch {
            return nil
        }
    }

    private func readLogTail() -> String {
        guard let file = logFileURL(), let data = try? Data(contentsOf: file) else { return "" }
        let text = String(decoding: data.suffix(4000), as: UTF8.self)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /* ---------- Действия ---------- */

    @objc private func openInSafariAction() {
        guard serverAvailable, !isQuitting else { return }
        if let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            NSWorkspace.shared.open(
                [serverURL],
                withApplicationAt: safari,
                configuration: NSWorkspace.OpenConfiguration(),
                completionHandler: nil
            )
        } else {
            NSWorkspace.shared.open(serverURL)
        }
    }

    @objc private func reloadAction() {
        guard serverAvailable, !isQuitting else { return }
        attempt += 1
        let generation = attempt
        pageLoading = false
        cancelPageLoadTimeout()
        webView.stopLoading()
        loadDiary(generation: generation)
    }

    @objc private func retryAction() {
        ensureServerAndLoad()
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}

let application = NSApplication.shared
let applicationDelegate = AppDelegate()
application.delegate = applicationDelegate
application.setActivationPolicy(.regular)
application.run()
