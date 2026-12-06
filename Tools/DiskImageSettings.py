"""Finder layout for the Space Tempo disk image."""

from pathlib import Path

application = Path(defines["app"])
files = [str(application)]
symlinks = {"Applications": "/Applications"}
format = "UDZO"
background = "builtin-arrow"
window_rect = ((170, 160), (640, 280))
icon_locations = {application.name: (152, 128), "Applications": (488, 128)}
icon_size = 112
text_size = 13
show_icon_preview = False
