// SPDX-License-Identifier: Apache-2.0
//
// VeeR EL2 on the native-AXI core path. VeeR has two AXI4 initiators towards
// the SoC, instruction fetch (read-only) and load/store, both single-beat with
// a 64-bit data bus. They share the one initiator port the platform gives an
// AXI-native core, so VeeR takes the same path as CVA6 from there on:
//
//   - Writes come from the load/store port alone and pass straight through.
//     VeeR raises AW and W together, which soc_axi_reset_bridge relies on.
//   - Read addresses of the two ports are arbitrated round-robin, and the top
//     ID bit records the port so that read data finds its way back.
//
// Not connected yet: VeeR's debug module (its JTAG TAP is held in reset and its
// system-bus port is idle), so the core reports itself unavailable for debug.
// The DMA target port is unused.
module corejack_veer_el2_axi_adapter
  import el2_pkg::el2_param_t;
#(
  parameter logic [31:0] BootAddr = 32'h8000_0080,
  // Target of VeeR's non-maskable interrupt, which it also raises for a bus
  // error on a store or a non-blocking load.
  parameter logic [31:0] NmiAddr  = 32'h8000_0000,
  // VeeR's generated configuration, taken the way every VeeR module takes it.
  `include "el2_param.vh"
) (
  input  logic                       clk_i,
  input  logic                       rst_ni,
  input  logic                       irq_software_i,
  input  logic                       irq_timer_i,
  input  logic                       irq_external_i,
  output soc_bus_pkg::soc_axi_req_t  axi_req_o,
  input  soc_bus_pkg::soc_axi_resp_t axi_rsp_i,
  output logic                       alert_minor_o,
  output logic                       alert_major_internal_o,
  output logic                       alert_major_bus_o,
  output logic                       debug_unavailable_o,
  output logic                       core_sleep_o
);
  // The top ID bit carries the port, so VeeR's own tags get one bit less than
  // the fabric ID.
  localparam int unsigned VeerIdWidth = soc_bus_pkg::AxiIdWidth - 1;
  localparam int unsigned IfuPort     = 0;
  localparam int unsigned LsuPort     = 1;

  typedef logic [VeerIdWidth-1:0] veer_id_t;

  // Write channels, load/store port only.
  veer_id_t    lsu_awid;
  logic [31:0] lsu_awaddr;

  // Read address channels of the two ports, ahead of the arbiter.
  soc_bus_pkg::soc_axi_ar_chan_t [1:0] ar;
  logic                          [1:0] ar_valid;
  logic                          [1:0] ar_ready;
  veer_id_t                      [1:0] arid;
  logic                    [1:0][31:0] araddr;

  // Read data and write responses on their way back.
  logic     [1:0] r_valid;
  logic     [1:0] r_ready;
  logic           r_port;
  veer_id_t       rid;
  veer_id_t       bid;

  assign axi_req_o.aw.id   = {1'b1, lsu_awid};
  assign axi_req_o.aw.addr = {16'h0, lsu_awaddr};
  assign axi_req_o.aw.atop = '0;
  assign axi_req_o.aw.user = '0;
  assign axi_req_o.w.user  = '0;

  for (genvar i = 0; i < 2; i++) begin : gen_ar
    assign ar[i].id   = {1'(i), arid[i]};
    assign ar[i].addr = {16'h0, araddr[i]};
    assign ar[i].user = '0;
  end

  rr_arb_tree #(
    .NumIn     (2),
    .DataType  (soc_bus_pkg::soc_axi_ar_chan_t),
    .AxiVldRdy (1'b1),
    .LockIn    (1'b1)
  ) i_ar_arb (
    .clk_i,
    .rst_ni,
    .flush_i (1'b0),
    .rr_i    ('0),
    .req_i   (ar_valid),
    .gnt_o   (ar_ready),
    .data_i  (ar),
    .req_o   (axi_req_o.ar_valid),
    .gnt_i   (axi_rsp_i.ar_ready),
    .data_o  (axi_req_o.ar),
    .idx_o   ()
  );

  assign r_port  = axi_rsp_i.r.id[VeerIdWidth];
  assign rid     = axi_rsp_i.r.id[VeerIdWidth-1:0];
  assign bid     = axi_rsp_i.b.id[VeerIdWidth-1:0];
  assign r_valid = {axi_rsp_i.r_valid && r_port, axi_rsp_i.r_valid && !r_port};
  // Both VeeR ports hold their read ready high. Taking the two together, not
  // the addressed one, keeps this ready independent of the response.
  assign axi_req_o.r_ready = &r_ready;

  // The closely coupled memories and the instruction cache are configured out
  // (VEER_EL2_CONFIG in the Makefile), so the exported memory ports only need
  // their read data tied off.
  el2_mem_if #(
    .pt (pt)
  ) i_mem_export ();

  assign i_mem_export.iccm_bank_dout             = '0;
  assign i_mem_export.iccm_bank_ecc              = '0;
  assign i_mem_export.dccm_bank_dout             = '0;
  assign i_mem_export.dccm_bank_ecc              = '0;
  assign i_mem_export.wb_packeddout_pre          = '0;
  assign i_mem_export.wb_dout_pre_up             = '0;
  assign i_mem_export.ic_tag_data_raw_packed_pre = '0;
  assign i_mem_export.ic_tag_data_raw_pre        = '0;

  el2_veer_wrapper #(
    .pt (pt)
  ) i_veer (
    .clk                     (clk_i),
    .rst_l                   (rst_ni),
    .dbg_rst_l               (rst_ni),
    .rst_vec                 (BootAddr[31:1]),
    .nmi_int                 (1'b0),
    .nmi_vec                 (NmiAddr[31:1]),
    .jtag_id                 ('0),

    .trace_rv_i_insn_ip      (),
    .trace_rv_i_address_ip   (),
    .trace_rv_i_valid_ip     (),
    .trace_rv_i_exception_ip (),
    .trace_rv_i_ecause_ip    (),
    .trace_rv_i_interrupt_ip (),
    .trace_rv_i_tval_ip      (),

    // Load/store port.
    .lsu_axi_awvalid         (axi_req_o.aw_valid),
    .lsu_axi_awready         (axi_rsp_i.aw_ready),
    .lsu_axi_awid            (lsu_awid),
    .lsu_axi_awaddr          (lsu_awaddr),
    .lsu_axi_awregion        (axi_req_o.aw.region),
    .lsu_axi_awlen           (axi_req_o.aw.len),
    .lsu_axi_awsize          (axi_req_o.aw.size),
    .lsu_axi_awburst         (axi_req_o.aw.burst),
    .lsu_axi_awlock          (axi_req_o.aw.lock),
    .lsu_axi_awcache         (axi_req_o.aw.cache),
    .lsu_axi_awprot          (axi_req_o.aw.prot),
    .lsu_axi_awqos           (axi_req_o.aw.qos),
    .lsu_axi_wvalid          (axi_req_o.w_valid),
    .lsu_axi_wready          (axi_rsp_i.w_ready),
    .lsu_axi_wdata           (axi_req_o.w.data),
    .lsu_axi_wstrb           (axi_req_o.w.strb),
    .lsu_axi_wlast           (axi_req_o.w.last),
    .lsu_axi_bvalid          (axi_rsp_i.b_valid),
    .lsu_axi_bready          (axi_req_o.b_ready),
    .lsu_axi_bresp           (axi_rsp_i.b.resp),
    .lsu_axi_bid             (bid),
    .lsu_axi_arvalid         (ar_valid[LsuPort]),
    .lsu_axi_arready         (ar_ready[LsuPort]),
    .lsu_axi_arid            (arid[LsuPort]),
    .lsu_axi_araddr          (araddr[LsuPort]),
    .lsu_axi_arregion        (ar[LsuPort].region),
    .lsu_axi_arlen           (ar[LsuPort].len),
    .lsu_axi_arsize          (ar[LsuPort].size),
    .lsu_axi_arburst         (ar[LsuPort].burst),
    .lsu_axi_arlock          (ar[LsuPort].lock),
    .lsu_axi_arcache         (ar[LsuPort].cache),
    .lsu_axi_arprot          (ar[LsuPort].prot),
    .lsu_axi_arqos           (ar[LsuPort].qos),
    .lsu_axi_rvalid          (r_valid[LsuPort]),
    .lsu_axi_rready          (r_ready[LsuPort]),
    .lsu_axi_rid             (rid),
    .lsu_axi_rdata           (axi_rsp_i.r.data),
    .lsu_axi_rresp           (axi_rsp_i.r.resp),
    .lsu_axi_rlast           (axi_rsp_i.r.last),

    // Instruction fetch port: only its read channels are used.
    .ifu_axi_awvalid         (),
    .ifu_axi_awready         (1'b0),
    .ifu_axi_awid            (),
    .ifu_axi_awaddr          (),
    .ifu_axi_awregion        (),
    .ifu_axi_awlen           (),
    .ifu_axi_awsize          (),
    .ifu_axi_awburst         (),
    .ifu_axi_awlock          (),
    .ifu_axi_awcache         (),
    .ifu_axi_awprot          (),
    .ifu_axi_awqos           (),
    .ifu_axi_wvalid          (),
    .ifu_axi_wready          (1'b0),
    .ifu_axi_wdata           (),
    .ifu_axi_wstrb           (),
    .ifu_axi_wlast           (),
    .ifu_axi_bvalid          (1'b0),
    .ifu_axi_bready          (),
    .ifu_axi_bresp           ('0),
    .ifu_axi_bid             ('0),
    .ifu_axi_arvalid         (ar_valid[IfuPort]),
    .ifu_axi_arready         (ar_ready[IfuPort]),
    .ifu_axi_arid            (arid[IfuPort]),
    .ifu_axi_araddr          (araddr[IfuPort]),
    .ifu_axi_arregion        (ar[IfuPort].region),
    .ifu_axi_arlen           (ar[IfuPort].len),
    .ifu_axi_arsize          (ar[IfuPort].size),
    .ifu_axi_arburst         (ar[IfuPort].burst),
    .ifu_axi_arlock          (ar[IfuPort].lock),
    .ifu_axi_arcache         (ar[IfuPort].cache),
    .ifu_axi_arprot          (ar[IfuPort].prot),
    .ifu_axi_arqos           (ar[IfuPort].qos),
    .ifu_axi_rvalid          (r_valid[IfuPort]),
    .ifu_axi_rready          (r_ready[IfuPort]),
    .ifu_axi_rid             (rid),
    .ifu_axi_rdata           (axi_rsp_i.r.data),
    .ifu_axi_rresp           (axi_rsp_i.r.resp),
    .ifu_axi_rlast           (axi_rsp_i.r.last),

    // Debug system-bus port: idle, the debug module is not connected yet.
    .sb_axi_awvalid          (),
    .sb_axi_awready          (1'b0),
    .sb_axi_awid             (),
    .sb_axi_awaddr           (),
    .sb_axi_awregion         (),
    .sb_axi_awlen            (),
    .sb_axi_awsize           (),
    .sb_axi_awburst          (),
    .sb_axi_awlock           (),
    .sb_axi_awcache          (),
    .sb_axi_awprot           (),
    .sb_axi_awqos            (),
    .sb_axi_wvalid           (),
    .sb_axi_wready           (1'b0),
    .sb_axi_wdata            (),
    .sb_axi_wstrb            (),
    .sb_axi_wlast            (),
    .sb_axi_bvalid           (1'b0),
    .sb_axi_bready           (),
    .sb_axi_bresp            ('0),
    .sb_axi_bid              ('0),
    .sb_axi_arvalid          (),
    .sb_axi_arready          (1'b0),
    .sb_axi_arid             (),
    .sb_axi_araddr           (),
    .sb_axi_arregion         (),
    .sb_axi_arlen            (),
    .sb_axi_arsize           (),
    .sb_axi_arburst          (),
    .sb_axi_arlock           (),
    .sb_axi_arcache          (),
    .sb_axi_arprot           (),
    .sb_axi_arqos            (),
    .sb_axi_rvalid           (1'b0),
    .sb_axi_rready           (),
    .sb_axi_rid              ('0),
    .sb_axi_rdata            ('0),
    .sb_axi_rresp            ('0),
    .sb_axi_rlast            (1'b0),

    // DMA target port: unused.
    .dma_axi_awvalid         (1'b0),
    .dma_axi_awready         (),
    .dma_axi_awid            ('0),
    .dma_axi_awaddr          ('0),
    .dma_axi_awsize          ('0),
    .dma_axi_awprot          ('0),
    .dma_axi_awlen           ('0),
    .dma_axi_awburst         ('0),
    .dma_axi_wvalid          (1'b0),
    .dma_axi_wready          (),
    .dma_axi_wdata           ('0),
    .dma_axi_wstrb           ('0),
    .dma_axi_wlast           (1'b0),
    .dma_axi_bvalid          (),
    .dma_axi_bready          (1'b0),
    .dma_axi_bresp           (),
    .dma_axi_bid             (),
    .dma_axi_arvalid         (1'b0),
    .dma_axi_arready         (),
    .dma_axi_arid            ('0),
    .dma_axi_araddr          ('0),
    .dma_axi_arsize          ('0),
    .dma_axi_arprot          ('0),
    .dma_axi_arlen           ('0),
    .dma_axi_arburst         ('0),
    .dma_axi_rvalid          (),
    .dma_axi_rready          (1'b0),
    .dma_axi_rid             (),
    .dma_axi_rdata           (),
    .dma_axi_rresp           (),
    .dma_axi_rlast           (),

    // The bus runs at the core clock.
    .lsu_bus_clk_en          (1'b1),
    .ifu_bus_clk_en          (1'b1),
    .dbg_bus_clk_en          (1'b1),
    .dma_bus_clk_en          (1'b1),

    .iccm_ecc_single_error   (),
    .iccm_ecc_double_error   (),
    .dccm_ecc_single_error   (),
    .dccm_ecc_double_error   (),

    .el2_icache_export       (i_mem_export.veer_icache_src),

    // VeeR has no plain external-interrupt input, only its own interrupt
    // controller. The PLIC output is that controller's source 1, which the
    // startup code enables.
    .timer_int               (irq_timer_i),
    .soft_int                (irq_software_i),
    .extintsrc_req           (irq_external_i),

    .dec_tlu_perfcnt0        (),
    .dec_tlu_perfcnt1        (),
    .dec_tlu_perfcnt2        (),
    .dec_tlu_perfcnt3        (),

    // VeeR's own JTAG TAP, held in reset.
    .jtag_tck                (1'b0),
    .jtag_tms                (1'b0),
    .jtag_tdi                (1'b0),
    .jtag_trst_n             (1'b0),
    .jtag_tdo                (),
    .jtag_tdoEn              (),

    .core_id                 ('0),

    .el2_mem_export          (i_mem_export.veer_sram_src),

    // No external halt or run requests; the core runs after reset.
    .mpc_debug_halt_req      (1'b0),
    .mpc_debug_run_req       (1'b0),
    .mpc_reset_run_req       (1'b1),
    .mpc_debug_halt_ack      (),
    .mpc_debug_run_ack       (),
    .debug_brkpt_status      (),
    .i_cpu_halt_req          (1'b0),
    .o_cpu_halt_ack          (),
    .o_cpu_halt_status       (),
    .o_debug_mode_status     (),
    .i_cpu_run_req           (1'b0),
    .o_cpu_run_ack           (),

    .scan_mode               (1'b0),
    .mbist_mode              (1'b0),

    .dmi_core_enable         (1'b1),
    .dmi_uncore_enable       (1'b0),
    .dmi_uncore_en           (),
    .dmi_uncore_wr_en        (),
    .dmi_uncore_addr         (),
    .dmi_uncore_wdata        (),
    .dmi_uncore_rdata        ('0),
    .dmi_active              ()
  );

  assign alert_minor_o          = 1'b0;
  assign alert_major_internal_o = 1'b0;
  assign alert_major_bus_o      = 1'b0;
  assign debug_unavailable_o    = 1'b1;
  assign core_sleep_o           = 1'b0;

`ifndef SYNTHESIS
  initial begin
    if (pt.BUILD_AXI4 != 1) begin
      $fatal(1, "VeeR EL2 must be configured with the AXI4 bus");
    end
    if ((32'(pt.IFU_BUS_TAG) != VeerIdWidth) || (32'(pt.LSU_BUS_TAG) != VeerIdWidth)) begin
      $fatal(1, "VeeR EL2 bus tags do not fit the fabric AXI ID width");
    end
    if (pt.PIC_TOTAL_INT != 1) begin
      $fatal(1, "VeeR EL2 must be configured with one external interrupt source");
    end
    if ((pt.ICCM_ENABLE != 0) || (pt.DCCM_ENABLE != 0) || (pt.ICACHE_ENABLE != 0)) begin
      $fatal(1, "VeeR EL2 memories are tied off; configure ICCM, DCCM and the cache out");
    end
  end
`endif
endmodule
