# 作成したプロジェクトファイル.xprからbitstream及び.xsaを作成

open_project project_1/project_1.xpr

launch_runs synth_1 -jobs 8
wait_on_run synth_1

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1

open_run impl_1

write_hw_platform \
    -fixed \
    -include_bit \
    -force \
    build/hibachi.xsa