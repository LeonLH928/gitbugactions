import glob, json
T = ["PASS", "TYPE_A", "TYPE_B", "TYPE_C", "TYPE_D", "TYPE_E"]
tot, cum, repos = 0, dict.fromkeys(T, 0), {}
print(f"{'batch':10} {'n':>4} {'cum_n':>6} " + " ".join(f"{t:>6}" for t in T) + "  types/5")
for f in sorted(glob.glob("data/experiments/until5/b*/bugs/benchmark_manifest.json")):
    m = json.load(open(f)); d = m["type_distribution"]
    tot += m["total_instances"]; repos.update(m.get("repositories", {}))
    for t in T: cum[t] += d.get(t, 0)
    print(f"{f.split('/')[3]:10} {m['total_instances']:>4} {tot:>6} " + " ".join(f"{cum[t]:>6}" for t in T)
          + f"  {sum(cum[t] > 0 for t in T[1:])}/5")
json.dump({"total_instances": tot, "type_distribution": cum, "repositories": repos}, open("data/experiments/until5/benchmark_manifest.json", "w"), indent=2)
print("STOP: all 5 types reached" if all(cum[t] > 0 for t in T[1:]) else "continue")
