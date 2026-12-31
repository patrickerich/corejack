// SPDX-License-Identifier: Apache-2.0
//
module soc_dut #(
  parameter int unsigned RamWords = 262144
);
  import platform_pkg::*;
  import soc_bus_pkg::*;

`ifdef COREJACK_CORE_CV32E40P
  localparam int unsigned SocCoreType = CoreCv32e40p;
`elsif COREJACK_CORE_CV32E40X
  localparam int unsigned SocCoreType = CoreCv32e40x;
`elsif COREJACK_CORE_CV32E40S
  localparam int unsigned SocCoreType = CoreCv32e40s;
`elsif COREJACK_CORE_CVA6
  localparam int unsigned SocCoreType = CoreCva6;
`elsif COREJACK_CORE_SERV
  localparam int unsigned SocCoreType = CoreServ;
`elsif COREJACK_CORE_PICORV32
  localparam int unsigned SocCoreType = CorePicorv32;
`elsif COREJACK_CORE_CVW
  localparam int unsigned SocCoreType = CoreCvw;
`elsif COREJACK_CORE_VEER_EL2
  localparam int unsigned SocCoreType = CoreVeerEl2;
`else
  localparam int unsigned SocCoreType = CoreIbex;
`endif

`ifdef COREJACK_SIM_XILINX_SRAM
  localparam mem_ss_pkg::mem_impl_e SocMemImpl = mem_ss_pkg::MemImplXilinx;
`else
  localparam mem_ss_pkg::mem_impl_e SocMemImpl = mem_ss_pkg::MemImplModel;
`endif

  logic clk_i;
  logic rst_ni;
  logic sim_print_valid;
  logic [7:0] sim_print_data;
  logic sim_status_valid;
  logic sim_status_pass;
  logic [31:0] sim_status_code;
  logic obi_sim_status_valid;
  logic obi_sim_status_pass;
  logic [31:0] obi_sim_status_code;
  logic axi_sim_status_valid;
  logic axi_sim_status_pass;
  logic [31:0] axi_sim_status_code;
`ifdef DEBUG_TEST_HOOKS
  logic dbg_force_core_req;
  logic dbg_force_sba_req;
  logic dbg_force_debug_req;
  logic dbg_force_ndmreset;
  // Stalls CVA6's two fabric legs; see the gate below.
  logic dbg_cva6_gate;
  logic dbg_cva6_gate_q;
  // Holds CVA6's response readies low while it is isolated; see below.
  logic dbg_cva6_hold_rsp_ready;
  logic dbg_instr_req;
  logic [31:0] dbg_instr_addr;
  logic dbg_data_req;
  logic dbg_data_we;
  logic [3:0] dbg_data_be;
  logic [31:0] dbg_data_addr;
  logic [31:0] dbg_data_wdata;
  logic dbg_sba_req;
  logic dbg_sba_we;
  logic [7:0] dbg_sba_be;
  logic [31:0] dbg_sba_addr;
  logic [63:0] dbg_sba_wdata;
  logic dbg_cva6_debug_mode;
  logic dbg_cva6_set_debug_pc;
  logic dbg_cva6_halt_frontend;
  logic dbg_cva6_frontend_req;
  logic dbg_cva6_frontend_ready;
  logic dbg_cva6_frontend_valid;
  logic dbg_cva6_axi_aw_valid;
  logic dbg_cva6_axi_aw_ready;
  logic dbg_cva6_axi_w_valid;
  logic dbg_cva6_axi_w_ready;
  logic dbg_cva6_axi_ar_valid;
  logic dbg_cva6_axi_ar_ready;
  // Fabric side of the two CVA6 legs: the crossbar's slave port 0 (non-RAM
  // traffic, dbg_cva6_fab_*) and the dedicated RAM bridge (dbg_cva6_ram_*).
  // These sit on the far side of the core-reset isolation stage, so a
  // response the fabric has accepted but nothing retires shows up here as
  // valid held with ready low. Probing the core side (cva6_axi_*) would not
  // see it.
  logic dbg_cva6_fab_r_valid;
  logic dbg_cva6_fab_r_ready;
  logic dbg_cva6_fab_b_valid;
  logic dbg_cva6_fab_b_ready;
  logic dbg_cva6_ram_r_valid;
  logic dbg_cva6_ram_r_ready;
  logic dbg_cva6_ram_b_valid;
  logic dbg_cva6_ram_b_ready;
  // Both sides of soc_axi_reset_bridge: responses toward the core
  // (dbg_cva6_axi_*) and from the fabric (dbg_cva6_bridge_*), and the
  // transactions the fabric side has accepted but not yet answered.
  logic dbg_cva6_axi_b_valid;
  logic dbg_cva6_axi_r_valid;
  logic dbg_cva6_bridge_b_valid;
  logic dbg_cva6_bridge_r_valid;
  logic [7:0] dbg_cva6_outstanding_q;
  logic [63:0] dbg_cva6_frontend_npc;
  logic [63:0] dbg_cva6_frontend_vaddr;
  logic [63:0] dbg_cva6_frontend_data;
  logic [47:0] dbg_cva6_axi_aw_addr;
  logic [47:0] dbg_cva6_axi_ar_addr;
  // JTAG pins, for tests that drive the debug transport. Tests that leave them
  // alone keep the TAP in reset.
  logic dbg_jtag_tck;
  logic dbg_jtag_tms;
  logic dbg_jtag_trst_n;
  logic dbg_jtag_tdi;
  logic dbg_jtag_tdo;

  initial begin
    dbg_jtag_tck    = 1'b0;
    dbg_jtag_tms    = 1'b0;
    dbg_jtag_trst_n = 1'b0;
    dbg_jtag_tdi    = 1'b0;
  end
`endif

  soc_apb_req_t apb_req;
  soc_apb_resp_t apb_rsp;

  assign apb_req = '0;

  // The pads as gpio_smoke needs them: an output reads back its own level, and
  // an undriven pad is pulled low. PWM output 0 is wired to GPIO 2 for
  // timer_smoke, and an enabled GPIO output overrides it.
  localparam int unsigned NumGpio = 20;
  logic [NumGpio-1:0] gpio_out;
  logic [NumGpio-1:0] gpio_oe;
  logic [NumGpio-1:0] gpio_pad;
  logic [3:0]         pwm;
  logic [3:0]         pwm_oe;

  always_comb begin
    gpio_pad = gpio_out & gpio_oe;
    if (!gpio_oe[2]) gpio_pad[2] = pwm[0] && pwm_oe[0];
  end

  // MOSI connected to MISO, as spi_smoke needs it.
  logic spi_data;

  // I2C lines with pull-ups, and the memory that i2c_smoke uses.
  logic i2c_scl;
  logic i2c_sda;
  logic i2c_scl_oe;
  logic i2c_sda_oe;
  logic i2c_target_sda_oe;

  assign i2c_scl = !i2c_scl_oe;
  assign i2c_sda = !i2c_sda_oe && !i2c_target_sda_oe;

  i2c_memory_model i_i2c_memory (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .scl_i(i2c_scl),
    .sda_i(i2c_sda),
    .sda_oe_o(i2c_target_sda_oe)
  );

  soc_top #(
    .CoreType(SocCoreType),
    .RamWords(RamWords),
    .NumGpio(NumGpio),
    .apb_req_t(soc_apb_req_t),
    .apb_rsp_t(soc_apb_resp_t),
    .MemImpl(SocMemImpl),
    .EnablePlatform(1'b1)
  ) i_soc_top (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .apb_req_i(apb_req),
    .apb_rsp_o(apb_rsp),
    .uart_rx_i(1'b1),
    .uart_tx_o(),
    .gpio_i(gpio_pad),
    .gpio_o(gpio_out),
    .gpio_oe_o(gpio_oe),
    .spi_sck_o(),
    .spi_cs_o(),
    .spi_mosi_o(spi_data),
    .spi_miso_i(spi_data),
    .i2c_scl_i(i2c_scl),
    .i2c_scl_oe_o(i2c_scl_oe),
    .i2c_sda_i(i2c_sda),
    .i2c_sda_oe_o(i2c_sda_oe),
    .pwm_o(pwm),
    .pwm_oe_o(pwm_oe),
`ifdef DEBUG_TEST_HOOKS
    .jtag_tck_i(dbg_jtag_tck),
    .jtag_tms_i(dbg_jtag_tms),
    .jtag_trst_ni(dbg_jtag_trst_n),
    .jtag_tdi_i(dbg_jtag_tdi),
    .jtag_tdo_o(dbg_jtag_tdo),
`else
    .jtag_tck_i(1'b0),
    .jtag_tms_i(1'b0),
    .jtag_trst_ni(1'b0),
    .jtag_tdi_i(1'b0),
    .jtag_tdo_o(),
`endif
    .dmactive_o(),
    .debug_req_o(),
    .alert_minor_o(),
    .alert_major_internal_o(),
    .alert_major_bus_o(),
    .core_sleep_o()
  );

  uart_apb_tx_monitor #(
    .apb_req_t(soc_apb_req_t)
  ) i_uart_apb_tx_monitor (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .uart_apb_req_i(i_soc_top.gen_platform.uart_apb_req),
    .tx_valid_o(sim_print_valid),
    .tx_data_o(sim_print_data)
  );

  sim_ctrl_monitor i_sim_ctrl_monitor (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .data_req_i(i_soc_top.gen_platform.data_req),
    .data_we_i(i_soc_top.gen_platform.data_we),
    .data_addr_i(i_soc_top.gen_platform.data_addr),
    .data_wdata_i(i_soc_top.gen_platform.data_wdata),
    .status_valid_o(obi_sim_status_valid),
    .status_pass_o(obi_sim_status_pass),
    .status_code_o(obi_sim_status_code)
  );

  // The sim-ctrl status write targets a magic address outside every decoded
  // window, so with the crossbar it lands on the error slave rather than a
  // target port. Observe it at the initiator side instead: core_axi_req[0]
  // carries CVA6's data writes (the AXI-native case the OBI monitor above
  // cannot see); the aw/w handshake still completes against the xbar error
  // slave, so the write is captured here.
  axi_sim_ctrl_monitor i_axi_sim_ctrl_monitor (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .req_i(i_soc_top.gen_platform.core_axi_req[0]),
    .rsp_i(i_soc_top.gen_platform.core_axi_rsp[0]),
    .status_valid_o(axi_sim_status_valid),
    .status_pass_o(axi_sim_status_pass),
    .status_code_o(axi_sim_status_code)
  );

  assign sim_status_valid = obi_sim_status_valid || axi_sim_status_valid;
  assign sim_status_pass  = axi_sim_status_valid ? axi_sim_status_pass : obi_sim_status_pass;
  assign sim_status_code  = axi_sim_status_valid ? axi_sim_status_code : obi_sim_status_code;

  // Checkers on the core's two buses, where the core adapter meets the OBI
  // buffers. The buses idle on the CVA6 path, whose AXI link is checked below.
  logic core_instr_inject;
  logic core_data_inject;

`ifdef DEBUG_TEST_HOOKS
  // dbg_force_core_req forces requests in below the OBI buffers, and their
  // responses return to the core through the buffers.
  assign core_instr_inject = dbg_force_core_req && i_soc_top.gen_platform.instr_req &&
                             i_soc_top.gen_platform.instr_gnt;
  assign core_data_inject  = dbg_force_core_req && i_soc_top.gen_platform.data_req &&
                             i_soc_top.gen_platform.data_gnt;
`else
  assign core_instr_inject = 1'b0;
  assign core_data_inject  = 1'b0;
`endif

  obi_protocol_checker i_core_instr_checker (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .core_rst_ni(i_soc_top.gen_platform.core_rst_ni),
    .req_i(i_soc_top.gen_platform.core_instr_req),
    .gnt_i(i_soc_top.gen_platform.core_instr_gnt),
    .we_i(1'b0),
    .addr_i(i_soc_top.gen_platform.core_instr_addr),
    .wdata_i('0),
    .be_i('1),
    .rvalid_i(i_soc_top.gen_platform.core_instr_rvalid),
    .inject_i(core_instr_inject)
  );

  obi_protocol_checker i_core_data_checker (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .core_rst_ni(i_soc_top.gen_platform.core_rst_ni),
    .req_i(i_soc_top.gen_platform.core_data_req),
    .gnt_i(i_soc_top.gen_platform.core_data_gnt),
    .we_i(i_soc_top.gen_platform.core_data_we),
    .addr_i(i_soc_top.gen_platform.core_data_addr),
    .wdata_i(i_soc_top.gen_platform.core_data_wdata),
    .be_i(i_soc_top.gen_platform.core_data_be),
    .rvalid_i(i_soc_top.gen_platform.core_data_rvalid),
    .inject_i(core_data_inject)
  );

  // AXI checkers on every crossbar port. The crossbar decodes per initiator and
  // arbitrates per target, so no single stream carries all traffic: each
  // initiator port and each target port has its own checker, and the target
  // ports use the wider master-side AXI types.
  localparam int unsigned CoreAxiPorts   = AxiNumInitiators;
  // Copy of soc_top's FabricAxiPorts; the check below fails if the two differ.
  localparam int unsigned FabricAxiPorts = 5;

  initial begin
    assert (i_soc_top.gen_platform.CoreAxiPorts == CoreAxiPorts)
      else $fatal(1, "soc_dut: CoreAxiPorts does not match soc_top");
    assert (i_soc_top.gen_platform.FabricAxiPorts == FabricAxiPorts)
      else $fatal(1, "soc_dut: FabricAxiPorts does not match soc_top");
  end

  for (genvar i = 0; i < CoreAxiPorts; i++) begin : gen_core_axi_checkers
    soc_axi_protocol_checker i_axi_checker (
      .clk_i(clk_i),
      .rst_ni(rst_ni),
      .req_i(i_soc_top.gen_platform.core_axi_req[i]),
      .rsp_i(i_soc_top.gen_platform.core_axi_rsp[i])
    );
  end

  for (genvar i = 0; i < FabricAxiPorts; i++) begin : gen_target_axi_checkers
    soc_axi_protocol_checker #(
      .req_t(soc_axi_mst_req_t),
      .rsp_t(soc_axi_mst_resp_t),
      .axi_aw_chan_t(soc_axi_mst_aw_chan_t),
      .axi_w_chan_t(soc_axi_mst_w_chan_t),
      .axi_ar_chan_t(soc_axi_mst_ar_chan_t),
      .axi_b_chan_t(soc_axi_mst_b_chan_t),
      .axi_r_chan_t(soc_axi_mst_r_chan_t)
    ) i_axi_checker (
      .clk_i(clk_i),
      .rst_ni(rst_ni),
      .req_i(i_soc_top.gen_platform.target_axi_req[i]),
      .rsp_i(i_soc_top.gen_platform.target_axi_rsp[i])
    );
  end

`ifdef COREJACK_CORE_CVA6
  `define _COREJACK_AXI_CORE_PATH
`elsif COREJACK_CORE_VEER_EL2
  `define _COREJACK_AXI_CORE_PATH
`endif

`ifdef _COREJACK_AXI_CORE_PATH
  // CVA6 and VeeR EL2 share soc_top's AXI core path, named after CVA6.
  // The fabric side of soc_axi_reset_bridge must obey the handshake rule
  // through every core reset; the core side may not (the core legally drops
  // its valids in reset), so it is not checked on rst_ni.
  soc_axi_protocol_checker i_cva6_bridge_axi_checker (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .req_i(i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_req),
    .rsp_i(i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp)
  );

  // The core's RAM leg bypasses the crossbar, so the checkers above do not see it.
  soc_axi_protocol_checker i_cva6_ram_axi_checker (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .req_i(i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[1]),
    .rsp_i(i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[1])
  );
`endif
`undef _COREJACK_AXI_CORE_PATH

  // The memory legs of the iDMA and the accelerator bypass the crossbar as well.
  soc_axi_protocol_checker i_dma_mem_axi_checker (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .req_i(i_soc_top.gen_platform.i_dma_socket.mem_req),
    .rsp_i(i_soc_top.gen_platform.i_dma_socket.mem_rsp)
  );

  soc_axi_protocol_checker i_accel_mem_axi_checker (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .req_i(i_soc_top.gen_platform.i_accel_socket.mem_req),
    .rsp_i(i_soc_top.gen_platform.i_accel_socket.mem_rsp)
  );

`ifdef DEBUG_TEST_HOOKS
  always_comb begin
    if (dbg_force_core_req) begin
      force i_soc_top.gen_platform.instr_req   = dbg_instr_req;
      force i_soc_top.gen_platform.instr_addr  = dbg_instr_addr;
      force i_soc_top.gen_platform.data_req    = dbg_data_req;
      force i_soc_top.gen_platform.data_we     = dbg_data_we;
      force i_soc_top.gen_platform.data_be     = dbg_data_be;
      force i_soc_top.gen_platform.data_addr   = dbg_data_addr;
      force i_soc_top.gen_platform.data_wdata  = dbg_data_wdata;
    end else begin
      release i_soc_top.gen_platform.instr_req;
      release i_soc_top.gen_platform.instr_addr;
      release i_soc_top.gen_platform.data_req;
      release i_soc_top.gen_platform.data_we;
      release i_soc_top.gen_platform.data_be;
      release i_soc_top.gen_platform.data_addr;
      release i_soc_top.gen_platform.data_wdata;
    end

    if (dbg_force_sba_req) begin
      force i_soc_top.gen_platform.sba_req   = dbg_sba_req;
      force i_soc_top.gen_platform.sba_we    = dbg_sba_we;
      force i_soc_top.gen_platform.sba_be    = dbg_sba_be;
      force i_soc_top.gen_platform.sba_addr  = 64'(dbg_sba_addr);
      force i_soc_top.gen_platform.sba_wdata = dbg_sba_wdata;
    end else begin
      release i_soc_top.gen_platform.sba_req;
      release i_soc_top.gen_platform.sba_we;
      release i_soc_top.gen_platform.sba_be;
      release i_soc_top.gen_platform.sba_addr;
      release i_soc_top.gen_platform.sba_wdata;
    end

    if (dbg_force_ndmreset) begin
      force i_soc_top.gen_platform.ndmreset = 1'b1;
    end else begin
      release i_soc_top.gen_platform.ndmreset;
    end

    if (dbg_force_debug_req) begin
      force i_soc_top.debug_req_o = 1'b1;
    end else begin
      release i_soc_top.debug_req_o;
    end
  end

`ifdef COREJACK_CORE_CVA6
  assign dbg_cva6_debug_mode   =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.debug_mode;
  assign dbg_cva6_set_debug_pc =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.set_debug_pc;
  assign dbg_cva6_halt_frontend =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.halt_frontend;
  assign dbg_cva6_frontend_req =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.i_frontend.
      icache_dreq_o.req;
  assign dbg_cva6_frontend_ready =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.i_frontend.
      icache_dreq_i.ready;
  assign dbg_cva6_frontend_valid =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.i_frontend.
      icache_dreq_i.valid;
  assign dbg_cva6_frontend_npc =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.i_frontend.npc_q;
  assign dbg_cva6_frontend_vaddr =
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.i_frontend.
      icache_dreq_o.vaddr;
  assign dbg_cva6_frontend_data = 64'(
      i_soc_top.gen_platform.gen_cva6_core_path.gen_cva6.i_cva6_core.i_cva6.i_frontend.
      icache_dreq_i.data);
  assign dbg_cva6_axi_aw_valid = i_soc_top.gen_platform.cva6_axi_req.aw_valid;
  assign dbg_cva6_axi_aw_ready = i_soc_top.gen_platform.cva6_axi_rsp.aw_ready;
  assign dbg_cva6_axi_w_valid  = i_soc_top.gen_platform.cva6_axi_req.w_valid;
  assign dbg_cva6_axi_w_ready  = i_soc_top.gen_platform.cva6_axi_rsp.w_ready;
  assign dbg_cva6_axi_ar_valid = i_soc_top.gen_platform.cva6_axi_req.ar_valid;
  assign dbg_cva6_axi_ar_ready = i_soc_top.gen_platform.cva6_axi_rsp.ar_ready;
  assign dbg_cva6_axi_aw_addr  = i_soc_top.gen_platform.cva6_axi_req.aw.addr;
  assign dbg_cva6_axi_ar_addr  = i_soc_top.gen_platform.cva6_axi_req.ar.addr;
  assign dbg_cva6_fab_r_valid  = i_soc_top.gen_platform.core_axi_rsp[0].r_valid;
  assign dbg_cva6_fab_r_ready  = i_soc_top.gen_platform.core_axi_req[0].r_ready;
  assign dbg_cva6_fab_b_valid  = i_soc_top.gen_platform.core_axi_rsp[0].b_valid;
  assign dbg_cva6_fab_b_ready  = i_soc_top.gen_platform.core_axi_req[0].b_ready;
  assign dbg_cva6_ram_r_valid  =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[1].r_valid;
  assign dbg_cva6_ram_r_ready  =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[1].r_ready;
  assign dbg_cva6_ram_b_valid  =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[1].b_valid;
  assign dbg_cva6_ram_b_ready  =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[1].b_ready;
  assign dbg_cva6_axi_b_valid  = i_soc_top.gen_platform.cva6_axi_rsp.b_valid;
  assign dbg_cva6_axi_r_valid  = i_soc_top.gen_platform.cva6_axi_rsp.r_valid;
  assign dbg_cva6_bridge_b_valid =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp.b_valid;
  assign dbg_cva6_bridge_r_valid =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp.r_valid;

  // All CVA6 traffic is single-beat, so each accepted AR or AW is answered by
  // exactly one R or B.
  logic dbg_cva6_bridge_ar_fire;
  logic dbg_cva6_bridge_aw_fire;
  logic dbg_cva6_bridge_r_fire;
  logic dbg_cva6_bridge_b_fire;

  assign dbg_cva6_bridge_ar_fire =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_req.ar_valid &&
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp.ar_ready;
  assign dbg_cva6_bridge_aw_fire =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_req.aw_valid &&
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp.aw_ready;
  assign dbg_cva6_bridge_r_fire =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp.r_valid &&
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_req.r_ready;
  assign dbg_cva6_bridge_b_fire =
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_rsp.b_valid &&
      i_soc_top.gen_platform.gen_cva6_core_path.cva6_bridge_req.b_ready;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dbg_cva6_outstanding_q <= '0;
    end else begin
      dbg_cva6_outstanding_q <= dbg_cva6_outstanding_q
                                + 8'(dbg_cva6_bridge_ar_fire) + 8'(dbg_cva6_bridge_aw_fire)
                                - 8'(dbg_cva6_bridge_r_fire) - 8'(dbg_cva6_bridge_b_fire);
    end
  end

  // Gate on CVA6's two fabric legs behind its request router: route 0 to the
  // crossbar, route 1 to the RAM bridge. While engaged, each leg looks like a
  // target that has stopped answering: no request reaches the target and no
  // request ready comes back, no response reaches the router and no response
  // ready reaches the target. Both halves of every handshake are forced, so
  // neither side completes a transfer the other did not see. Requests back up
  // into soc_axi_reset_bridge and responses stay with the targets, which is
  // what an ndmreset landing on a slow target looks like. The gate sits behind
  // axi_isolate rather than in front of it so that every signal axi_isolate
  // reads, its own outputs included, keeps its real value.
  //
  // It engages only at an edge where nothing waits on either leg, so no valid
  // presented before the gate is withdrawn under the protocol checkers.
  logic dbg_cva6_legs_busy;

  always_comb begin
    dbg_cva6_legs_busy = 1'b0;
    for (int unsigned i = 0; i < 2; i++) begin
      dbg_cva6_legs_busy |=
          (i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].aw_valid &&
           !i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].aw_ready) ||
          (i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].w_valid &&
           !i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].w_ready) ||
          (i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].ar_valid &&
           !i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].ar_ready) ||
          (i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].b_valid &&
           !i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].b_ready) ||
          (i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].r_valid &&
           !i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].r_ready);
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dbg_cva6_gate_q <= 1'b0;
    end else begin
      dbg_cva6_gate_q <= dbg_cva6_gate && (dbg_cva6_gate_q || !dbg_cva6_legs_busy);
    end
  end

  for (genvar i = 0; i < 2; i++) begin : gen_cva6_leg_gate
    always_comb begin
      if (dbg_cva6_gate_q) begin
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].aw_valid = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].w_valid  = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].ar_valid = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].b_ready  = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].r_ready  = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].aw_ready = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].w_ready  = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].ar_ready = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].b_valid  = 1'b0;
        force i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].r_valid  = 1'b0;
      end else begin
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].aw_valid;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].w_valid;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].ar_valid;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].b_ready;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_req[i].r_ready;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].aw_ready;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].w_ready;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].ar_ready;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].b_valid;
        release i_soc_top.gen_platform.gen_cva6_core_path.cva6_route_rsp[i].r_valid;
      end
    end
  end

  // The AXI reset rule constrains only VALIDs, so an initiator may hold BREADY
  // and RREADY low in reset, and a restarted one may keep them low for a
  // while. CVA6 drives both high in reset, which leaves soc_axi_reset_bridge's
  // own retiring of responses unobservable; this models an initiator that
  // does not. The core sees no B or R valid while isolated, so it completes
  // no handshake either way.
  always_comb begin
    if (dbg_cva6_hold_rsp_ready && i_soc_top.gen_platform.gen_cva6_core_path.cva6_isolate) begin
      force i_soc_top.gen_platform.cva6_axi_req.b_ready = 1'b0;
      force i_soc_top.gen_platform.cva6_axi_req.r_ready = 1'b0;
    end else begin
      release i_soc_top.gen_platform.cva6_axi_req.b_ready;
      release i_soc_top.gen_platform.cva6_axi_req.r_ready;
    end
  end
`else
  assign dbg_cva6_debug_mode   = 1'b0;
  assign dbg_cva6_set_debug_pc = 1'b0;
  assign dbg_cva6_halt_frontend = 1'b0;
  assign dbg_cva6_frontend_req = 1'b0;
  assign dbg_cva6_frontend_ready = 1'b0;
  assign dbg_cva6_frontend_valid = 1'b0;
  assign dbg_cva6_frontend_npc = '0;
  assign dbg_cva6_frontend_vaddr = '0;
  assign dbg_cva6_frontend_data = '0;
  assign dbg_cva6_axi_aw_valid = 1'b0;
  assign dbg_cva6_axi_aw_ready = 1'b0;
  assign dbg_cva6_axi_w_valid  = 1'b0;
  assign dbg_cva6_axi_w_ready  = 1'b0;
  assign dbg_cva6_axi_ar_valid = 1'b0;
  assign dbg_cva6_axi_ar_ready = 1'b0;
  assign dbg_cva6_axi_aw_addr  = '0;
  assign dbg_cva6_axi_ar_addr  = '0;
  assign dbg_cva6_fab_r_valid  = 1'b0;
  assign dbg_cva6_fab_r_ready  = 1'b0;
  assign dbg_cva6_fab_b_valid  = 1'b0;
  assign dbg_cva6_fab_b_ready  = 1'b0;
  assign dbg_cva6_ram_r_valid  = 1'b0;
  assign dbg_cva6_ram_r_ready  = 1'b0;
  assign dbg_cva6_ram_b_valid  = 1'b0;
  assign dbg_cva6_ram_b_ready  = 1'b0;
  assign dbg_cva6_axi_b_valid  = 1'b0;
  assign dbg_cva6_axi_r_valid  = 1'b0;
  assign dbg_cva6_bridge_b_valid = 1'b0;
  assign dbg_cva6_bridge_r_valid = 1'b0;
  assign dbg_cva6_outstanding_q  = '0;
  assign dbg_cva6_gate_q       = 1'b0;
`endif
`endif
endmodule
