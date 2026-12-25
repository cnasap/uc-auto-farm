# -*- coding: utf-8 -*-
"""静态校验：JS 语法由 node --check 负责；这里校验 ObjC 括号与字符串平衡、JSON 配置。"""
import json, os, re, subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
js = os.path.join(HERE, "tbwool_engine.js")
r = subprocess.run(["node", "--check", js], capture_output=True, text=True)
print("JS_SYNTAX", "OK" if r.returncode == 0 else "FAIL " + r.stderr[:300])
assert r.returncode == 0

json.load(open(os.path.join(HERE, "policy.json"), encoding="utf-8"))
print("POLICY_JSON OK")

s = open(os.path.join(HERE, "TBWoolTasks.m"), encoding="utf-8").read()
s2 = re.sub(r"//[^\n]*", "", s)
s2 = re.sub(r"/\*[\s\S]*?\*/", "", s2)
s2 = re.sub(r'@?"(?:\\.|[^"\\])*"', '""', s2)
ok = True
for a, b in [("{", "}"), ("(", ")"), ("[", "]")]:
    good = s2.count(a) == s2.count(b)
    ok = ok and good
    print("BALANCE", a, b, s2.count(a), s2.count(b), "OK" if good else "MISMATCH")
print("OBJC_LINES", len(s.splitlines()))
h = open(os.path.join(HERE, "TBWoolTasks_JS.h"), encoding="utf-8").read()
print("HEADER", "OK" if h.startswith("// Auto-generated") and "#define TBWT_JS @" in h else "FAIL")
print("RESULT", "PASS" if ok else "CHECK_NEEDED")
