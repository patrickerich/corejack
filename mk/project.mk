# SPDX-License-Identifier: Apache-2.0
#
# Descriptor checks, scaffolding, versioning, generated docs inputs, and cleanup.
# Included by the root Makefile; see it for the shared settings.

NEW_BOARD      ?= $(BOARD)
NEW_CORE       ?= $(CORE)
FPGA_PART      ?=
BOARD_DISPLAY_NAME ?=
CORE_DISPLAY_NAME ?=
CORE_XLEN      ?= 32
CORE_MARCH     ?= rv32imc
CORE_MABI      ?= ilp32
ALLOW_PLANNED  ?= 0
FLOW           ?= all

DRAWIO         ?= drawio
DRAWIO_SRC     ?= docs/source/media/corejack_soc.drawio
DRAWIO_SVG_DIR ?= docs/source/media

ifeq ($(ALLOW_PLANNED),1)
VALIDATE_PLANNED_ARG := --allow-planned
else
VALIDATE_PLANNED_ARG :=
endif

check-tools: ## report host tools for FLOW=all|sim|fpga|debug
	@$(PY) bin/check_tools.py --core "$(CORE)" --board "$(BOARD)" --flow "$(FLOW)"

new-board: ## create descriptor/wrapper/XDC/FuseSoC scaffold for BOARD
	@test -n "$(FPGA_PART)" || { echo "Error: FPGA_PART is required, e.g. make new-board BOARD=myboard FPGA_PART=xc..."; exit 1; }
	@display_args=(); \
	if [ -n "$(BOARD_DISPLAY_NAME)" ]; then display_args+=(--display-name "$(BOARD_DISPLAY_NAME)"); fi; \
	$(PY) bin/create_board.py \
		--board "$(NEW_BOARD)" \
		--part "$(FPGA_PART)" \
		"$${display_args[@]}"

new-core: ## create planned descriptor/adapter/FuseSoC scaffold for CORE
	@display_args=(); \
	if [ -n "$(CORE_DISPLAY_NAME)" ]; then display_args+=(--display-name "$(CORE_DISPLAY_NAME)"); fi; \
	$(PY) bin/create_core.py \
		--core "$(NEW_CORE)" \
		--board "$(BOARD)" \
		--xlen "$(CORE_XLEN)" \
		--march "$(CORE_MARCH)" \
		--mabi "$(CORE_MABI)" \
		"$${display_args[@]}"

support-matrix: ## generate docs/source/support_matrix.rst from descriptors
	@$(PY) bin/render_support_matrix.py

support-matrix-check:
	@$(PY) bin/render_support_matrix.py --check

# Registers are described in rdl/. raw-header is a PeakRDL plugin, so call it
# through the module of the venv that has it.
REGISTER_HEADER := sw/common/corejack_regs.h
define REGISTER_PREP
@"$(VENV_PY)" -c 'import peakrdl, peakrdl_rawheader, peakrdl_regblock' 2>/dev/null || { echo "Error: PeakRDL not found. Run: source ./sourceme.sh && pip install -r requirements.txt"; exit 1; }
endef
RENDER_REGISTERS = "$(VENV_PY)" -m peakrdl raw-header rdl/corejack.rdl -I rdl --template rdl/corejack_regs.h.mako -o

# Register RTL, for the blocks CoreJack owns: $(1) is the output directory. The
# address width covers the whole 4 KiB window, so unused offsets return an error.
REGISTER_RTL_DIR := rtl/generated
REGISTER_RTL_BLOCKS := crc gpio i2c spi timer
define RENDER_REGISTER_RTL
@set -e; for block in $(REGISTER_RTL_BLOCKS); do \
	"$(VENV_PY)" -m peakrdl regblock "rdl/platform/$$block.rdl" --module-name "soc_$${block}_regs" \
		--cpuif apb4-flat --default-reset arst_n --addr-width 12 --err-if-bad-addr -o "$(1)"; \
	sed -i -e 's/[[:space:]]*$$//' \
		-e '1i // SPDX-License-Identifier: Apache-2.0\n// Generated from rdl/platform/'"$$block"'.rdl by `make registers` - do not edit by hand.\n//' \
		"$(1)/soc_$${block}_regs_pkg.sv" "$(1)/soc_$${block}_regs.sv"; \
done
endef

registers: ## generate the register RTL and C header from the SystemRDL in rdl/
	$(REGISTER_PREP)
	@$(RENDER_REGISTERS) "$(REGISTER_HEADER)"
	$(call RENDER_REGISTER_RTL,$(REGISTER_RTL_DIR))
	@echo "Wrote $(REGISTER_HEADER) and $(REGISTER_RTL_DIR)/"

registers-check: deps-base ## check the generated register files are current and rdl/ matches the RTL
	$(REGISTER_PREP)
	@mkdir -p build/$(REGISTER_RTL_DIR)
	@$(RENDER_REGISTERS) build/corejack_regs.h
	@diff -u "$(REGISTER_HEADER)" build/corejack_regs.h || { echo "$(REGISTER_HEADER) is stale; run make registers"; exit 1; }
	$(call RENDER_REGISTER_RTL,build/$(REGISTER_RTL_DIR))
	@diff -ru "$(REGISTER_RTL_DIR)" "build/$(REGISTER_RTL_DIR)" || { echo "$(REGISTER_RTL_DIR) is stale; run make registers"; exit 1; }
	@"$(VENV_PY)" bin/check_registers.py

# Only explicit selectors should narrow the scan. Ignore the single-build defaults.
FPGA_METRICS_CSV ?= $(FPGA_BUILD_DIR)/metrics.csv
METRICS_DIR_ORIGINS = $(origin FPGA_REPORT_DIR) $(origin FPGA_WORK_ROOT)
fpga-metrics: ## summarize existing routed Vivado reports and write FPGA_METRICS_CSV
	@$(PY) bin/fpga_metrics.py --out "$(FPGA_METRICS_CSV)" \
		$(if $(filter-out file,$(origin BOARD)),--board "$(BOARD)") \
		$(if $(filter-out file,$(origin CORE)),--core "$(CORE)") \
		$(if $(filter-out file,$(METRICS_DIR_ORIGINS)),--report-dir "$(FPGA_REPORT_DIR)")
## defaults to all supported builds with reports, optionally filter by BOARD and/or CORE

version-check: ## verify all .core files agree on a single VLNV version
	@$(PY) bin/bump_version.py --check

bump-version: ## rewrite every CoreJack VLNV version (set VERSION=X.Y.Z)
	@test -n "$(VERSION)" || { echo "Error: VERSION required, e.g. make bump-version VERSION=0.2.0"; exit 1; }
	@$(PY) bin/bump_version.py --to "$(VERSION)"

drawio-svg: ## export each docs/source/media/corejack_soc.drawio tab to its own SVG
	@command -v $(DRAWIO) >/dev/null 2>&1 || { echo "Error: $(DRAWIO) not found in PATH (install drawio-desktop)"; exit 1; }
	@test -f "$(DRAWIO_SRC)" || { echo "Error: $(DRAWIO_SRC) not found"; exit 1; }
	@mkdir -p "$(DRAWIO_SVG_DIR)"
	@set -e; set -o pipefail; \
	stem=$$(basename "$(DRAWIO_SRC)" .drawio); \
	pages=$$(grep -oE '<diagram [^>]*name="[^"]*"' "$(DRAWIO_SRC)" | sed -E 's/.*name="([^"]*)".*/\1/'); \
	test -n "$$pages" || { echo "Error: no <diagram> pages found in $(DRAWIO_SRC)"; exit 1; }; \
	ozone=; \
	if [ -z "$${DISPLAY:-}$${WAYLAND_DISPLAY:-}" ]; then \
		command -v weston >/dev/null 2>&1 || { echo "Error: no display (DISPLAY and WAYLAND_DISPLAY unset); install weston to export headless"; exit 1; }; \
		sock=corejack-drawio-$$$$; \
		log=$$(mktemp); \
		weston --backend=headless --socket="$$sock" --idle-time=0 --log="$$log" >>"$$log" 2>&1 & weston_pid=$$!; \
		trap 'kill $$weston_pid 2>/dev/null; wait $$weston_pid 2>/dev/null; rm -f "$$log"' EXIT; \
		for _ in $$(seq 50); do [ -S "$${XDG_RUNTIME_DIR:-}/$$sock" ] && break; sleep 0.1; done; \
		[ -S "$${XDG_RUNTIME_DIR:-}/$$sock" ] || { echo "Error: headless weston did not start:"; cat "$$log"; exit 1; }; \
		echo "  WESTON  headless Wayland display $$sock"; \
		export WAYLAND_DISPLAY="$$sock"; \
		ozone=--ozone-platform=wayland; \
	fi; \
	idx=0; \
	printf '%s\n' "$$pages" | while IFS= read -r name; do \
		idx=$$((idx+1)); \
		slug=$$(printf '%s' "$$name" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/_/g; s/^_//; s/_$$//'); \
		out="$(DRAWIO_SVG_DIR)/$${stem}_$${slug}.svg"; \
		echo "  EXPORT  $$out (page $$idx: $$name)"; \
		"$(DRAWIO)" $$ozone -x -f svg \
			-p "$$idx" \
			-b 20 \
			-s 1 \
			--embed-svg-images \
			--embed-svg-fonts true \
			--svg-theme light \
			--svg-links-target auto \
			-o "$$out" \
			"$(DRAWIO_SRC)" 2>&1 | awk '!/vaInitialize|vaapi_wrapper|libva|GDK_IS_SEAT|CreateCommandBuffer/'; \
		$(PY) bin/postprocess_drawio_svg.py "$$out"; \
	done

python-tests: ## run pytest coverage for Python utility scripts
	@test -x "$(VENV_PY)" || { echo "Error: venv not found. Run: source ./sourceme.sh"; exit 1; }
	@"$(VENV_PY)" -m pytest bin/tests

flist: deps-base ## generate Bender flist at build/flist.f
	@mkdir -p build
	@"$(BENDER)" script flist -t all > build/flist.f
	@echo "Generated build/flist.f"

validate-target:
	@$(PY) bin/validate_target.py --core "$(CORE)" --board "$(BOARD)" --quiet $(VALIDATE_PLANNED_ARG)

list-targets: ## list descriptor-backed CORE and BOARD selections
	@$(PY) bin/validate_target.py --list

target-config: ## show descriptor-derived config for CORE/BOARD
	@$(PY) bin/validate_target.py --core "$(CORE)" --board "$(BOARD)" --allow-planned

board-check: ## validate BOARD descriptor, wrapper, constraints, and debug config
	@$(PY) bin/validate_target.py --board "$(BOARD)" --board-check

core-check: ## validate CORE descriptor, adapter, enum, ISA, and board links
	@$(PY) bin/validate_target.py --core "$(CORE)" --core-check

target-check: ## validate BOARD-compatible CORE descriptor matrix
	@$(PY) bin/validate_target.py --board "$(BOARD)" --target-check

plan: ## show the current CoreJack roadmap
	@sed -n '1,240p' docs/source/roadmap.rst

clean: sw-clean ## remove simulation and generated outputs
	@rm -rf build tb/sim_build tb/results.xml deps

distclean: clean ## clean + remove tools and bender dependencies
	@rm -rf "$(TOOLS_DIR)" .bender

.PHONY: check-tools new-board new-core support-matrix support-matrix-check registers registers-check fpga-metrics version-check bump-version drawio-svg python-tests flist validate-target list-targets target-config board-check core-check target-check plan clean distclean
