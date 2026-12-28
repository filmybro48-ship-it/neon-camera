import json, subprocess, sys
raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"])
data = json.loads(raw)["devices"]
cands = []
for rt, devs in data.items():
    if "iOS" not in rt:
        continue
    for d in devs:
        name = d.get("name", "")
        if d.get("isAvailable") and "iPhone" in name:
            prio = 0 if "17 Pro Max" in name else (1 if "Pro Max" in name else 2)
            cands.append((prio, rt, d["udid"]))
cands.sort()
if not cands:
    sys.exit(1)
print(cands[0][2])
