#!/usr/bin/env python3
"""RISC-V F/D拡張の演算の参照モデル(有理数による厳密計算 + IEEE 754の丸め).

RISC-Vの仕様に合わせた点:
  - 結果がNaNなら常に正規化されたquiet NaN(canonical NaN)を返す.
  - アンダーフローの判定は「丸め後」に行う(tininess after rounding).
  - 単精度の値は64bitレジスタ中でNaN-boxingされている. boxされていない入力はcanonical NaNとみなす.
  - 浮動小数点→整数変換は範囲外/NaNで飽和し,NVのみを立てる(NXは立てない).
フラグは NV=16, DZ=8, OF=4, UF=2, NX=1.
"""
from fractions import Fraction
from math import isqrt

# 例外フラグのビット.
NV, DZ, OF, UF, NX = 16, 8, 4, 2, 1
# 丸めモード.
RNE, RTZ, RDN, RUP, RMM = 0, 1, 2, 3, 4


class Fmt:
    """浮動小数点形式(指数部のビット数, 仮数部のビット数)."""

    def __init__(self, ebits, mbits):
        # 指数部のビット数.
        self.ebits = ebits
        # 仮数部(隠れビットを除く)のビット数.
        self.mbits = mbits
        # 精度(隠れビットを含む).
        self.p = mbits + 1
        # 指数のバイアス.
        self.bias = (1 << (ebits - 1)) - 1
        # 正規数の最小指数.
        self.emin = 1 - self.bias
        # 最大指数.
        self.emax = self.bias
        # 全体のビット数.
        self.width = 1 + ebits + mbits
        # canonical NaNのビット列.
        self.cnan = ((1 << ebits) - 1) << mbits | (1 << (mbits - 1))


S = Fmt(8, 23)
D = Fmt(11, 52)
# 64bitマスク.
M64 = (1 << 64) - 1


def box(fmt, bits):
    """結果を64bitレジスタの値にする(単精度はNaN-boxing)."""
    if fmt is S:
        return (0xFFFFFFFF << 32) | (bits & 0xFFFFFFFF)
    return bits & M64


def unbox(fmt, reg):
    """64bitレジスタの値から演算に使うビット列を取り出す(単精度でboxされていなければcanonical NaN)."""
    if fmt is S:
        if (reg >> 32) != 0xFFFFFFFF:
            return S.cnan
        return reg & 0xFFFFFFFF
    return reg & M64


class Val:
    """展開した値. kind は 'zero','fin','inf','qnan','snan'."""

    def __init__(self, kind, sign, mag=Fraction(0)):
        # 種類.
        self.kind = kind
        # 符号(1なら負).
        self.sign = sign
        # 絶対値(有限のとき).
        self.mag = mag

    def isnan(self):
        """NaNか."""
        return self.kind in ('qnan', 'snan')


def unpack(fmt, bits):
    """ビット列を展開する."""
    sign = bits >> (fmt.width - 1) & 1
    e = bits >> fmt.mbits & ((1 << fmt.ebits) - 1)
    m = bits & ((1 << fmt.mbits) - 1)
    if e == (1 << fmt.ebits) - 1:
        if m == 0:
            return Val('inf', sign)
        return Val('qnan' if m >> (fmt.mbits - 1) & 1 else 'snan', sign)
    if e == 0:
        if m == 0:
            return Val('zero', sign)
        return Val('fin', sign, Fraction(m, 1 << fmt.mbits) * Fraction(2) ** fmt.emin)
    return Val('fin', sign, Fraction((1 << fmt.mbits) | m, 1 << fmt.mbits) * Fraction(2) ** (e - fmt.bias))


def pack_inf(fmt, sign):
    """無限大のビット列."""
    return sign << (fmt.width - 1) | ((1 << fmt.ebits) - 1) << fmt.mbits


def pack_zero(fmt, sign):
    """ゼロのビット列."""
    return sign << (fmt.width - 1)


def pack_maxfin(fmt, sign):
    """最大の有限値のビット列."""
    return sign << (fmt.width - 1) | ((1 << fmt.ebits) - 2) << fmt.mbits | ((1 << fmt.mbits) - 1)


def floor_log2(x):
    """正の有理数xについて floor(log2(x)) を返す."""
    e = x.numerator.bit_length() - x.denominator.bit_length()
    if Fraction(2) ** e > x:
        e -= 1
    while Fraction(2) ** (e + 1) <= x:
        e += 1
    return e


def round_int(n, rem, sign, rm):
    """整数部nと端数rem(0<=rem<1)を丸めモードで丸めた絶対値を返す."""
    if rem == 0:
        return n
    half = Fraction(1, 2)
    if rm == RNE:
        return n + 1 if rem > half or (rem == half and n & 1) else n
    if rm == RTZ:
        return n
    if rm == RDN:
        return n + 1 if sign else n
    if rm == RUP:
        return n if sign else n + 1
    if rm == RMM:
        return n + 1 if rem >= half else n
    raise ValueError(rm)


def round_pack(fmt, sign, mag, rm):
    """正の有理数magを符号sign付きでfmtへ丸める. (ビット列, フラグ)を返す."""
    assert mag > 0
    e = floor_log2(mag)
    # 指数の範囲が無制限の場合の丸め(アンダーフローの判定用).
    q_unb = e - (fmt.p - 1)
    s_unb = mag / Fraction(2) ** q_unb
    n_unb = round_int(int(s_unb), s_unb - int(s_unb), sign, rm)
    e_unb = e + (1 if n_unb >> fmt.p else 0)
    tiny = e_unb < fmt.emin
    # 実際の丸め(非正規化数の範囲では量子が固定).
    q = max(e, fmt.emin) - (fmt.p - 1)
    s = mag / Fraction(2) ** q
    n0 = int(s)
    rem = s - n0
    n = round_int(n0, rem, sign, rm)
    flags = NX if rem != 0 else 0
    if tiny and rem != 0:
        flags |= UF
    if n == 0:
        return pack_zero(fmt, sign), flags
    er = n.bit_length() - 1 + q
    if er > fmt.emax:
        flags |= OF | NX
        to_inf = rm in (RNE, RMM) or (rm == RUP and not sign) or (rm == RDN and sign)
        return (pack_inf(fmt, sign) if to_inf else pack_maxfin(fmt, sign)), flags
    if n.bit_length() == fmt.p + 1:
        # 繰り上がりで2^pちょうどになった.
        return sign << (fmt.width - 1) | (er + fmt.bias) << fmt.mbits, flags
    if n.bit_length() == fmt.p:
        return sign << (fmt.width - 1) | (er + fmt.bias) << fmt.mbits | (n - (1 << (fmt.p - 1))), flags
    # 非正規化数(q = emin-(p-1)).
    return sign << (fmt.width - 1) | n, flags


def from_exact(fmt, sign, value, rm):
    """符号付きの厳密値(Fraction)を丸める. value==0のときは呼び出し側で符号を決める."""
    if value == 0:
        raise ValueError('zero')
    return round_pack(fmt, 1 if value < 0 else 0, abs(value), rm)


def signed_value(v):
    """有限値の符号付きの値."""
    return -v.mag if v.sign else v.mag


def nan_result(fmt, *vals):
    """NaNを含む演算の結果(canonical NaN, sNaNがあればNV)."""
    f = NV if any(v.kind == 'snan' for v in vals) else 0
    return fmt.cnan, f


def op_fma(fmt, a, b, c, rm, neg_prod=False, neg_c=False, has_c=True):
    """a*b(+c)を1回の丸めで計算する. has_c=Falseなら乗算のみ."""
    vals = (a, b, c) if has_c else (a, b)
    psign = a.sign ^ b.sign ^ (1 if neg_prod else 0)
    csign = c.sign ^ (1 if neg_c else 0) if has_c else 0
    # 積がinf*0ならNV(cがqNaNでも).
    inf_zero = (a.kind == 'inf' and b.kind == 'zero') or (a.kind == 'zero' and b.kind == 'inf')
    if any(v.isnan() for v in vals):
        bits, f = nan_result(fmt, *vals)
        if inf_zero:
            f |= NV
        return bits, f
    if inf_zero:
        return fmt.cnan, NV
    pinf = a.kind == 'inf' or b.kind == 'inf'
    if pinf:
        if has_c and c.kind == 'inf' and csign != psign:
            return fmt.cnan, NV
        return pack_inf(fmt, psign), 0
    if has_c and c.kind == 'inf':
        return pack_inf(fmt, csign), 0
    pzero = a.kind == 'zero' or b.kind == 'zero'
    prod = Fraction(0) if pzero else a.mag * b.mag * (-1 if psign else 1)
    if not has_c:
        if pzero:
            return pack_zero(fmt, psign), 0
        return from_exact(fmt, 0, prod, rm)
    cval = Fraction(0) if c.kind == 'zero' else c.mag * (-1 if csign else 1)
    total = prod + cval
    if total == 0:
        if pzero and c.kind == 'zero':
            zs = psign if psign == csign else (1 if rm == RDN else 0)
        else:
            zs = 1 if rm == RDN else 0
        return pack_zero(fmt, zs), 0
    return from_exact(fmt, 0, total, rm)


def op_div(fmt, a, b, rm):
    """a/b."""
    sign = a.sign ^ b.sign
    if a.isnan() or b.isnan():
        return nan_result(fmt, a, b)
    if (a.kind == 'inf' and b.kind == 'inf') or (a.kind == 'zero' and b.kind == 'zero'):
        return fmt.cnan, NV
    if a.kind == 'inf':
        return pack_inf(fmt, sign), 0
    if b.kind == 'inf':
        return pack_zero(fmt, sign), 0
    if b.kind == 'zero':
        return pack_inf(fmt, sign), DZ
    if a.kind == 'zero':
        return pack_zero(fmt, sign), 0
    return round_pack(fmt, sign, a.mag / b.mag, rm)


def op_sqrt(fmt, a, rm):
    """sqrt(a)."""
    if a.isnan():
        return nan_result(fmt, a)
    if a.kind == 'zero':
        return pack_zero(fmt, a.sign), 0
    if a.sign:
        return fmt.cnan, NV
    if a.kind == 'inf':
        return pack_inf(fmt, 0), 0
    # 十分な桁数で整数平方根を取り,割り切れなければ最下位より下に微小量を足す.
    # 平方根が仮数より十分(80bit程度)長くなるように,入力の指数に合わせて桁数を決める.
    s = 80 - floor_log2(a.mag) // 2
    scaled = a.mag * Fraction(2) ** (2 * s)
    m = scaled.numerator // scaled.denominator
    r = isqrt(m)
    exact = r * r == m and scaled.denominator == 1
    val = Fraction(r) / Fraction(2) ** s
    if not exact:
        val += Fraction(2) ** (-(s + 1))
    return round_pack(fmt, 0, val, rm)


def op_minmax(fmt, a, b, is_max):
    """fmin/fmax(RISC-V: 片方だけNaNならもう片方, -0 < +0)."""
    f = NV if a.kind == 'snan' or b.kind == 'snan' else 0
    if a.isnan() and b.isnan():
        return fmt.cnan, f
    if a.isnan():
        return None, f  # bを返す.
    if b.isnan():
        return 'a', f
    va = Fraction(0) if a.kind == 'zero' else (Fraction(10) ** 400 if a.kind == 'inf' else a.mag)
    vb = Fraction(0) if b.kind == 'zero' else (Fraction(10) ** 400 if b.kind == 'inf' else b.mag)
    va = -va if a.sign else va
    vb = -vb if b.sign else vb
    if va == vb:
        # ±0どうし.
        if is_max:
            return ('a' if a.sign == 0 else None), f
        return ('a' if a.sign == 1 else None), f
    return ('a' if (va > vb) == is_max else None), f


def cmp_value(v):
    """比較用の値."""
    if v.kind == 'zero':
        return Fraction(0)
    if v.kind == 'inf':
        return Fraction(-1 if v.sign else 1) * Fraction(10) ** 400
    return signed_value(v)


def fclass(fmt, v):
    """fclassの結果."""
    if v.kind == 'inf':
        return 1 << 0 if v.sign else 1 << 7
    if v.kind == 'zero':
        return 1 << 3 if v.sign else 1 << 4
    if v.kind == 'snan':
        return 1 << 8
    if v.kind == 'qnan':
        return 1 << 9
    sub = v.mag < Fraction(2) ** fmt.emin
    if v.sign:
        return 1 << 2 if sub else 1 << 1
    return 1 << 5 if sub else 1 << 6


def to_int(v, rm, width, signed):
    """浮動小数点→整数. (64bitに拡張した結果, フラグ)."""
    lo = -(1 << (width - 1)) if signed else 0
    hi = (1 << (width - 1)) - 1 if signed else (1 << width) - 1

    def ext(x):
        """結果を64bitへ(32bitは符号拡張)."""
        x &= (1 << width) - 1
        if width == 32 and x >> 31:
            x |= 0xFFFFFFFF << 32
        return x & M64

    if v.isnan():
        return ext(hi), NV
    if v.kind == 'inf':
        return ext(lo if v.sign else hi), NV
    if v.kind == 'zero':
        return 0, 0
    n0 = int(v.mag)
    n = round_int(n0, v.mag - n0, v.sign, rm)
    val = -n if v.sign else n
    if val < lo or val > hi:
        return ext(lo if v.sign else hi), NV
    return ext(val), (NX if v.mag != n0 else 0)


def from_int(fmt, x, width, signed, rm):
    """整数→浮動小数点."""
    x &= (1 << width) - 1
    if signed and x >> (width - 1):
        x -= 1 << width
    if x == 0:
        return pack_zero(fmt, 0), 0
    return from_exact(fmt, 0, Fraction(x), rm)


# 命令名 -> (形式, 種類)
def run(op, a, b, c, rm):
    """命令opを実行する. a,b,cは64bitレジスタの値(整数入力はaを使う). (64bit結果, フラグ)を返す."""
    # 演算の形式(FCVT/FMVは下で個別に扱う).
    fmt = S if op.endswith('_S') else D
    base = op.rsplit('_', 1)[0]

    def U(x):
        """unboxして展開."""
        return unpack(fmt, unbox(fmt, x))

    if base in ('FADD', 'FSUB'):
        bv = U(b)
        bits, f = op_fma(fmt, U(a), unpack(fmt, one_bits(fmt)), bv, rm, neg_c=(base == 'FSUB'))
        return box(fmt, bits), f
    if base == 'FMUL':
        bits, f = op_fma(fmt, U(a), U(b), None, rm, has_c=False)
        return box(fmt, bits), f
    if base in ('FMADD', 'FMSUB', 'FNMSUB', 'FNMADD'):
        bits, f = op_fma(fmt, U(a), U(b), U(c), rm, neg_prod=base in ('FNMSUB', 'FNMADD'),
                         neg_c=base in ('FMSUB', 'FNMADD'))
        return box(fmt, bits), f
    if base == 'FDIV':
        bits, f = op_div(fmt, U(a), U(b), rm)
        return box(fmt, bits), f
    if base == 'FSQRT':
        bits, f = op_sqrt(fmt, U(a), rm)
        return box(fmt, bits), f
    if base in ('FSGNJ', 'FSGNJN', 'FSGNJX'):
        x, y = unbox(fmt, a), unbox(fmt, b)
        sb = fmt.width - 1
        ys = y >> sb & 1
        s = ys if base == 'FSGNJ' else (ys ^ 1 if base == 'FSGNJN' else (x >> sb & 1) ^ ys)
        return box(fmt, (x & ~(1 << sb)) | s << sb), 0
    if base in ('FMIN', 'FMAX'):
        r, f = op_minmax(fmt, U(a), U(b), base == 'FMAX')
        if r == 'a':
            return box(fmt, unbox(fmt, a)), f
        if r is None:
            return box(fmt, unbox(fmt, b)), f
        return box(fmt, r), f
    if base in ('FEQ', 'FLT', 'FLE'):
        x, y = U(a), U(b)
        if x.isnan() or y.isnan():
            sig = base != 'FEQ' or x.kind == 'snan' or y.kind == 'snan'
            return 0, (NV if sig else 0)
        vx, vy = cmp_value(x), cmp_value(y)
        r = vx == vy if base == 'FEQ' else (vx < vy if base == 'FLT' else vx <= vy)
        return int(r), 0
    if base == 'FCLASS':
        return fclass(fmt, U(a)), 0
    if op == 'FMV_X_W':
        x = a & 0xFFFFFFFF
        return (x | (0xFFFFFFFF << 32)) & M64 if x >> 31 else x, 0
    if op == 'FMV_X_D':
        return a & M64, 0
    if op == 'FMV_W_X':
        return box(S, a & 0xFFFFFFFF), 0
    if op == 'FMV_D_X':
        return a & M64, 0
    if op.startswith('FCVT_') and op.count('_') == 2:
        _, dst, src = op.split('_')
        if dst in ('W', 'WU', 'L', 'LU'):
            fs = S if src == 'S' else D
            v = unpack(fs, unbox(fs, a))
            return to_int(v, rm, 32 if dst in ('W', 'WU') else 64, dst in ('W', 'L'))
        fd = S if dst == 'S' else D
        if src in ('W', 'WU', 'L', 'LU'):
            bits, f = from_int(fd, a, 32 if src in ('W', 'WU') else 64, src in ('W', 'L'), rm)
            return box(fd, bits), f
        # S<->D
        fs = S if src == 'S' else D
        v = unpack(fs, unbox(fs, a))
        if v.isnan():
            return box(fd, fd.cnan), (NV if v.kind == 'snan' else 0)
        if v.kind == 'inf':
            return box(fd, pack_inf(fd, v.sign)), 0
        if v.kind == 'zero':
            return box(fd, pack_zero(fd, v.sign)), 0
        bits, f = round_pack(fd, v.sign, v.mag, rm)
        return box(fd, bits), f
    raise ValueError(op)


def one_bits(fmt):
    """1.0のビット列."""
    return fmt.bias << fmt.mbits
