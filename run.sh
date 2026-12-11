#!/bin/sh
set -eu
mkdir -p build
case "${1:-}" in
    replay)
        case_name=${2:-normal}
        case "$case_name" in normal|boundary) ;; *) exit 2 ;; esac
        iverilog -g2005 -s trace_tb -P "trace_tb.FILE=\"samples/$case_name.hex\"" -o build/trace.vvp fixture/trace_rom.v fixture/trace_tb.v
        vvp build/trace.vvp
        test -s build/input.vcd
        ;;
    synth-fixture)
        yosys -Q -p 'read_verilog fixture/trace_rom.v; hierarchy -check -top trace_rom; proc; select -assert-none t:$dlatch t:$adlatch; synth -top trace_rom; check -assert; write_json build/fixture.json' > build/fixture-synth.log
        test -s build/fixture.json
        ;;
    synth)
        shift
        top=${1:?top module required}
        shift
        test "$#" -ge 1
        yosys -Q -p "read_verilog $*; hierarchy -check -top $top; proc; select -assert-none t:\$dlatch t:\$adlatch; synth -top $top; check -assert; write_json build/netlist.json" > build/synth.log
        test -s build/netlist.json
        ;;
    synth-stat)
        yosys -Q -p 'read_verilog rtl/meal_subsidy_ctrl.v; hierarchy -check -top meal_subsidy_ctrl; proc; select -assert-none t:$dlatch t:$adlatch; synth -top meal_subsidy_ctrl; check -assert; tee -o build/synth_stat.txt stat' > build/synth_stat.log
        test -s build/synth_stat.txt
        ;;
    verify)
        iverilog -g2005 -s tb_meal_subsidy_ctrl -o build/tb_directed.vvp rtl/meal_subsidy_ctrl.v tb/tb_meal_subsidy_ctrl.v
        vvp build/tb_directed.vvp
        for t in crossday offline_resend partial mixed; do
            iverilog -g2005 -s trace_check_tb -P "trace_check_tb.FILE=\"samples/$t.hex\"" -o "build/tb_trace_$t.vvp" rtl/meal_subsidy_ctrl.v tb/trace_check_tb.v
            vvp "build/tb_trace_$t.vvp"
        done
        ;;
    *) echo 'Usage: sh run.sh replay normal|boundary; sh run.sh synth-fixture; sh run.sh synth TOP RTL...; sh run.sh synth-stat; sh run.sh verify' >&2; exit 2 ;;
esac
