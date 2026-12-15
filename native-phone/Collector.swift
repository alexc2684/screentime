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
    var devices = [Candidate]()
    var prompted = false
    let preference = "selectedPeerDigest"
    func applicationShouldHandleReopen(_ sender:NSApplication, hasVisibleWindows flag:Bool) -> Bool {
        if !flag && !running { choose() }
        return true
    }
    @objc func choose() {
        guard !running else { return }
        let dialog = NSAlert()
        dialog.messageText = "Choose a synced iPhone"
        dialog.informativeText = "If the hardware model is missing, confirm your iPhone by its name or last file update. Only select your own phone. Known iPads are excluded. Automatic uses verified iPhone models only."
        let popup = NSPopUpButton(frame:NSRect(x:0,y:0,width:365,height:28))
        popup.autoenablesItems = false
        popup.addItem(withTitle:"Automatic")
        for device in devices {
            let date = device.modified.map{DateFormatter.localizedString(from:$0,dateStyle:.short,timeStyle:.short)} ?? "no records"
            let model = device.model.isEmpty ? "unverified" : device.model
            let title = device.name.isEmpty ? "Unnamed mobile device" : device.name
            let entry = NSMenuItem(title:"\(title) · \(model) · \(date)",action:nil,keyEquivalent:"")
            entry.isEnabled = device.selectable
            popup.menu?.addItem(entry)
            if device.digest == UserDefaults.standard.string(forKey:preference) { popup.select(entry) }
        }
        dialog.accessoryView = popup
        dialog.addButton(withTitle:"Apply")
        dialog.addButton(withTitle:"Cancel")
        NSApp.activate(ignoringOtherApps:true)
        if dialog.runModal() == .alertFirstButtonReturn {
            let index = popup.indexOfSelectedItem-1
            if index < 0 { UserDefaults.standard.removeObject(forKey:preference) }
            else if devices.indices.contains(index), devices[index].selectable {
                UserDefaults.standard.set(devices[index].digest,forKey:preference)
            }
            refresh()
        }
    }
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
        _ = line("Choose iPhone…",#selector(choose))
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
        let pin = UserDefaults.standard.string(forKey:preference)
        DispatchQueue.global(qos:.utility).async {
            let t = seconds()
            let sample: Snapshot
            var options = [Candidate]()
            do {
                sample = try scan(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),now:t,pin:pin) { options = $0 }
            } catch {
                let cause = (error as? Issue) ?? ((error as NSError).code == NSFileReadNoSuchFileError ? .waiting : .access)
                sample = Snapshot(generated:t,status:cause.rawValue,phoneCount:0,skipped:0,spans:[])
            }
            var result = sample.status
            do { try save(sample,in:phoneFolder) } catch { result = "Cannot save the private snapshot" }
            let duration = total(clip(sample.spans,seconds(Calendar.current.startOfDay(for:Date())),t))
            let label = result + (sample.spans.isEmpty ? "" : (duration == 0 ? " · No sessions synced today" : " · Today \(duration/3600)h \(duration/60%60)m"))
            let found = options
            DispatchQueue.main.async {
                self.info.title = label
                self.item.button?.toolTip = "PhoneTime · " + label
                self.last.title = "Checked " + DateFormatter.localizedString(from:Date(),dateStyle:.none,timeStyle:.short)
                self.running = false
                self.devices = found
                if !self.prompted && !found.isEmpty && sample.spans.isEmpty && pin == nil {
                    self.prompted = true
                    self.choose()
                }
            }
        }
    }
}
