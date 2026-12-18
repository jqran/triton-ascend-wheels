#!/bin/bash
# 检查 shell 脚本里"在函数定义之前调用了该函数"（bash -n 查不出来的那类错误）
# 支持检测顶层及任意缩进块（if/for/case 等）内的函数调用，跳过注释、函数体与 heredoc。
# 用法: check_fn_order.sh <script>；有问题则打印并退出码 1
set -uo pipefail
python3 - "$1" <<'PY'
import re, sys

lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
defs = {}
for i, ln in enumerate(lines, 1):
    m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\(\)\s*\{', ln)
    if m and m.group(1) not in defs:
        defs[m.group(1)] = i

# 预计算不在任何顶层函数体与 heredoc 内的行，检查任意缩进层的调用
bad = []
in_fn = False
fn_brace_depth = 0
heredoc_end = None
# 允许的同一行常见关键字前缀（如 "then foo" / "else foo" / "do foo"）
PREFIX_RE = re.compile(r'^(?:(?:then|else|elif|do)\s+|!\s+)*([A-Za-z_][A-Za-z0-9_]*)(?=$|\s|;)')
HEREDOC_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")

for i, ln in enumerate(lines, 1):
    if heredoc_end is not None:
        if ln.strip() == heredoc_end:
            heredoc_end = None
        continue

    stripped = ln.strip()
    if not stripped or stripped.startswith("#"):
        continue

    # 检测顶层函数定义起始
    if not in_fn and re.match(r'^[A-Za-z_][A-Za-z0-9_]*\(\)\s*\{', ln):
        in_fn = True
        fn_brace_depth = ln.count("{") - ln.count("}")
        if fn_brace_depth <= 0:
            in_fn = False
        continue

    if in_fn:
        # 函数体内部的 heredoc 也要跳过，以免里面出现孤立 "}"
        hm = HEREDOC_RE.search(ln)
        if hm:
            heredoc_end = hm.group(2)
        if re.match(r'^\}', ln):
            in_fn = False
            fn_brace_depth = 0
        continue

    # 顶层语句（含 if/for/case 块）中的 heredoc
    hm = HEREDOC_RE.search(ln)
    if hm:
        heredoc_end = hm.group(2)

    # 按常见语句分隔拆分（排除引号内的内容做粗略切分）
    no_quotes = re.sub(r'"[^"\\]*(?:\\.[^"\\]*)*"|\'[^\']*\'', '""', stripped)
    # 去掉行尾注释
    no_quotes = re.sub(r'(?:^|\s)#.*$', '', no_quotes)
    for seg in re.split(r';|&&|\|\|', no_quotes):
        seg = seg.strip()
        if not seg:
            continue
        m = PREFIX_RE.match(seg)
        if not m:
            continue
        name = m.group(1)
        if name in defs and defs[name] > i:
            bad.append((name, i, defs[name]))

for name, call, dfn in bad:
    print(f"  ❌ {name}: 第 {call} 行调用，但定义在第 {dfn} 行（晚了）")
print("  ✅ 没有'调用早于定义'的函数" if not bad else f"  共 {len(bad)} 处问题")
sys.exit(1 if bad else 0)
PY
