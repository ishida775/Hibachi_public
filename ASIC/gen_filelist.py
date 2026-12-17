"""リポジトリのルートを基準に soc_top 用の file.f を生成する。"""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def source_order(path):
    # interface を使用するモジュールより先に読み込む。
    if path.name.endswith("_if.sv") or path.name == "TREE_PLRU_FUNC.sv":
        return 0, path
    return (2 if path.name == "Top.sv" else 1), path


def generate_divider_rom():
    """合成用の定数テーブルを Verilator と同じ順序で生成する。"""
    rows = (ROOT / "src/pdtable.hex").read_text().split()
    if len(rows) != 128 or any(len(row) != 32 for row in rows):
        raise ValueError("pdtable.hex must contain 128 rows of 32 hex digits")
    lines = ["// Generated from src/pdtable.hex by make asic_filelist."]
    for index, row in enumerate(rows):
        lines.append(f"  assign pdtable[{index}] = 128'h{int(row, 16):032x};")
    (ROOT / "src/pdtable_rom.svh").write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    generate_divider_rom()
    sources = [
        path.relative_to(ROOT)
        for path in (ROOT / "src").rglob("*")
        if path.suffix in {".sv", ".v"} and path.is_file()
        and not path.name.startswith("vivado_")
        and path.name != "resetn_release_debounce.sv"
    ]
    lines = ["+define+ASIC_COMPILE", "+incdir+src", ""]
    lines.extend(path.as_posix() for path in sorted(sources, key=source_order))
    lines.append("common_modules/AsyncFifo.sv")
    asic_dir = ROOT / "ASIC/src"
    lines.extend(path.relative_to(ROOT).as_posix() for path in sorted(asic_dir.glob("*.sv")) if path.name != "soc_top.sv")
    lines.append("ASIC/src/soc_top.sv")
    (ROOT / "file.f").write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
