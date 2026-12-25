# -*- coding: utf-8 -*-
"""静态校验：JS 语法 + JSON + ObjC 括号/字符串平衡 + 头文件。"""
import json, os, re, subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
js = os.path.join(HERE, "gac_points_engine.js")
r = subprocess.run(["node", "--check", js], capture_output=True, text=True)
print("JS_SYNTAX", "OK" if r.returncode == 0 else "FAIL " + r.stderr[:300])
assert r.returncode == 0

json.load(open(os.path.join(HERE, "policy.json"), encoding="utf-8"))
print("POLICY_JSON OK")

s = open(os.path.join(HERE, "GACPoints.m"), encoding="utf-8").read()
# 先替换字符串字面量再剥注释, 避免 URL 中的 // 被误判为注释
s2 = re.sub(r'@?"(?:\\.|[^"\\])*"', '""', s)
s2 = re.sub(r"//[^\n]*", "", s2)
s2 = re.sub(r"/\*[\s\S]*?\*/", "", s2)
ok = True
for a, b in [("{", "}"), ("(", ")"), ("[", "]")]:
    good = s2.count(a) == s2.count(b)
    ok = ok and good
    print("BALANCE", a, b, s2.count(a), s2.count(b), "OK" if good else "MISMATCH")
print("OBJC_LINES", len(s.splitlines()))
h = open(os.path.join(HERE, "GACPoints_JS.h"), encoding="utf-8").read()
print("HEADER", "OK" if h.startswith("// Auto-generated") and "#define GACP_JS @" in h else "FAIL")
# 前缀残留检查
leftover = [k for k in ("TBWG", "TBWT", "tbwg", "tbwt", "__tbwt", "tbwool.log") if k in s]
print("PREFIX", "OK" if not leftover else "LEFTOVER " + ",".join(leftover))
print("RESULT", "PASS" if ok and not leftover else "CHECK_NEEDED")
