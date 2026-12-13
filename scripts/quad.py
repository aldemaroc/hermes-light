#!/usr/bin/env python3
import sys, os, urllib.request, json, datetime
tag = sys.argv[1]
tok = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
def get(u):
    h = {"Accept": "application/vnd.github+json"}
    if tok: h["Authorization"] = f"Bearer {tok}"
    req = urllib.request.Request(u, headers=h)
    with urllib.request.urlopen(req) as r: return json.load(r)
dt = None
try:
    ref = get(f"https://api.github.com/repos/NousResearch/hermes-agent/git/refs/tags/{tag}")
    sha = ref["object"]["sha"]; typ = ref["object"]["type"]
    if typ == "tag":
        obj = get(f"https://api.github.com/repos/NousResearch/hermes-agent/git/tags/{sha}")
        dt = datetime.datetime.fromisoformat(obj["tagger"]["date"].replace("Z", "+00:00"))
    else:
        c = get(f"https://api.github.com/repos/NousResearch/hermes-agent/commits/{sha}")
        dt = datetime.datetime.fromisoformat(c["commit"]["committer"]["date"].replace("Z", "+00:00"))
except Exception as e:
    print(f"quad fallback: {e}", file=sys.stderr)
    rel = get(f"https://api.github.com/repos/NousResearch/hermes-agent/releases/tags/{tag}")
    dt = datetime.datetime.fromisoformat(rel["published_at"].replace("Z", "+00:00"))
epoch = int(dt.timestamp())
year = dt.year
hour_of_year = int((dt - datetime.datetime(year, 1, 1, tzinfo=datetime.timezone.utc)).total_seconds() // 3600)
sec_of_hour = int((dt - dt.replace(minute=0, second=0, microsecond=0)).total_seconds())
print(f"{year}.{hour_of_year}.{sec_of_hour}.0")
print(epoch, file=sys.stderr)
