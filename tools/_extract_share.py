import re
import sys

path = sys.argv[1]
s = open(path, encoding="utf-8", errors="ignore").read()
print("chars", len(s))
texts = re.findall(r'"text":"(.{10,600}?)"', s)
print("text nodes", len(texts))
seen = set()
out = []
for t in texts:
    t = t.replace("\\n", "\n").replace('\\"', '"')
    if t in seen:
        continue
    seen.add(t)
    out.append(t)
with open(sys.argv[2], "w", encoding="utf-8") as f:
    f.write("\n\n".join(out))
print("written", len(out))