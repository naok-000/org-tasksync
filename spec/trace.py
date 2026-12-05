#!/usr/bin/env python3
"""Print a TLC counterexample of OrgTaskSync as short lines per step.

    tlc ... MCSmall | python3 spec/trace.py
"""
import re
import sys


def tokens(s):
    pat = re.compile(r'\s*(<<|>>|\|->|"[^"]*"|-?\d+|[A-Za-z_][A-Za-z_0-9]*|[\[\]{},()=:@])')
    pos = 0
    while pos < len(s):
        m = pat.match(s, pos)
        if not m:
            if s[pos:].strip() == "":
                return
            raise ValueError("cannot parse at: " + s[pos:pos + 40])
        pos = m.end()
        yield m.group(1)


def parse(s):
    toks = list(tokens(s))
    i = 0

    def value():
        nonlocal i
        t = toks[i]
        i += 1
        if t == "<<":
            items = []
            while toks[i] != ">>":
                items.append(value())
                if toks[i] == ",":
                    i += 1
            i += 1
            return tuple(items)
        if t == "{":
            items = []
            while toks[i] != "}":
                items.append(value())
                if toks[i] == ",":
                    i += 1
            i += 1
            return ("set", tuple(items))
        if t == "[":
            rec = {}
            while toks[i] != "]":
                k = toks[i]
                assert toks[i + 1] == "|->", toks[i:i + 3]
                i += 2
                rec[k.strip('"')] = value()
                if toks[i] == ",":
                    i += 1
            i += 1
            return rec
        if t.startswith('"'):
            return t[1:-1]
        if t == "TRUE":
            return True
        if t == "FALSE":
            return False
        if re.fullmatch(r"-?\d+", t):
            return int(t)
        raise ValueError("unexpected token " + t)

    v = value()
    return v


def states(text):
    """Yield dicts var -> value for each state of the trace."""
    blocks = re.split(r"^State \d+: .*$", text, flags=re.M)[1:]
    for b in blocks:
        b = b.split("\n\n")[0]
        vars_ = {}
        for part in re.split(r"^/\\ ", b.strip(), flags=re.M):
            if not part.strip():
                continue
            name, _, val = part.partition(" = ")
            vars_[name.strip()] = parse(val)
        yield vars_


def op_str(o):
    who = f'{o["dev"]}#{o["seq"]}@{o["ts"]}'
    if o["kind"] == "create":
        return f'create h{o["id"]} under {o["parent"] or "top"} in {o["file"]} val={o["v"]} arch={o["a"]} ({who})'
    if o["kind"] == "move":
        return f'move h{o["id"]} under {o["parent"] or "top"} in {o["file"]} ({who})'
    if o["field"] == "val":
        return f'set h{o["id"]} val={o["v"]} ({who})'
    return f'set h{o["id"]} archived={o["a"]} ({who})'


def org_str(O):
    def subtree(h, depth):
        r = O[h - 1]
        tag = " :ARCHIVE:" if r["arch"] else ""
        s = f'{"*" * depth} h{h}={r["val"]}{tag}'
        kids = [k for k in range(1, len(O) + 1) if O[k - 1]["in"] and O[k - 1]["parent"] == h]
        return " ".join([s] + [subtree(k, depth + 1) for k in kids])
    out = []
    for f in ("F1", "F2"):
        tops = [h for h in range(1, len(O) + 1)
                if O[h - 1]["in"] and O[h - 1]["file"] == f and O[h - 1]["parent"] == 0]
        out.append(f"{f}[{' '.join(subtree(h, 1) for h in tops)}]")
    return " ".join(out)


def cache_str(C):
    out = []
    for h, b in enumerate(C, 1):
        if b["has"]:
            out.append(f'h{h}:{b["file"]}/{b["parent"] or "top"} read={b["readBack"]["val"]}'
                       f'{"/A" if b["readBack"]["arch"] else ""} wrote={b["written"]["val"]}'
                       f'{"/A" if b["written"]["arch"] else ""}')
    return "; ".join(out)


def act_str(a):
    kind = a[0]
    if kind == "sync":
        ops = [op_str(o) for o in a[2]]
        return f"Emacs {a[1]} syncs" + (": writes " + ", ".join(ops) if ops else ": writes nothing")
    if kind == "phone":
        return "iPhone writes " + ", ".join(op_str(o) for o in a[1])
    if kind == "deliver":
        return f"{a[2]} receives {a[1]}'s log up to #{a[3]}"
    if kind == "edit":
        return f"user on {a[1]} edits h{a[2]} to {a[3]}"
    if kind == "toggle-archive-tag":
        return f"user on {a[1]} toggles the ARCHIVE tag of h{a[2]}"
    if kind == "refile":
        return f"user on {a[1]} moves h{a[2]} under {('h%d' % a[4]) if a[4] else 'top'} in {a[3]}"
    if kind == "delete":
        return f"user on {a[1]} deletes h{a[2]} and its subtree"
    if kind == "add":
        return f"user on {a[1]} adds h{a[2]} under {('h%d' % a[4]) if a[4] else 'top'} in {a[3]}"
    if kind == "save":
        return f"user on {a[1]} saves {a[2]}"
    return str(a)


def main():
    text = sys.stdin.read()
    m = re.search(r"^Error: (Invariant .*|.*violated.*)$", text, flags=re.M)
    if m:
        print(m.group(1))
    for line in re.findall(r'^<<"settle".*$', text, flags=re.M):
        print("  " + line)
    prev = None
    for n, s in enumerate(states(text), 1):
        print(f"{n:2}. {act_str(s['act'])}")
        for e in ("A", "B"):
            if prev is None or s["org"][e] != prev["org"][e] or s["dirty"][e] != prev["dirty"][e]:
                d = s["dirty"][e][1]
                print(f"      {e} org: {org_str(s['org'][e])}" + (f"  unsaved: {', '.join(d)}" if d else ""))
            if prev is None or s["cache"][e] != prev["cache"][e]:
                print(f"      {e} cache: {cache_str(s['cache'][e])}")
        if s["problem"]:
            print(f"      problem: {s['problem']}")
        prev = s


if __name__ == "__main__":
    main()
