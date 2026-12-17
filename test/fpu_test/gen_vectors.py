#!/usr/bin/env python3
"""[2026-12-09] FPU/FpConvert の単体テスト用のテストベクタを fpref.py から作る.

出力(1行1ベクタ, 16進): opcode rm a b c expected flags
opcodeの値は src/HART_DEFS.svh の opcode_t から読む.
"""
import argparse
import os
import random
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fpref  # noqa: E402

# 64bitのマスク.
M64 = (1 << 64) - 1


def read_opcodes(path):
    """HART_DEFS.svh から F/D 命令の名前と値を読む."""
    # 名前 -> 値.
    codes = {}
    for m in re.finditer(r'^\s*(F[A-Z_]+)\s*=\s*8\'h([0-9A-Fa-f]+)', open(path).read(), re.M):
        codes[m.group(1)] = int(m.group(2), 16)
    return codes


def special_bits(is_s):
    """境界値の一覧(boxしていない生のビット列)."""
    if is_s:
        # 単精度: ±0, 最小/最大の非正規化数, 最小/最大の正規数, 1, ±∞, qNaN, sNaN など.
        mags = [0x00000000, 0x00000001, 0x007FFFFF, 0x00800000, 0x7F7FFFFF, 0x3F800000,
                0x3F800001, 0x3FFFFFFF, 0x7F800000, 0x7FC00000, 0x7F800001, 0x7FFFFFFF,
                0x4B000000, 0x4F000000, 0x5F000000, 0x3F000000, 0x00400000]
        return [m | s << 31 for m in mags for s in (0, 1)]
    mags = [0, 1, 0x000FFFFFFFFFFFFF, 0x0010000000000000, 0x7FEFFFFFFFFFFFFF,
            0x3FF0000000000000, 0x3FF0000000000001, 0x3FFFFFFFFFFFFFFF, 0x7FF0000000000000,
            0x7FF8000000000000, 0x7FF0000000000001, 0x7FFFFFFFFFFFFFFF, 0x4330000000000000,
            0x41E0000000000000, 0x43E0000000000000, 0x3FE0000000000000, 0x0008000000000000,
            0x36A0000000000000, 0x3690000000000000, 0x47EFFFFFE0000000]
    return [m | s << 63 for m in mags for s in (0, 1)]


def rand_fp(rng, is_s, center=None):
    """浮動小数点のランダムなビット列(boxなし). centerを与えると指数をその近くにする."""
    ebits, mbits = (8, 23) if is_s else (11, 52)
    width = 1 + ebits + mbits
    r = rng.random()
    if r < 0.15:
        return rng.choice(special_bits(is_s))
    if r < 0.30:
        return rng.getrandbits(width)
    bias = (1 << (ebits - 1)) - 1
    if center is None:
        center = bias
    e = center + rng.randint(-30, 30) if rng.random() < 0.8 else rng.randint(0, (1 << ebits) - 1)
    e = max(0, min((1 << ebits) - 2, e))
    m = rng.getrandbits(mbits)
    if rng.random() < 0.2:
        # 仮数の下位/上位を詰める(丸め境界を作る).
        m = ((1 << mbits) - 1) ^ (rng.getrandbits(4) << rng.randint(0, mbits - 4))
    return rng.getrandbits(1) << (width - 1) | e << mbits | m


def box(is_s, x, rng):
    """単精度はNaN-boxingする(まれにわざとboxしない)."""
    if not is_s:
        return x
    if rng.random() < 0.02:
        return rng.getrandbits(32) << 32 | x
    return 0xFFFFFFFF00000000 | x


def rand_int(rng):
    """整数入力."""
    r = rng.random()
    if r < 0.3:
        return rng.choice([0, 1, M64, 1 << 63, (1 << 63) - 1, 1 << 31, (1 << 31) - 1,
                           0xFFFFFFFF, 0xFFFFFFFF80000000, 1 << 53, (1 << 53) + 1,
                           (1 << 24) + 1, (1 << 54) - 1])
    if r < 0.6:
        return rng.getrandbits(rng.randint(1, 64))
    v = rng.getrandbits(rng.randint(1, 64))
    return (-v) & M64


def main():
    # 引数.
    ap = argparse.ArgumentParser()
    ap.add_argument('--defs', default=os.path.join(os.path.dirname(__file__), '../../src/HART_DEFS.svh'))
    ap.add_argument('--n', type=int, default=2000, help='命令ごとのベクタ数')
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-o', '--output', default='vectors.txt')
    args = ap.parse_args()

    # 乱数.
    rng = random.Random(args.seed)
    # F/D命令の名前と値.
    codes = read_opcodes(args.defs)
    # 整数入力の命令.
    int_src = re.compile(r'^(FCVT_[SD]_(W|WU|L|LU)|FMV_W_X|FMV_D_X)$')
    # 出力するベクタの数.
    count = 0
    with open(args.output, 'w') as out:
        for name, code in sorted(codes.items(), key=lambda kv: kv[1]):
            if code < 0x66:
                continue
            # 入力の形式が単精度か.
            if name == 'FCVT_D_S':
                in_s = True
            elif name == 'FCVT_S_D':
                in_s = False
            else:
                in_s = code <= 0x81
            for i in range(args.n):
                rm = rng.randint(0, 4)
                if int_src.match(name):
                    a, b, c = rand_int(rng), 0, 0
                else:
                    a = box(in_s, rand_fp(rng, in_s), rng)
                    b = box(in_s, rand_fp(rng, in_s), rng)
                    c = box(in_s, rand_fp(rng, in_s), rng)
                    if name.startswith(('FMADD', 'FMSUB', 'FNM')) and rng.random() < 0.3:
                        # 打ち消しが起きやすいように,cの指数を積の指数の近くにする.
                        ebits, mbits = (8, 23) if in_s else (11, 52)
                        bias = (1 << (ebits - 1)) - 1
                        ea = (a >> mbits) & ((1 << ebits) - 1)
                        eb = (b >> mbits) & ((1 << ebits) - 1)
                        c = box(in_s, rand_fp(rng, in_s, center=ea + eb - bias), rng)
                    if name.startswith(('FADD', 'FSUB')) and rng.random() < 0.3:
                        ebits, mbits = (8, 23) if in_s else (11, 52)
                        b = box(in_s, rand_fp(rng, in_s, center=(a >> mbits) & ((1 << ebits) - 1)), rng)
                    if name.startswith(('FMIN', 'FMAX', 'FEQ', 'FLT', 'FLE')) and rng.random() < 0.2:
                        b = a if rng.random() < 0.5 else a ^ (1 << (31 if in_s else 63))
                res, flags = fpref.run(name, a, b, c, rm)
                out.write(f'{code:02x} {rm:x} {a:016x} {b:016x} {c:016x} {res & M64:016x} {flags:02x}\n')
                count += 1
    print(f'{count} vectors -> {args.output}')


if __name__ == '__main__':
    main()
