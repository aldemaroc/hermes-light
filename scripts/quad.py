#!/usr/bin/env python3
import sys, urllib.request, json, datetime
tag = sys.argv[1]
def get(u):
    req = urllib.request.Request(u, headers={"Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req) as r: return json.load(r)
ref = get(f"https://api.github.com/repos/NousResearch/hermes-agent/git/refs/tags/{tag}")
sha = ref["object"]["sha"]
obj = get(f"https://api.github.com/repos/NousResearch/hermes-agent/git/tags/{sha}")
dt = datetime.datetime.fromisoformat(obj["tagger"]["date"].replace("Z", "+00:00"))
epoch = int(dt.timestamp())
year = dt.year
hour_of_year = int((dt - datetime.datetime(year, 1, 1, tzinfo=datetime.timezone.utc)).total_seconds() // 3600)
sec_of_hour = int((dt - dt.replace(minute=0, second=0, microsecond=0)).total_seconds())
print(f"{year}.{hour_of_year}.{sec_of_hour}.0")
print(epoch, file=sys.stderr)
