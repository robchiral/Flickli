import AppKit

let application = NSApplication.shared
let controller = FlickliController()
application.setActivationPolicy(.regular)
application.delegate = controller
application.run()
