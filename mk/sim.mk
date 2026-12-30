# SPDX-License-Identifier: Apache-2.0
#
# Simulation: the cocotb/Verilator smoke, software sims, benches, and axi-smoke.
# Included by the root Makefile; see it for the shared settings.

SIM_BENCHMARK = $(filter bench_smoke coremark,$(SW_APP))
# One CoreMark iteration on SERV takes ~49.4M cycles including UART output.
COREMARK_TIMEOUT_CYCLES := 60000000
ifeq ($(SW_APP),coremark)
SIM_TIMEOUT_CYCLES ?= $(COREMARK_TIMEOUT_CYCLES)
else ifeq ($(SW_APP),zephyr)
# sim-run-zephyr: SERV needs ~1.15M cycles, the other cores ~0.55M.
SIM_TIMEOUT_CYCLES ?= 2000000
else
SIM_TIMEOUT_CYCLES ?= $(if $(SIM_BENCHMARK),8000000,1000000)
endif
MEM_BW_TIMEOUT_CYCLES ?= 4000000
# Software built with TARGET=sim programs the UART at SOC_CLK_HZ/32, which
# uart_init rounds to divisor 2: the fastest the vendored UART runs, because its
# baud generator treats divisor 1 as unset and never sends. uart_putc waits for
# each character to go out, so this cuts every printed character from ~2240
# cycles at 115200 baud to ~320. The testbench reads UART output from the APB
# write, so capture does not depend on the baud. The different constant does
# move code, so cycle-timed figures such as mem-bw-bench's can shift. Set
# SIM_UART_BAUD=115200 to simulate at the board's baud.
SIM_UART_BAUD ?= $(if $(SOC_CLK_HZ),$(shell expr $(SOC_CLK_HZ) / 32))
SIM_FUSESOC_WORK_ROOT ?= $(CURDIR)/build/sim/fusesoc/$(CORE)/$(SIM_FUSESOC_TARGET)
# cocotb ends the simulator with exit code 0 whether its tests pass or fail, and
# writes the outcome to the JUnit file named by COCOTB_RESULTS_FILE. cocotb's own
# makefiles then check that file; FuseSoC does not. So each cocotb target below
# deletes its results file, runs, and checks the file with sim_check_results: a
# failing test, or a run that stops before writing the file, fails make.
SIM_RESULTS_DIR ?= $(CURDIR)/build/sim/results
sim_check_results = "$(VENV_PY)" -m cocotb_tools.check_results "$(1)" || \
	{ echo "Error: cocotb tests failed, or the simulation wrote no results: $(1)"; exit 1; }
SIM_WAVES      ?= 0
SIM_WAVE_FORMAT ?= fst
SIM_WAVE_DIR   ?= $(CURDIR)/build/waves
SIM_WAVE_FILE  ?=
# The common_cells ASSERT macros run in simulation by default; SIM_ASSERTS=0
# turns them off (FuseSoC flag asserts_off). Plain SystemVerilog asserts
# always run.
SIM_ASSERTS    ?= 1
# The cocotb targets keep the design's internal signals private, except those in
# tb/sim_public.vlt and tb/sw_sim_public.vlt, because the model builds and runs
# many times faster that way. SIM_INTERNALS=1 makes them accessible, as the
# COREJACK_* debug settings of tb/test_soc_sw.py need.
SIM_INTERNALS  ?= 0
SIM_LAUNCHER   := $(if $(filter 1,$(SIM_INTERNALS)),,$(CURDIR)/bin/verilator_launcher.sh)
# sv-tb: which self-checking SystemVerilog bench to run, and whether it uses
# the Xilinx SRAM slice (1) or the simulation model (0).
TB             ?=
SV_TB_XILINX_SRAM ?= 0
# sim-sweep: which cores and apps it runs, the per-run budget (the slowest default run,
# bench_smoke on SERV, needs ~7.3M cycles), where the per-run logs go, the
# core/app pairs it skips, and how many cores it runs at once. mem_bw_smoke
# reads the mcycle CSR, which SERV and PicoRV32 lack.
SIM_SWEEP_CORES          ?= $(AXI_SMOKE_CORES)
SIM_SWEEP_APPS           ?= $(SW_APPS)
SIM_SWEEP_LOG_DIR        ?= $(CURDIR)/build/sim/sweep
SIM_SWEEP_SKIP           ?= serv/mem_bw_smoke picorv32/mem_bw_smoke
SIM_SWEEP_JOBS           ?= 1
# Never glob the log directory. A skipped core can have logs from an older sweep.
SIM_BENCH_APP ?= bench_smoke
SIM_BENCH_SKIP = $(patsubst %/$(SIM_BENCH_APP),%,$(filter %/$(SIM_BENCH_APP),$(SIM_SWEEP_SKIP)))
SIM_BENCH_CORES = $(filter-out $(SIM_BENCH_SKIP),$(SIM_SWEEP_CORES))
SIM_BENCH_LOG ?= $(SIM_RESULTS_DIR)/$(SIM_FUSESOC_TARGET)-$(CORE)-$(SW_APP)
SIM_BENCH_CSV ?= $(SIM_SWEEP_LOG_DIR)/$(SIM_BENCH_APP).csv

# Edalize builds the verilated model with a plain `make -f Vtop.mk`, i.e. serial.
# Measured: a full axi-smoke took the same 148s per core on 4 CPUs as on 16,
# because nothing was ever parallel. Pass -j through so the model build uses the
# machine it is on -- 4 on a CI runner, all cores locally.
SIM_BUILD_JOBS   ?= $(shell nproc 2>/dev/null || echo 4)
SIM_MAKE_OPTIONS ?= --make_options=-j$(SIM_BUILD_JOBS)

SIM_ASSERT_FUSESOC_FLAGS := $(if $(filter 0,$(SIM_ASSERTS)),--flag asserts_off,)
SIM_INTERNALS_FUSESOC_FLAGS := $(if $(filter 1,$(SIM_INTERNALS)),--flag sim_internals,)

sim-run-sw debug-sim cva6-reset-sim core-reset-sim veer-debug-sim axi-adapter-sim \
uart-loader-sim plic-sim gpio-sim-pins spi-sim-cs i2c-sim timer-sim-count crc-sim mem-ss-bench smoke: \
	export EDALIZE_LAUNCHER := $(SIM_LAUNCHER)

# Queued fetches with FPGA SRAM latency, then the cores without bus-error inputs.
CORE_RESET_SIM_CORES := ibex serv picorv32 cv32e40p cvw

SV_TB_BENCHES := tb_mem_ss tb_axi_to_mem
SV_TB_SLICE   := $(if $(filter 1,$(SV_TB_XILINX_SRAM)),xilinx,model)
SV_TB_PORTS   := $(if $(filter 1,$(SV_TB_SINGLE_PORT)),-single-port,)

SIM_TRACE_FUSESOC_FLAGS :=
ifeq ($(SIM_WAVES),1)
ifeq ($(SIM_WAVE_FORMAT),fst)
SIM_TRACE_FUSESOC_FLAGS := --flag trace_fst
else ifeq ($(SIM_WAVE_FORMAT),vcd)
SIM_TRACE_FUSESOC_FLAGS := --flag trace_vcd
else
$(error Unsupported SIM_WAVE_FORMAT='$(SIM_WAVE_FORMAT)'. Use fst or vcd)
endif
endif

# The software only reaches the model at run time (+MEM_PATH), so sim-run-sw
# keeps each core's work root between runs instead of passing --clean: FuseSoC
# re-copies only changed sources, and Verilator rebuilds only when a source,
# flag, or parameter changed. A rerun skips the ~20 s model build. FuseSoC
# keeps each source's timestamp, so a file changed without a newer timestamp
# (cp -p, an unpacked archive) is not seen; make clean forces a full rebuild.
sim-run-sw: TARGET := sim
sim-run-sw: deps-core sw-build ## build TARGET=sim SW_APP and run cocotb software simulation
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/$(SIM_FUSESOC_TARGET)-$(CORE)-$(SW_APP).$(SIM_WAVE_FORMAT)"; fi; \
	run_options="+MEM_PATH=$(SW_BUILD_DIR)"; \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		run_options="$$run_options --trace --trace-file $$wave_file"; \
	fi; \
	results="$(SIM_RESULTS_DIR)/$(SIM_FUSESOC_TARGET)-$(CORE)-$(SW_APP).xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	set -o pipefail; \
	if [ -n "$(SIM_BENCHMARK)" ]; then rm -f "$(SIM_BENCH_LOG).csv"; fi; \
	if [ "$(SW_APP)" = coremark ]; then \
		COREJACK_EXPECT_UART=$$($(PY) bin/validate_target.py --core "$(CORE)" --board "$(BOARD)" \
			--uart-banner --variant sim --uart-app coremark --alive-only) || exit 1; \
		export COREJACK_EXPECT_UART; \
	fi; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" \
		COREJACK_TIMEOUT_CYCLES='$(SIM_TIMEOUT_CYCLES)' \
		CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --target "$(SIM_FUSESOC_TARGET)" --tool verilator --work-root "$(SIM_FUSESOC_WORK_ROOT)" $(FUSESOC_FLAG_ARGS) $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) $(SIM_INTERNALS_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) --run_options="$$run_options" \
		$(if $(SIM_BENCHMARK),2>&1 | tee "$(SIM_BENCH_LOG).log") && \
	$(call sim_check_results,$$results)
ifneq ($(SIM_BENCHMARK),)
	@$(PY) bin/bench_metrics.py --board "$(BOARD)" --app "$(SW_APP)" --out "$(SIM_BENCH_LOG).csv" \
		--sim "$(CORE)" "$(SIM_BENCH_LOG).log"
endif
## tests use sim_ctrl_pass()/sim_ctrl_fail() or the CoreMark UART report
## set SIM_WAVES=1 SIM_WAVE_FORMAT=fst|vcd to dump optional waveforms
## set SIM_ASSERTS=0 to disable the common_cells IP assertions
## set SIM_INTERNALS=1 for the COREJACK_* debug settings (much slower)

cva6-reset-sim: deps-base deps-cva6 ## run CVA6 AXI reset-isolation regression
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/cva6-reset-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/cva6-reset-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target cva6-reset-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

veer-debug-sim: deps-base deps-veer_el2 ## run VeeR EL2 debug regression through the JTAG pins
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/veer-debug-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/veer-debug-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target veer-debug-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

# One build and one waveform dump per core, so SIM_WAVE_FILE is not used here.
core-reset-sim: deps-base deps-serv deps-picorv32 deps-cv32e40p deps-cvw ## test reset and alerts
	@for core in $(CORE_RESET_SIM_CORES); do \
		echo "core-reset-sim: CORE=$$core"; \
		wave_file="$(SIM_WAVE_DIR)/core-reset-sim-$$core.$(SIM_WAVE_FORMAT)"; \
		extra_args=(--RamWords="$(RAM_WORDS)"); \
		if [ "$(SIM_WAVES)" = "1" ]; then \
			mkdir -p "$$(dirname "$$wave_file")"; \
			echo "Waveform: $$wave_file"; \
			extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
		fi; \
		results="$(SIM_RESULTS_DIR)/core-reset-sim-$$core.xml"; \
		mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
		PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
			COREJACK_CORE="$$core" COREJACK_RAM_BYTES="$(SOC_RAM_BYTES)" \
			COCOTB_RESULTS_FILE="$$results" \
			fusesoc --cores-root . run --clean --target core-reset-sim --tool verilator --flag "core_$$core" $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
		$(call sim_check_results,$$results) || exit 1; \
	done

# Appends the ibex, cv32e40p and cv32e40s filesets (see corejack.core), so it
# needs those cores fetched -- deps-base alone leaves fusesoc unable to find
# them on a clean checkout.
debug-sim: deps-base deps-cv32e40p deps-cv32e40s ## run debug-window and SBA integration regressions
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/debug-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/debug-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target debug-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

axi-adapter-sim: deps-base ## run OBI-to-AXI and AXI-to-memory adapter regressions
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/axi-adapter-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/axi-adapter-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target axi-adapter-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

uart-loader-sim: deps-base ## run side-path UART SRAM loader protocol regression
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/uart-loader-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/uart-loader-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target uart-loader-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

plic-sim: deps-base ## run soc_plic claim/complete and gateway regression
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/plic-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/plic-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target plic-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

# The pin count is a parameter: test a few, a partly used byte, and all 32.
GPIO_SIM_PINS ?= 2 20 32
gpio-sim: deps-base ## run soc_gpio regression for each pin count in GPIO_SIM_PINS
	@for pins in $(GPIO_SIM_PINS); do \
		echo "gpio-sim: $$pins pins"; \
		$(MAKE) --no-print-directory gpio-sim-pins GPIO_PINS="$$pins" || exit 1; \
	done

gpio-sim-pins:
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/gpio-sim-$(GPIO_PINS).$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(--NumGpio="$(GPIO_PINS)"); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/gpio-sim-$(GPIO_PINS).xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target gpio-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

# Chip select counts: one, a count that is not a power of two, and all eight.
SPI_SIM_CS ?= 1 3 8
spi-sim: deps-base ## run soc_spi regression for each chip select count in SPI_SIM_CS
	@for cs in $(SPI_SIM_CS); do \
		echo "spi-sim: $$cs chip selects"; \
		$(MAKE) --no-print-directory spi-sim-cs SPI_CS="$$cs" || exit 1; \
	done

spi-sim-cs:
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/spi-sim-$(SPI_CS).$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(--NumCs="$(SPI_CS)"); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/spi-sim-$(SPI_CS).xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target spi-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

i2c-sim: deps-base ## run soc_i2c regression against a model of the bus and its devices
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/i2c-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/i2c-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target i2c-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

# Timer counts: one, a count that is not a power of two, and all four.
TIMER_SIM_COUNTS ?= 1 3 4
timer-sim: deps-base ## run soc_timer regression for each timer count in TIMER_SIM_COUNTS
	@for count in $(TIMER_SIM_COUNTS); do \
		echo "timer-sim: $$count timers"; \
		$(MAKE) --no-print-directory timer-sim-count TIMER_COUNT="$$count" || exit 1; \
	done

timer-sim-count:
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/timer-sim-$(TIMER_COUNT).$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(--NumTimers="$(TIMER_COUNT)"); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/timer-sim-$(TIMER_COUNT).xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target timer-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

crc-sim: deps-base ## run soc_crc regression against a memory model
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/crc-sim.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/crc-sim.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target crc-sim --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

# System-level memory-bandwidth benchmark: a CPU streaming loop against a
# concurrent iDMA copy, timed with the mcycle CSR so the figures are unaffected
# by the baud-throttled UART. This is the instrument that sizes the fabric's
# outstanding depths - see docs/source/axi4_fabric.rst for the reference numbers.
# Needs a core with the standard counters (ibex, cv32e40*, cva6).
mem-bw-bench: ## measure CPU+iDMA memory bandwidth (mcycle-timed)
	@$(MAKE) sim-run-sw SW_APP=mem_bw_smoke SIM_TIMEOUT_CYCLES="$(MEM_BW_TIMEOUT_CYCLES)"

mem-ss-bench: deps-base ## measure soc_mem_ss words/cycle vs active ports/banks
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/mem-ss-bench.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/mem-ss-bench.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target mem-ss-bench --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

# Self-checking SystemVerilog benches with no cocotb side (tb/tb_mem_ss.sv,
# tb/tb_axi_to_mem.sv). The bench prints PASS/FAIL and exits nonzero on
# failure, so the make exit status is the result.
sv-tb: deps-base ## run a self-checking SV bench: TB=tb_mem_ss|tb_axi_to_mem
	@case " $(SV_TB_BENCHES) " in *" $(TB) "*) ;; \
		*) echo "Error: set TB to one of: $(SV_TB_BENCHES)"; exit 1;; esac
	@PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		fusesoc --cores-root . run --clean --target sv-tb --tool verilator \
		--work-root "$(CURDIR)/build/sim/sv-tb/$(TB)-$(SV_TB_SLICE)$(SV_TB_PORTS)" --flag $(TB) \
		$(if $(filter xilinx,$(SV_TB_SLICE)),--flag memimpl_xilinx,) \
		$(if $(SV_TB_PORTS),--flag mem_ss_single_port,) \
		$(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS)
## set SV_TB_XILINX_SRAM=1 to use the Xilinx SRAM slice
## set SV_TB_SINGLE_PORT=1 to give tb_mem_ss a single port

# The SV benches in axi-smoke. tb_axi_to_mem runs on both slices because
# the bridge's in-flight bound is derived from the slice read latency.
sv-tb-smoke: ## run the SV benches in the axi-smoke set
	@$(MAKE) sv-tb TB=tb_mem_ss
	@$(MAKE) sv-tb TB=tb_mem_ss SV_TB_SINGLE_PORT=1
	@$(MAKE) sv-tb TB=tb_axi_to_mem
	@$(MAKE) sv-tb TB=tb_axi_to_mem SV_TB_XILINX_SRAM=1

axi-addr-map-check: ## check AXI fabric address windows for overlap
	@$(PY) bin/check_axi_addr_map.py

axi-smoke: axi-addr-map-check axi-adapter-sim uart-loader-sim plic-sim gpio-sim spi-sim i2c-sim timer-sim crc-sim mem-ss-bench sv-tb-smoke mem-bw-bench debug-sim cva6-reset-sim core-reset-sim veer-debug-sim ## run AXI fabric regressions and supported-core SW sims
	@for core in $(AXI_SMOKE_CORES); do \
		echo "AXI smoke: sim-run-sw CORE=$$core"; \
		$(MAKE) sim-run-sw CORE="$$core" SW_APP=hello_world SIM_TIMEOUT_CYCLES="$(SIM_TIMEOUT_CYCLES)" || exit 1; \
	done

# Runs sim-run-sw for every app on every core and keeps going past a failure, so
# one sweep shows every broken pair. Each run's output goes to its own log; the
# terminal gets one PASS/FAIL/SKIP line per run. xargs runs SIM_SWEEP_JOBS cores
# at once, each through sim-sweep-core, and they split SIM_BUILD_JOBS between
# them for any model builds. A core's own apps run one at a time, because they
# share its model. The dependencies are fetched once, up front, and the runs
# skip that step (make -o deps-core): runs on several cores would otherwise all
# run bender checkout at the same time. xargs fails only if a sim-sweep-core
# stops early; failed runs are listed in failed.txt.
sim-sweep: ## run SIM_SWEEP_APPS on SIM_SWEEP_CORES, logs in build/sim/sweep
ifneq ($(filter bench_smoke,$(SIM_SWEEP_APPS)),)
	@rm -f "$(SIM_BENCH_CSV)"
endif
ifneq ($(filter coremark,$(SIM_SWEEP_APPS)),)
	@rm -f "$(SIM_SWEEP_LOG_DIR)/coremark.csv"
endif
	@if ! [ "$(SIM_SWEEP_JOBS)" -ge 1 ] 2>/dev/null; then \
		echo "Error: SIM_SWEEP_JOBS='$(SIM_SWEEP_JOBS)' must be a whole number, 1 or more"; \
		exit 1; \
	fi; \
	mkdir -p "$(SIM_SWEEP_LOG_DIR)"; \
	rm -f "$(SIM_SWEEP_LOG_DIR)/failed.txt" "$(SIM_SWEEP_LOG_DIR)/deps.log"; \
	for core in $(SIM_SWEEP_CORES); do \
		$(MAKE) --no-print-directory deps-core CORE="$$core" >> "$(SIM_SWEEP_LOG_DIR)/deps.log" 2>&1 || { \
			echo "sim-sweep: fetching the dependencies for $$core failed (log in $(SIM_SWEEP_LOG_DIR)/deps.log)"; \
			exit 1; \
		}; \
	done; \
	build_jobs=$$(( $(SIM_BUILD_JOBS) / $(SIM_SWEEP_JOBS) )); \
	[ "$$build_jobs" -ge 1 ] || build_jobs=1; \
	printf '%s\n' $(SIM_SWEEP_CORES) | xargs -P "$(SIM_SWEEP_JOBS)" -I{} \
		$(MAKE) --no-print-directory sim-sweep-core CORE={} SIM_BUILD_JOBS="$$build_jobs"; \
	xargs_rc=$$?; \
	if [ -s "$(SIM_SWEEP_LOG_DIR)/failed.txt" ]; then \
		echo "sim-sweep: FAILED: $$(tr '\n' ' ' < "$(SIM_SWEEP_LOG_DIR)/failed.txt")(logs in $(SIM_SWEEP_LOG_DIR))"; \
		exit 1; \
	fi; \
	if [ "$$xargs_rc" -ne 0 ]; then \
		echo "sim-sweep: FAILED: a core stopped before finishing its runs, see the errors above"; \
		exit 1; \
	fi; \
	echo "sim-sweep: all runs passed (logs in $(SIM_SWEEP_LOG_DIR))"
ifneq ($(filter bench_smoke,$(SIM_SWEEP_APPS)),)
	@$(MAKE) --no-print-directory sim-bench-csv SIM_BENCH_APP=bench_smoke
endif
ifneq ($(filter coremark,$(SIM_SWEEP_APPS)),)
	@$(MAKE) --no-print-directory sim-bench-csv SIM_BENCH_APP=coremark SIM_BENCH_CSV="$(SIM_SWEEP_LOG_DIR)/coremark.csv"
endif
## set SIM_SWEEP_JOBS=<n> to run n cores at once

.PHONY: sim-bench-csv
sim-bench-csv: ## collect SIM_BENCH_APP (default bench_smoke) from existing sweep logs
ifneq ($(strip $(SIM_BENCH_CORES)),)
	@$(PY) bin/bench_metrics.py --board "$(BOARD)" --app "$(SIM_BENCH_APP)" --out "$(SIM_BENCH_CSV)" \
		$(foreach c,$(SIM_BENCH_CORES),--sim "$(c)" "$(SIM_SWEEP_LOG_DIR)/$(c)-$(SIM_BENCH_APP).log")
endif

# One core's part of sim-sweep: runs CORE's apps in order, prints a line per
# run, and adds each failed pair to failed.txt.
sim-sweep-core:
	@for app in $(SIM_SWEEP_APPS); do \
		case " $(SIM_SWEEP_SKIP) " in \
			*" $(CORE)/$$app "*) printf 'SKIP %-9s %s\n' "$(CORE)" "$$app"; continue;; \
		esac; \
		log="$(SIM_SWEEP_LOG_DIR)/$(CORE)-$$app.log"; \
		timeout=8000000; \
		if [ "$$app" = coremark ]; then timeout=$(COREMARK_TIMEOUT_CYCLES); fi; \
		start=$$(date +%s); \
		if $(MAKE) --no-print-directory -o deps-core sim-run-sw CORE="$(CORE)" SW_APP="$$app" \
			SIM_TIMEOUT_CYCLES="$(or $(SIM_SWEEP_TIMEOUT_CYCLES),$$timeout)" > "$$log" 2>&1; then \
			result=PASS; \
		else \
			result=FAIL; echo "$(CORE)/$$app" >> "$(SIM_SWEEP_LOG_DIR)/failed.txt"; \
		fi; \
		printf '%s %-9s %-17s %4ss\n' "$$result" "$(CORE)" "$$app" "$$(( $$(date +%s) - start ))"; \
	done

smoke: deps-base ## run FuseSoC cocotb+Verilator smoke target
	@test -x "$(VENV_PY)" || { echo "Error: venv not found. Run: source ./sourceme.sh"; exit 1; }
	@wave_file="$(SIM_WAVE_FILE)"; \
	if [ -z "$$wave_file" ]; then wave_file="$(SIM_WAVE_DIR)/smoke.$(SIM_WAVE_FORMAT)"; fi; \
	extra_args=(); \
	if [ "$(SIM_WAVES)" = "1" ]; then \
		mkdir -p "$$(dirname "$$wave_file")"; \
		echo "Waveform: $$wave_file"; \
		extra_args+=(--run_options="--trace --trace-file $$wave_file"); \
	fi; \
	results="$(SIM_RESULTS_DIR)/smoke.xml"; \
	mkdir -p "$(SIM_RESULTS_DIR)"; rm -f "$$results"; \
	PATH="$(CURDIR)/.venv/bin:$$PATH" VIRTUAL_ENV="$(CURDIR)/.venv" CCACHE_DISABLE=1 \
		COCOTB_RESULTS_FILE="$$results" \
		fusesoc --cores-root . run --clean --target smoke --tool verilator $(SIM_TRACE_FUSESOC_FLAGS) $(SIM_ASSERT_FUSESOC_FLAGS) corejack:corejack:platform $(SIM_MAKE_OPTIONS) "$${extra_args[@]}" && \
	$(call sim_check_results,$$results)

.PHONY: sim-run-sw debug-sim cva6-reset-sim core-reset-sim veer-debug-sim axi-adapter-sim uart-loader-sim plic-sim gpio-sim gpio-sim-pins spi-sim spi-sim-cs i2c-sim timer-sim timer-sim-count crc-sim mem-ss-bench mem-bw-bench sv-tb sv-tb-smoke axi-addr-map-check axi-smoke sim-sweep sim-sweep-core smoke
