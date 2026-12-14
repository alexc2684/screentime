import AppKit
import ServiceManagement

@main
final class PhoneTime: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = PhoneTime()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    var item: NSStatusItem!
    var running = false
    var info: NSMenuItem!
    var last: NSMenuItem!
    var login: NSMenuItem!
    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName:"iphone",accessibilityDescription:"PhoneTime")
        item.button?.toolTip = "PhoneTime"
        let menu = NSMenu()
        func line(_ title:String, _ action:Selector? = nil) -> NSMenuItem {
            let entry = menu.addItem(withTitle:title,action:action,keyEquivalent:"")
            entry.target = self
            return entry
        }
        _ = line("PhoneTime  ·  iPhone only")
        info = line("Reading synced iPhone activity…")
        last = line("Refresh every 15 minutes")
        menu.addItem(.separator())
        _ = line("Refresh now",#selector(refresh))
        login = line("Open at login",#selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        _ = line("Quit PhoneTime",#selector(quit))
        item.menu = menu
        Timer.scheduledTimer(withTimeInterval:900,repeats:true) { [weak self] _ in self?.refresh() }.tolerance = 30
        refresh()
    }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func toggleLogin() {
        do {
            let service = SMAppService.mainApp
            if service.status == .enabled { try service.unregister() } else { try service.register() }
            login.state = service.status == .enabled ? .on : .off
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { last.title = "Check Login Items in System Settings" }
    }
    @objc func refresh() {
        guard !running else { return }
        running = true
        DispatchQueue.global(qos:.utility).async {
            let t = seconds()
            let sample: Snapshot
            do {
                sample = try scan(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),now:t)
            } catch {
                let cause = (error as? Issue) ?? ((error as NSError).code == NSFileReadNoSuchFileError ? .waiting : .access)
                sample = Snapshot(generated:t,status:cause.rawValue,phoneCount:0,skipped:0,spans:[])
            }
            var result = sample.status
            do { try save(sample,in:phoneFolder) } catch { result = "Cannot save the private snapshot" }
            let duration = total(clip(sample.spans,seconds(Calendar.current.startOfDay(for:Date())),t))
            let label = result + (sample.spans.isEmpty ? "" : " · Today \(duration/3600)h \(duration/60%60)m")
            DispatchQueue.main.async {
                self.info.title = label
                self.item.button?.toolTip = "PhoneTime · " + label
                self.last.title = "Checked " + DateFormatter.localizedString(from:Date(),dateStyle:.none,timeStyle:.short)
                self.running = false
            }
        }
    }
}
