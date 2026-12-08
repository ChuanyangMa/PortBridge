format = "UDZO"
files = [defines.get("app", "macOS-源码/dist/PortBridge.app")]
symlinks = {"Applications": "/Applications"}
background = "packaging/installer-background.tiff"
window_rect = ((160, 160), (500, 212))
icon_size = 80
text_size = 13
icon_locations = {"PortBridge.app": (123, 91), "Applications": (377, 91)}
