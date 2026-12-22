# -*- coding: utf-8 -*-
"""静态校验 TBFuqiRedeem 源码。"""
import os, re, json
HERE = os.path.dirname(os.path.abspath(__file__))
s = open(os.path.join(HERE, "TBFuqiRedeem.m"), encoding="utf-8").read()
json.load(open(os.path.join(HERE, "policy.json"), encoding="utf-8"))
js = open(os.path.join(HERE, "tbfuqi_engine.js"), encoding="utf-8").read()
print("JS_LEN", len(js))
s2 = re.sub(r"//[^\n]*", "", s)
s2 = re.sub(r"/\*[\s\S]*?\*/", "", s2)
s2 = re.sub(r'@?"(?:\\.|[^"\\])*"', '""', s2)
ok = True
for a, b in [("{", "}"), ("(", ")"), ("[", "]")]:
    good = s2.count(a) == s2.count(b)
    ok = ok and good
    print("BALANCE", a, b, s2.count(a), s2.count(b), "OK" if good else "MISMATCH")
print("OBJC_LINES", len(s.splitlines()))
h = open(os.path.join(HERE, "TBFuqiRedeem_JS.h"), encoding="utf-8").read()
print("HEADER", "OK" if h.startswith("// Auto-generated") and "#define TBFQ_JS @" in h else "FAIL")
print("RESULT", "PASS" if ok else "CHECK_NEEDED")
