"""Check predictor training while fetch stays busy, in ASIC and FPGA modes."""
from pathlib import Path
import subprocess,sys,tempfile
root=Path(__file__).resolve().parents[2]
modes=sys.argv[1:] or ['asic','fpga']
for mode in modes:
    if mode not in ('asic','fpga'):raise SystemExit('mode must be asic or fpga')
    with tempfile.TemporaryDirectory(prefix='hibachi-predictor-') as tmp:
        obj=Path(tmp)/'obj'
        cmd=['verilator','--binary','--timing','--assert','-j','2','-Wno-fatal',
             '-D'+mode.upper()+'_COMPILE','-DVERILATOR_COMPILE','-I'+str(root/'src'),
             '--top-module','predictor_training_tb','--Mdir',str(obj),
             str(Path(__file__).with_name('predictor_training_tb.sv')),
             str(root/'src/Predictor.sv'),str(root/'src/ram_1r1w_bram.sv'),
             *map(str,sorted((root/'ASIC/src').glob('sram_*.sv')))]
        r=subprocess.run(cmd,cwd=root,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        if r.returncode:raise SystemExit(r.stdout)
        print(mode+':',flush=True)
        subprocess.run([str(obj/'Vpredictor_training_tb')],cwd=tmp,check=True)
