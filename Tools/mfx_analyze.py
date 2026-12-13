#!/usr/bin/env python3
"""MFX 抓帧分析器：解析 cap_*.log / cap_*.bin，输出每特征时间序列与变化点。

用法：
  python3 mfx_analyze.py cap_squat9.log            # 分析日志
  python3 mfx_analyze.py cap_xxx.bin --bin         # 分析二进制抓帧（len-prefixed 记录）
  python3 mfx_analyze.py cap_xxx.log --char EB05   # 只看某特征
  python3 mfx_analyze.py cap_xxx.log --live        # 高亮非零/变化帧（深蹲活值）
"""
import sys, re, argparse

LOG_LINE = re.compile(r"^(\d\d:\d\d:\d\d\.\d\d\d) (\S+) len=(\d+)((?:\s+\S+)*)$")

def parse_log(path):
    """返回 [(t, uuid, [bytes...]), ...]，t 为秒浮点（当日累计）。"""
    rows = []
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            m = LOG_LINE.match(line.rstrip("\n"))
            if not m:
                continue
            hh, mm, ss = m.group(1).split(":")
            t = int(hh) * 3600 + int(mm) * 60 + float(ss)
            vals = [int(x, 16) for x in m.group(4).split()] if m.group(4) else []
            rows.append((t, m.group(2), vals))
    return rows

def parse_bin(path):
    """二进制格式：[len byte][payload bytes]，一条记录一帧。"""
    rows = []
    with open(path, "rb") as f:
        data = f.read()
    i = 0
    while i < len(data):
        n = data[i]
        payload = data[i + 1:i + 1 + n]
        if len(payload) < n:
            break
        rows.append((None, None, list(payload)))
        i += 1 + n
    return rows

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("file")
    ap.add_argument("--bin", action="store_true", help="输入为二进制抓帧文件")
    ap.add_argument("--char", help="只看该特征（子串匹配，如 EB05）")
    ap.add_argument("--live", action="store_true", help="高亮非零值帧")
    args = ap.parse_args()

    rows = parse_bin(args.file) if args.bin else parse_log(args.file)
    if args.char:
        rows = [r for r in rows if args.char in (r[1] or "")]
    if not rows:
        print("（无匹配帧）")
        return

    # 按特征分组统计
    groups = {}
    for t, uuid, vals in rows:
        key = uuid or "(bin)"
        groups.setdefault(key, []).append((t, vals))

    print(f"总帧数 {len(rows)}，特征数 {len(groups)}\n")
    for key, seq in sorted(groups.items()):
        distinct = {tuple(v) for _, v in seq}
        nonzero = any(any(v) for _, v in seq)
        flag = "★ 活" if len(distinct) > 1 else "  冻结"
        print(f"{flag} {key}  帧数={len(seq)}  distinct={len(distinct)}  非零={'是' if nonzero else '否'}")
        if len(distinct) > 1:
            print(f"    时间序列（前 12 个变化点）：")
            last = None
            shown = 0
            for t, v in seq:
                if tuple(v) != last:
                    print(f"      t={t if t is not None else '?'}  {' '.join(f'{b:02x}' for b in v)}")
                    last = tuple(v)
                    shown += 1
                    if shown >= 12:
                        print("      …（截断）")
                        break
    if args.live:
        print("\n★ 非零帧明细：")
        for t, uuid, vals in rows:
            if any(vals):
                print(f"  t={t} {uuid}  {' '.join(f'{b:02x}' for b in vals)}")

if __name__ == "__main__":
    main()
