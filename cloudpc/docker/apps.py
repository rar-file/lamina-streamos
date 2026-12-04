#!/usr/bin/env python3
"""apps.py APPS_JSON: Sunshine's apps on a cloud PC. The Desktop app with the prep command res.sh (the
screen takes the size the Lamina asks for, and back afterwards), and "Lamina robot" (CI's robot
Lamina: the same, plus a moving test picture for 5 min, robot_motion.sh). Adds or fixes only these;
leaves any other app as it is. Prints "changed" when it wrote the file."""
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
changed = False
if desk.get("prep-cmd") != want:
    desk["prep-cmd"] = want
    changed = True
robot = {"name": "Lamina robot", "image-path": "desktop.png", "prep-cmd": want, "cmd": "/opt/lamina/robot_motion.sh"}
old = next((a for a in apps if a.get("name") == robot["name"]), None)
if old != robot:
    if old is not None:
        apps.remove(old)
    apps.append(robot)
    changed = True
if changed:
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=4)
    os.replace(tmp, path)
    print("changed")
