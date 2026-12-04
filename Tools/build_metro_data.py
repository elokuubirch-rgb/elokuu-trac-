import json, math, sys

geom_path, stops_path, out_path = sys.argv[1:4]
geom = json.load(open(geom_path))
names = {}
for e in json.load(open(stops_path))["elements"]:
    t = e.get("tags", {})
    names[e["id"]] = t.get("name:zh") or t.get("name")


def dist(a, b):
    r = 6371000
    p1, p2 = math.radians(a[0]), math.radians(b[0])
    h = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(b[1] - a[1]) / 2) ** 2
    return 2 * r * math.asin(math.sqrt(h))


def stitch(ways):
    chains = [[(p["lat"], p["lon"]) for p in w] for w in ways if len(w) >= 2]
    if not chains:
        return []
    line = chains.pop(0)
    while chains:
        best = None
        for i, c in enumerate(chains):
            for rev in (False, True):
                seg = c[::-1] if rev else c
                for at_end in (True, False):
                    gap = dist(line[-1], seg[0]) if at_end else dist(seg[-1], line[0])
                    if best is None or gap < best[0]:
                        best = (gap, i, rev, at_end)
        gap, i, rev, at_end = best
        seg = chains.pop(i)
        seg = seg[::-1] if rev else seg
        line = line + seg[1:] if at_end else seg[:-1] + line
    return line


def project(line, cum, point):
    best = (float("inf"), 0.0)
    for i in range(len(line) - 1):
        a, b = line[i], line[i + 1]
        ax, ay = a[1] * math.cos(math.radians(a[0])), a[0]
        bx, by = b[1] * math.cos(math.radians(a[0])), b[0]
        px, py = point[1] * math.cos(math.radians(a[0])), point[0]
        dx, dy = bx - ax, by - ay
        L = dx * dx + dy * dy
        t = 0 if L == 0 else max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / L))
        q = (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
        d = dist(point, q)
        if d < best[0]:
            best = (d, cum[i] + dist(a, q))
    return best


lines = {}
stations = {}
for rel in geom["elements"]:
    tags = rel["tags"]
    ref = tags.get("ref", "")
    if not ref or ";" in ref:
        continue
    stops = []
    for m in rel["members"]:
        if m["type"] == "node" and m.get("role", "").startswith("stop"):
            n = names.get(m["ref"])
            if n and (not stops or stops[-1][0] != n):
                stops.append((n, (m["lat"], m["lon"])))
    ways = [m["geometry"] for m in rel["members"] if m["type"] == "way" and m.get("role", "") == "" and "geometry" in m]
    shape = stitch(ways)
    if len(stops) < 2 or len(shape) < 2:
        continue
    if ref in lines and len(lines[ref]["stops"]) >= len(stops):
        continue
    if dist(shape[0], stops[0][1]) > dist(shape[-1], stops[0][1]):
        shape = shape[::-1]
    lines[ref] = {"stops": stops, "shape": shape, "name": tags.get("name:zh") or tags.get("name")}

out = {"source": "OpenStreetMap contributors, ODbL", "city": "深圳", "stations": [], "lines": []}
index = {}
for ref in sorted(lines, key=lambda r: (len(r), r)):
    data = lines[ref]
    shape = data["shape"]
    cum = [0.0]
    for a, b in zip(shape, shape[1:]):
        cum.append(cum[-1] + dist(a, b))
    stop_entries = []
    for n, p in data["stops"]:
        off, along = project(shape, cum, p)
        key = n
        if key not in index:
            index[key] = len(out["stations"])
            out["stations"].append({"name": n, "lat": round(p[0], 6), "lon": round(p[1], 6)})
        stop_entries.append({"station": index[key], "along": round(along, 1), "offset": round(off, 1)})
    simplified = [shape[0]]
    for p in shape[1:-1]:
        if dist(simplified[-1], p) >= 25:
            simplified.append(p)
    simplified.append(shape[-1])
    s_cum = [0.0]
    for a, b in zip(simplified, simplified[1:]):
        s_cum.append(s_cum[-1] + dist(a, b))
    out["lines"].append({
        "ref": ref,
        "name": f"{ref}号线" if ref[0].isdigit() else ref,
        "stops": stop_entries,
        "shape": [[round(p[0], 6), round(p[1], 6)] for p in simplified],
        "shapeAlong": [round(v, 1) for v in s_cum],
        "length": round(cum[-1], 1),
    })
    bad = [s for s in stop_entries if s["offset"] > 300]
    print(ref, len(stop_entries), "stops", round(cum[-1] / 1000, 1), "km", len(simplified), "pts", "far stops:", len(bad))
json.dump(out, open(out_path, "w"), ensure_ascii=False, separators=(",", ":"))
print("stations", len(out["stations"]))
