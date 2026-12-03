RTL := rtl/revelator_mmu.sv rtl/spec_engine.sv rtl/city_hash16.sv rtl/tlb.sv rtl/pwc.sv
SIM := obj_dir/Vrevelator_mmu

$(SIM): $(RTL) tb/tb_main.cpp
	verilator --cc --exe --build -j 8 -O3 --x-assign fast --x-initial fast \
	  -Wall -Wno-fatal -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-DECLFILENAME \
	  -CFLAGS "-O3 -std=c++17" --top-module revelator_mmu $(RTL) tb/tb_main.cpp

sim: $(SIM)

results: $(SIM)
	python3 scripts/run_all.py

clean:
	rm -rf obj_dir

.PHONY: sim results clean
