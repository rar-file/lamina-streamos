#!/usr/bin/env python3
"""apps.py APPS_JSON: Sunshine's Desktop app with the cloud PC's prep command (res.sh: the screen
takes the size the Lamina asks for, and back afterwards). Adds or fixes only that; leaves any other
app as it is. Prints "changed" when it wrote the file."""
import json, os, sys

path = sys.argv[1]
want = [{"do": "/opt/lamina/res.sh do", "undo": "/opt/lamina/res.sh undo", "elevated": False}]
try:
    data = json.load(open(path))
except (OSError, ValueError):
    data = {"env": {}, "apps": []}
apps = data.setdefault("apps", [])
desk = next((a for a in apps if a.get("name") == "Desktop"), None)
if desk is None:
    desk = {"name": "Desktop", "image-path": "desktop.png"}
    apps.insert(0, desk)
if desk.get("prep-cmd") != want:
    desk["prep-cmd"] = want
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=4)
    os.replace(tmp, path)
    print("changed")
