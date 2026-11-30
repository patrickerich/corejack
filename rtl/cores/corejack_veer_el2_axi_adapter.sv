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
// Debug goes through VeeR's own debug module, not riscv-dbg's: VeeR has no
// debug ROM entry to jump to. The platform's JTAG front end stays, and its DMI
// requests are turned into VeeR's register accesses here. The debug module's
// own bus port (dbg_axi) takes the place of riscv-dbg's system-bus access. It
// resets the core by itself on ndmreset, which core_rst_no reports.
//
// This instantiates el2_veer, not el2_veer_wrapper: the wrapper puts VeeR's
// own JTAG TAP in front of the debug module and leaves no way around it. What
// the wrapper adds besides is the closely coupled memories and the cache, all
// configured out here. The DMA target port is unused.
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
  // Reset of the debug module. It must stay released across a core-only
  // reset, so this is the platform reset, not the core's.
  input  logic                       dbg_rst_ni,
  input  logic                       irq_software_i,
  input  logic                       irq_timer_i,
  input  logic                       irq_external_i,
  output soc_bus_pkg::soc_axi_req_t  axi_req_o,
  input  soc_bus_pkg::soc_axi_resp_t axi_rsp_i,
  // Bus port of the debug module. It does not pass through the core's reset
  // isolation, so it works while the core is in reset.
  output soc_bus_pkg::soc_axi_req_t  dbg_axi_req_o,
  input  soc_bus_pkg::soc_axi_resp_t dbg_axi_rsp_i,
  // Debug module interface, from dmi_jtag.
  input  logic                       dmi_rst_ni,
  input  dm::dmi_req_t               dmi_req_i,
  input  logic                       dmi_req_valid_i,
  output logic                       dmi_req_ready_o,
  output dm::dmi_resp_t              dmi_resp_o,
  output logic                       dmi_resp_valid_o,
  input  logic                       dmi_resp_ready_i,
  // The reset the core actually sees: rst_ni, or ndmreset from the debug
  // module. Like rst_ni it falls asynchronously.
  output logic                       core_rst_no,
  output logic                       alert_minor_o,
  output logic                       alert_major_internal_o,
  output logic                       alert_major_bus_o,
  output logic                       core_sleep_o
);
  // The top ID bit carries the port, so VeeR's own tags get one bit less than
  // the fabric ID.
  localparam int unsigned VeerIdWidth = soc_bus_pkg::AxiIdWidth - 1;
  localparam int unsigned IfuPort     = 0;
  localparam int unsigned LsuPort     = 1;

  typedef logic [VeerIdWidth-1:0]   veer_id_t;
  typedef logic [pt.SB_BUS_TAG-1:0] sb_id_t;

  logic core_rst_n;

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

  // Debug module bus port.
  sb_id_t      sb_awid;
  sb_id_t      sb_arid;
  sb_id_t      sb_bid;
  sb_id_t      sb_rid;
  logic [31:0] sb_awaddr;
  logic [31:0] sb_araddr;

  // Debug module register access.
  logic           dmi_reg_en;
  logic           dmi_reg_wr_en;
  logic [31:0]    dmi_reg_rdata;
  logic           dmi_resp_valid_q;
  // Positions in dmcontrol.
  localparam int unsigned AckhaveresetBit = 28;
  localparam int unsigned DmactiveBit     = 0;
  logic           dmcontrol_wr;
  logic           dm_active_q;
  logic           have_reset_q;
  logic           dmstatus_inactive_q;
  dm::dmstatus_t  dmstatus_inactive;
  logic           debug_mode;

  assign core_rst_no = core_rst_n;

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
    // Reset with the core, whichever way the core is reset: a request the
    // arbiter has locked onto goes away with it.
    .rst_ni  (core_rst_n),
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

  assign dbg_axi_req_o.aw.id   = soc_bus_pkg::AxiIdWidth'(sb_awid);
  assign dbg_axi_req_o.aw.addr = {16'h0, sb_awaddr};
  assign dbg_axi_req_o.aw.atop = '0;
  assign dbg_axi_req_o.aw.user = '0;
  assign dbg_axi_req_o.w.user  = '0;
  assign dbg_axi_req_o.ar.id   = soc_bus_pkg::AxiIdWidth'(sb_arid);
  assign dbg_axi_req_o.ar.addr = {16'h0, sb_araddr};
  assign dbg_axi_req_o.ar.user = '0;
  assign sb_bid                = dbg_axi_rsp_i.b.id[pt.SB_BUS_TAG-1:0];
  assign sb_rid                = dbg_axi_rsp_i.r.id[pt.SB_BUS_TAG-1:0];

  // VeeR's debug module takes a register access as a one-cycle strobe and has
  // the read data registered by the next cycle. Every request is therefore
  // accepted at once and answered one cycle later, and no access can fail.
  assign dmi_req_ready_o  = !dmi_resp_valid_q;
  assign dmi_reg_en       = dmi_req_valid_i && dmi_req_ready_o;
  assign dmi_reg_wr_en    = dmi_req_i.op == dm::DTM_WRITE;
  assign dmi_resp_valid_o = dmi_resp_valid_q;
  assign dmi_resp_o.resp  = dm::DTM_SUCCESS;
  assign dmi_resp_o.data  = dmstatus_inactive_q ? dmstatus_inactive : dmi_reg_rdata;

  always_ff @(posedge clk_i or negedge dbg_rst_ni) begin
    if (!dbg_rst_ni) begin
      dmi_resp_valid_q <= 1'b0;
    end else if (!dmi_rst_ni) begin
      // A DMI reset from the JTAG side drops a response nobody will collect.
      dmi_resp_valid_q <= 1'b0;
    end else if (dmi_reg_en) begin
      dmi_resp_valid_q <= 1'b1;
    end else if (dmi_resp_ready_i) begin
      dmi_resp_valid_q <= 1'b0;
    end
  end

  // While its dmactive bit is clear, VeeR's debug module answers every read
  // with zero, dmstatus included. A debugger that finds the module
  // deactivated under it - a board reset does that - reads dmstatus to see
  // what it is talking to, gets no version and gives up; riscv-dbg's module
  // keeps answering dmstatus in that state. So in that state dmstatus is
  // answered here, from what the core reports. dm_active_q follows VeeR's
  // dmactive bit: same reset, same write.
  assign dmcontrol_wr = dmi_reg_en && dmi_reg_wr_en &&
                        ({1'b0, dmi_req_i.addr} == dm::DMControl);

  always_ff @(posedge clk_i or negedge dbg_rst_ni) begin
    if (!dbg_rst_ni) begin
      dm_active_q         <= 1'b0;
      dmstatus_inactive_q <= 1'b0;
    end else if (dmi_reg_en) begin
      if (dmcontrol_wr) begin
        dm_active_q <= dmi_req_i.data[DmactiveBit];
      end
      dmstatus_inactive_q <= !dm_active_q && !dmi_reg_wr_en &&
                             ({1'b0, dmi_req_i.addr} == dm::DMStatus);
    end
  end

  // have_reset_q follows VeeR's havereset bit in the same way: any reset of the
  // core sets it, and an acknowledge clears it only while the module is active.
  // It is how a debugger learns that the module it had activated was reset.
  always_ff @(posedge clk_i or negedge core_rst_n) begin
    if (!core_rst_n) begin
      have_reset_q <= 1'b1;
    end else if (dmcontrol_wr && dmi_req_i.data[AckhaveresetBit] && dm_active_q) begin
      have_reset_q <= 1'b0;
    end
  end

  always_comb begin
    dmstatus_inactive               = '0;
    dmstatus_inactive.version       = dm::DbgVersion013;
    dmstatus_inactive.authenticated = 1'b1;
    dmstatus_inactive.allhavereset  = have_reset_q;
    dmstatus_inactive.anyhavereset  = have_reset_q;
    dmstatus_inactive.allunavail    = !core_rst_n;
    dmstatus_inactive.anyunavail    = !core_rst_n;
    dmstatus_inactive.allhalted     = core_rst_n && debug_mode;
    dmstatus_inactive.anyhalted     = core_rst_n && debug_mode;
    dmstatus_inactive.allrunning    = core_rst_n && !debug_mode;
    dmstatus_inactive.anyrunning    = core_rst_n && !debug_mode;
  end

  el2_veer #(
    .pt (pt)
  ) i_veer (
    .clk                      (clk_i),
    .rst_l                    (rst_ni),
    .dbg_rst_l                (dbg_rst_ni),
    .rst_vec                  (BootAddr[31:1]),
    .nmi_int                  (1'b0),
    .nmi_vec                  (NmiAddr[31:1]),
    .core_rst_l               (core_rst_n),
    .active_l2clk             (),
    .free_l2clk               (),

    .trace_rv_i_insn_ip       (),
    .trace_rv_i_address_ip    (),
    .trace_rv_i_valid_ip      (),
    .trace_rv_i_exception_ip  (),
    .trace_rv_i_ecause_ip     (),
    .trace_rv_i_interrupt_ip  (),
    .trace_rv_i_tval_ip       (),
    .dccm_clk_override        (),
    .icm_clk_override         (),
    .dec_tlu_core_ecc_disable (),

    // No external halt or run requests; the core runs after reset.
    .i_cpu_halt_req           (1'b0),
    .i_cpu_run_req            (1'b0),
    .o_cpu_halt_ack           (),
    .o_cpu_halt_status        (),
    .o_cpu_run_ack            (),
    .o_debug_mode_status      (debug_mode),
    .core_id                  ('0),
    .mpc_debug_halt_req       (1'b0),
    .mpc_debug_run_req        (1'b0),
    .mpc_reset_run_req        (1'b1),
    .mpc_debug_halt_ack       (),
    .mpc_debug_run_ack        (),
    .debug_brkpt_status       (),

    .dec_tlu_perfcnt0         (),
    .dec_tlu_perfcnt1         (),
    .dec_tlu_perfcnt2         (),
    .dec_tlu_perfcnt3         (),

    // Closely coupled memories and instruction cache: configured out
    // (VEER_EL2_CONFIG in the Makefile), so their read data is tied off.
    .dccm_wren                (),
    .dccm_rden                (),
    .dccm_wr_addr_lo          (),
    .dccm_wr_addr_hi          (),
    .dccm_rd_addr_lo          (),
    .dccm_rd_addr_hi          (),
    .dccm_wr_data_lo          (),
    .dccm_wr_data_hi          (),
    .dccm_rd_data_lo          ('0),
    .dccm_rd_data_hi          ('0),
    .iccm_rw_addr             (),
    .iccm_wren                (),
    .iccm_rden                (),
    .iccm_wr_size             (),
    .iccm_wr_data             (),
    .iccm_buf_correct_ecc     (),
    .iccm_correction_state    (),
    .iccm_rd_data             ('0),
    .iccm_rd_data_ecc         ('0),
    .ic_rw_addr               (),
    .ic_tag_valid             (),
    .ic_wr_en                 (),
    .ic_rd_en                 (),
    .ic_wr_data               (),
    .ic_rd_data               ('0),
    .ic_debug_rd_data         ('0),
    .ictag_debug_rd_data      ('0),
    .ic_debug_wr_data         (),
    .ic_eccerr                ('0),
    .ic_parerr                ('0),
    .ic_premux_data           (),
    .ic_sel_premux_data       (),
    .ic_debug_addr            (),
    .ic_debug_rd_en           (),
    .ic_debug_wr_en           (),
    .ic_debug_tag_array       (),
    .ic_debug_way             (),
    .ic_rd_hit                ('0),
    .ic_tag_perr              (1'b0),

    // Load/store port.
    .lsu_axi_awvalid          (axi_req_o.aw_valid),
    .lsu_axi_awready          (axi_rsp_i.aw_ready),
    .lsu_axi_awid             (lsu_awid),
    .lsu_axi_awaddr           (lsu_awaddr),
    .lsu_axi_awregion         (axi_req_o.aw.region),
    .lsu_axi_awlen            (axi_req_o.aw.len),
    .lsu_axi_awsize           (axi_req_o.aw.size),
    .lsu_axi_awburst          (axi_req_o.aw.burst),
    .lsu_axi_awlock           (axi_req_o.aw.lock),
    .lsu_axi_awcache          (axi_req_o.aw.cache),
    .lsu_axi_awprot           (axi_req_o.aw.prot),
    .lsu_axi_awqos            (axi_req_o.aw.qos),
    .lsu_axi_wvalid           (axi_req_o.w_valid),
    .lsu_axi_wready           (axi_rsp_i.w_ready),
    .lsu_axi_wdata            (axi_req_o.w.data),
    .lsu_axi_wstrb            (axi_req_o.w.strb),
    .lsu_axi_wlast            (axi_req_o.w.last),
    .lsu_axi_bvalid           (axi_rsp_i.b_valid),
    .lsu_axi_bready           (axi_req_o.b_ready),
    .lsu_axi_bresp            (axi_rsp_i.b.resp),
    .lsu_axi_bid              (bid),
    .lsu_axi_arvalid          (ar_valid[LsuPort]),
    .lsu_axi_arready          (ar_ready[LsuPort]),
    .lsu_axi_arid             (arid[LsuPort]),
    .lsu_axi_araddr           (araddr[LsuPort]),
    .lsu_axi_arregion         (ar[LsuPort].region),
    .lsu_axi_arlen            (ar[LsuPort].len),
    .lsu_axi_arsize           (ar[LsuPort].size),
    .lsu_axi_arburst          (ar[LsuPort].burst),
    .lsu_axi_arlock           (ar[LsuPort].lock),
    .lsu_axi_arcache          (ar[LsuPort].cache),
    .lsu_axi_arprot           (ar[LsuPort].prot),
    .lsu_axi_arqos            (ar[LsuPort].qos),
    .lsu_axi_rvalid           (r_valid[LsuPort]),
    .lsu_axi_rready           (r_ready[LsuPort]),
    .lsu_axi_rid              (rid),
    .lsu_axi_rdata            (axi_rsp_i.r.data),
    .lsu_axi_rresp            (axi_rsp_i.r.resp),
    .lsu_axi_rlast            (axi_rsp_i.r.last),

    // Instruction fetch port: only its read channels are used.
    .ifu_axi_awvalid          (),
    .ifu_axi_awready          (1'b0),
    .ifu_axi_awid             (),
    .ifu_axi_awaddr           (),
    .ifu_axi_awregion         (),
    .ifu_axi_awlen            (),
    .ifu_axi_awsize           (),
    .ifu_axi_awburst          (),
    .ifu_axi_awlock           (),
    .ifu_axi_awcache          (),
    .ifu_axi_awprot           (),
    .ifu_axi_awqos            (),
    .ifu_axi_wvalid           (),
    .ifu_axi_wready           (1'b0),
    .ifu_axi_wdata            (),
    .ifu_axi_wstrb            (),
    .ifu_axi_wlast            (),
    .ifu_axi_bvalid           (1'b0),
    .ifu_axi_bready           (),
    .ifu_axi_bresp            ('0),
    .ifu_axi_bid              ('0),
    .ifu_axi_arvalid          (ar_valid[IfuPort]),
    .ifu_axi_arready          (ar_ready[IfuPort]),
    .ifu_axi_arid             (arid[IfuPort]),
    .ifu_axi_araddr           (araddr[IfuPort]),
    .ifu_axi_arregion         (ar[IfuPort].region),
    .ifu_axi_arlen            (ar[IfuPort].len),
    .ifu_axi_arsize           (ar[IfuPort].size),
    .ifu_axi_arburst          (ar[IfuPort].burst),
    .ifu_axi_arlock           (ar[IfuPort].lock),
    .ifu_axi_arcache          (ar[IfuPort].cache),
    .ifu_axi_arprot           (ar[IfuPort].prot),
    .ifu_axi_arqos            (ar[IfuPort].qos),
    .ifu_axi_rvalid           (r_valid[IfuPort]),
    .ifu_axi_rready           (r_ready[IfuPort]),
    .ifu_axi_rid              (rid),
    .ifu_axi_rdata            (axi_rsp_i.r.data),
    .ifu_axi_rresp            (axi_rsp_i.r.resp),
    .ifu_axi_rlast            (axi_rsp_i.r.last),

    // Debug system-bus port.
    .sb_axi_awvalid           (dbg_axi_req_o.aw_valid),
    .sb_axi_awready           (dbg_axi_rsp_i.aw_ready),
    .sb_axi_awid              (sb_awid),
    .sb_axi_awaddr            (sb_awaddr),
    .sb_axi_awregion          (dbg_axi_req_o.aw.region),
    .sb_axi_awlen             (dbg_axi_req_o.aw.len),
    .sb_axi_awsize            (dbg_axi_req_o.aw.size),
    .sb_axi_awburst           (dbg_axi_req_o.aw.burst),
    .sb_axi_awlock            (dbg_axi_req_o.aw.lock),
    .sb_axi_awcache           (dbg_axi_req_o.aw.cache),
    .sb_axi_awprot            (dbg_axi_req_o.aw.prot),
    .sb_axi_awqos             (dbg_axi_req_o.aw.qos),
    .sb_axi_wvalid            (dbg_axi_req_o.w_valid),
    .sb_axi_wready            (dbg_axi_rsp_i.w_ready),
    .sb_axi_wdata             (dbg_axi_req_o.w.data),
    .sb_axi_wstrb             (dbg_axi_req_o.w.strb),
    .sb_axi_wlast             (dbg_axi_req_o.w.last),
    .sb_axi_bvalid            (dbg_axi_rsp_i.b_valid),
    .sb_axi_bready            (dbg_axi_req_o.b_ready),
    .sb_axi_bresp             (dbg_axi_rsp_i.b.resp),
    .sb_axi_bid               (sb_bid),
    .sb_axi_arvalid           (dbg_axi_req_o.ar_valid),
    .sb_axi_arready           (dbg_axi_rsp_i.ar_ready),
    .sb_axi_arid              (sb_arid),
    .sb_axi_araddr            (sb_araddr),
    .sb_axi_arregion          (dbg_axi_req_o.ar.region),
    .sb_axi_arlen             (dbg_axi_req_o.ar.len),
    .sb_axi_arsize            (dbg_axi_req_o.ar.size),
    .sb_axi_arburst           (dbg_axi_req_o.ar.burst),
    .sb_axi_arlock            (dbg_axi_req_o.ar.lock),
    .sb_axi_arcache           (dbg_axi_req_o.ar.cache),
    .sb_axi_arprot            (dbg_axi_req_o.ar.prot),
    .sb_axi_arqos             (dbg_axi_req_o.ar.qos),
    .sb_axi_rvalid            (dbg_axi_rsp_i.r_valid),
    .sb_axi_rready            (dbg_axi_req_o.r_ready),
    .sb_axi_rid               (sb_rid),
    .sb_axi_rdata             (dbg_axi_rsp_i.r.data),
    .sb_axi_rresp             (dbg_axi_rsp_i.r.resp),
    .sb_axi_rlast             (dbg_axi_rsp_i.r.last),

    // DMA target port: unused.
    .dma_axi_awvalid          (1'b0),
    .dma_axi_awready          (),
    .dma_axi_awid             ('0),
    .dma_axi_awaddr           ('0),
    .dma_axi_awsize           ('0),
    .dma_axi_awprot           ('0),
    .dma_axi_awlen            ('0),
    .dma_axi_awburst          ('0),
    .dma_axi_wvalid           (1'b0),
    .dma_axi_wready           (),
    .dma_axi_wdata            ('0),
    .dma_axi_wstrb            ('0),
    .dma_axi_wlast            (1'b0),
    .dma_axi_bvalid           (),
    .dma_axi_bready           (1'b0),
    .dma_axi_bresp            (),
    .dma_axi_bid              (),
    .dma_axi_arvalid          (1'b0),
    .dma_axi_arready          (),
    .dma_axi_arid             ('0),
    .dma_axi_araddr           ('0),
    .dma_axi_arsize           ('0),
    .dma_axi_arprot           ('0),
    .dma_axi_arlen            ('0),
    .dma_axi_arburst          ('0),
    .dma_axi_rvalid           (),
    .dma_axi_rready           (1'b0),
    .dma_axi_rid              (),
    .dma_axi_rdata            (),
    .dma_axi_rresp            (),
    .dma_axi_rlast            (),

    // AHB-Lite ports: unused, VeeR is configured for AXI4.
    .haddr                    (),
    .hburst                   (),
    .hmastlock                (),
    .hprot                    (),
    .hsize                    (),
    .htrans                   (),
    .hwrite                   (),
    .hrdata                   ('0),
    .hready                   (1'b0),
    .hresp                    (1'b0),
    .lsu_haddr                (),
    .lsu_hburst               (),
    .lsu_hmastlock            (),
    .lsu_hprot                (),
    .lsu_hsize                (),
    .lsu_htrans               (),
    .lsu_hwrite               (),
    .lsu_hwdata               (),
    .lsu_hrdata               ('0),
    .lsu_hready               (1'b0),
    .lsu_hresp                (1'b0),
    .sb_haddr                 (),
    .sb_hburst                (),
    .sb_hmastlock             (),
    .sb_hprot                 (),
    .sb_hsize                 (),
    .sb_htrans                (),
    .sb_hwrite                (),
    .sb_hwdata                (),
    .sb_hrdata                ('0),
    .sb_hready                (1'b0),
    .sb_hresp                 (1'b0),
    .dma_hsel                 (1'b0),
    .dma_haddr                ('0),
    .dma_hburst               ('0),
    .dma_hmastlock            (1'b0),
    .dma_hprot                ('0),
    .dma_hsize                ('0),
    .dma_htrans               ('0),
    .dma_hwrite               (1'b0),
    .dma_hwdata               ('0),
    .dma_hreadyin             (1'b0),
    .dma_hrdata               (),
    .dma_hreadyout            (),
    .dma_hresp                (),

    // The bus runs at the core clock.
    .lsu_bus_clk_en           (1'b1),
    .ifu_bus_clk_en           (1'b1),
    .dbg_bus_clk_en           (1'b1),
    .dma_bus_clk_en           (1'b1),

    // Debug module register access.
    .dmi_reg_en               (dmi_reg_en),
    .dmi_reg_addr             (dmi_req_i.addr),
    .dmi_reg_wr_en            (dmi_reg_wr_en),
    .dmi_reg_wdata            (dmi_req_i.data),
    .dmi_reg_rdata            (dmi_reg_rdata),

    .iccm_ecc_single_error    (),
    .iccm_ecc_double_error    (),
    .dccm_ecc_single_error    (),
    .dccm_ecc_double_error    (),

    // VeeR has no plain external-interrupt input, only its own interrupt
    // controller. The PLIC output is that controller's source 1, which the
    // startup code enables.
    .extintsrc_req            (irq_external_i),
    .timer_int                (irq_timer_i),
    .soft_int                 (irq_software_i),

    .scan_mode                (1'b0)
  );

  assign alert_minor_o          = 1'b0;
  assign alert_major_internal_o = 1'b0;
  assign alert_major_bus_o      = 1'b0;
  assign core_sleep_o           = 1'b0;

`ifndef SYNTHESIS
  initial begin
    if (pt.BUILD_AXI4 != 1) begin
      $fatal(1, "VeeR EL2 must be configured with the AXI4 bus");
    end
    if ((32'(pt.IFU_BUS_TAG) != VeerIdWidth) || (32'(pt.LSU_BUS_TAG) != VeerIdWidth)) begin
      $fatal(1, "VeeR EL2 bus tags do not fit the fabric AXI ID width");
    end
    if (32'(pt.SB_BUS_TAG) > soc_bus_pkg::AxiIdWidth) begin
      $fatal(1, "VeeR EL2 debug bus tag does not fit the fabric AXI ID width");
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
