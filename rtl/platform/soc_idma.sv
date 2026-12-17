// SPDX-License-Identifier: Apache-2.0
//
// CoreJack wrapper around the PULP iDMA engine.
//
// Composition (the same shape Cheshire uses):
//   idma_reg32_3d (register frontend, one reg port, one stream)
//     -> idma_nd_midend (flattens the up-to-3D request into 1D bursts)
//     -> idma_backend_rw_axi (AXI4 read + write managers)
//     -> axi_rw_join (merges the two managers into one AXI port)
//     -> axi_burst_splitter (splits bursts into single-beat transfers)
//
// The burst splitter keeps the CoreJack platform invariant that every fabric
// transaction is single-beat (len == 0), which is what the target adapters
// and soc_axi_protocol_checker assume. Removing it is the natural first step
// of the roadmap's "add burst support" item.
//
// Software contract (see sw/c/common/dma.h): program SRC_ADDR_LOW /
// DST_ADDR_LOW / LENGTH_LOW and CONF (0 selects a plain 1D AXI-to-AXI
// transfer), then read NEXT_ID_0 to launch; the read returns the transfer id.
// A rejected launch returns zero without consuming an id. Otherwise poll
// DONE_ID_0 until it reaches the returned id.

`include "idma/typedef.svh"

module soc_idma #(
  parameter logic [31:0] RamBaseAddr,
  parameter logic [31:0] RamSize,
  // AX bursts the backend keeps in flight per direction (the depth of its
  // datapath request FIFOs). They are counted ahead of the burst splitter, not
  // as the splitter's single-beat transactions, so this need not match
  // soc_axi_to_mem's MaxOutstanding: with the bridge bound raised to 16 and
  // this left at 8, the 24 KiB copy in mem_bw_smoke reached its predicted
  // one-word-per-cycle figure.
  parameter int unsigned NumAxInFlight = 8,
  parameter type reg_req_t = soc_bus_pkg::soc_reg_req_t,
  parameter type reg_rsp_t = soc_bus_pkg::soc_reg_rsp_t,
  parameter type axi_req_t = soc_bus_pkg::soc_axi_req_t,
  parameter type axi_rsp_t = soc_bus_pkg::soc_axi_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  reg_req_t reg_req_i,
  output reg_rsp_t reg_rsp_o,

  output axi_req_t m_axi_req_o,
  input  axi_rsp_t m_axi_rsp_i,

  output logic busy_o,
  // One-cycle pulse per retired (fully completed) transfer; the socket
  // adapter turns it into the sticky completion interrupt.
  output logic done_o,
  output logic error_o
);
  import soc_bus_pkg::*;

  localparam int unsigned TfLenWidth = 32;
  localparam int unsigned IdCounterWidth = 32;
  // The reg32_3d frontend supports up to three dimensions; CoreJack uses
  // plain 1D transfers (CONF.enable_nd = 0) but the midend must match the
  // frontend's request shape.
  localparam int unsigned NumDim = 3;

  typedef logic [TfLenWidth-1:0] tf_len_t;
  typedef logic [IdCounterWidth-1:0] tf_id_t;
  typedef logic [31:0] reps_t;
  typedef logic [31:0] strides_t;

  // iDMA request/response types (1D and ND variants).
  `IDMA_TYPEDEF_FULL_REQ_T(idma_req_t, axi_id_t, axi_addr_t, tf_len_t)
  `IDMA_TYPEDEF_FULL_RSP_T(idma_rsp_t, axi_addr_t)
  `IDMA_TYPEDEF_FULL_ND_REQ_T(idma_nd_req_t, idma_req_t, reps_t, strides_t)

  // Meta-channel wrappers the generated backend expects.
  typedef struct packed {
    soc_axi_ar_chan_t ar_chan;
  } axi_read_meta_channel_t;

  typedef struct packed {
    axi_read_meta_channel_t axi;
  } read_meta_channel_t;

  typedef struct packed {
    soc_axi_aw_chan_t aw_chan;
  } axi_write_meta_channel_t;

  typedef struct packed {
    axi_write_meta_channel_t axi;
  } write_meta_channel_t;

  // Frontend -> midend ND request stream.
  idma_nd_req_t nd_req;
  logic         nd_req_valid;
  logic         nd_req_ready;
  logic         launch_ready;
  logic         reject;
  idma_rsp_t    nd_rsp;
  logic         nd_rsp_valid;

  // Midend -> backend 1D burst stream.
  idma_req_t burst_req;
  logic      burst_req_valid;
  logic      burst_req_ready;
  logic      backend_ready;
  idma_rsp_t burst_rsp;
  logic      burst_rsp_valid;
  logic      burst_rsp_ready;

  // Transfer id bookkeeping and busy aggregation.
  tf_id_t next_id;
  tf_id_t done_id;
  logic   midend_busy;
  idma_pkg::idma_busy_t backend_busy;

  // Backend AXI managers before the join, the joined burst-capable port, and
  // the single-beat port before the output cut.
  axi_req_t axi_read_req;
  axi_rsp_t axi_read_rsp;
  axi_req_t axi_write_req;
  axi_rsp_t axi_write_rsp;
  axi_req_t axi_burst_req;
  axi_rsp_t axi_burst_rsp;
  axi_req_t axi_burst_cut_req;
  axi_rsp_t axi_burst_cut_rsp;
  axi_req_t axi_split_req;
  axi_rsp_t axi_split_rsp;

  // Validate byte ranges before the backend can issue even the first write.
  // Preserve the carry and the midend's high address bits (strides can take a
  // row past 4 GiB). The memory bridge only sees the low 32 bits.
  localparam axi_addr_t RamEnd = axi_addr_t'(RamBaseAddr) + axi_addr_t'(RamSize);

  function automatic logic in_ram(input axi_addr_t addr, input tf_len_t length);
    return (addr >= axi_addr_t'(RamBaseAddr)) && (addr < RamEnd) &&
           (addr + axi_addr_t'(length) <= RamEnd);
  endfunction

  // For a multi-row copy, walk the midend once with the backend disconnected.
  // The frontend holds the descriptor until launch_ready. At the last row the
  // midend rewinds, so a valid copy can run with exactly the addresses checked.
  // Single-row requests are checked inline, including when the queue stalls.
  logic empty_req;
  logic check_rows;
  logic checked_q;
  logic bad_row;
  logic bad_row_q;

  assign empty_req = (nd_req.burst_req.length == '0) ||
                     ((nd_req.d_req[0].reps == '0) && (nd_req.d_req[1].reps == '0));
  assign check_rows = !checked_q && ((nd_req.d_req[0].reps > 32'd1) ||
                                     (nd_req.d_req[1].reps > 32'd1));
  assign bad_row = !in_ram(burst_req.src_addr, burst_req.length) ||
                   !in_ram(burst_req.dst_addr, burst_req.length);
  assign burst_req_ready = check_rows || bad_row || backend_ready;
  assign reject = nd_req_valid && (empty_req || (nd_req_ready && (bad_row || bad_row_q)));
  assign launch_ready = reject || (nd_req_ready && !check_rows);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      checked_q <= 1'b0;
      bad_row_q <= 1'b0;
    end else if (launch_ready) begin
      checked_q <= 1'b0;
      bad_row_q <= 1'b0;
    end else if (check_rows && burst_req_valid) begin
      checked_q <= nd_req_ready;
      bad_row_q <= bad_row_q || bad_row;
    end
  end

  idma_reg32_3d #(
    .NumRegs        (32'd1),
    .NumStreams     (32'd1),
    .IdCounterWidth (IdCounterWidth),
    .reg_req_t      (reg_req_t),
    .reg_rsp_t      (reg_rsp_t),
    .dma_req_t      (idma_nd_req_t)
  ) i_idma_frontend (
    .clk_i,
    .rst_ni,
    .dma_ctrl_req_i (reg_req_i),
    .dma_ctrl_rsp_o (reg_rsp_o),
    .dma_req_o      (nd_req),
    .req_valid_o    (nd_req_valid),
    .req_ready_i    (launch_ready),
    .next_id_i      (reject ? '0 : next_id),
    .stream_idx_o   (/* single stream */),
    .done_id_i      (done_id),
    .busy_i         (backend_busy),
    .midend_busy_i  (midend_busy)
  );

  idma_transfer_id_gen #(
    .IdWidth (IdCounterWidth)
  ) i_idma_transfer_id_gen (
    .clk_i,
    .rst_ni,
    .issue_i     (nd_req_valid && launch_ready && !reject),
    .retire_i    (nd_rsp_valid),
    .next_o      (next_id),
    .completed_o (done_id)
  );

  idma_nd_midend #(
    .NumDim        (NumDim),
    .addr_t        (axi_addr_t),
    .idma_req_t    (idma_req_t),
    .idma_rsp_t    (idma_rsp_t),
    .idma_nd_req_t (idma_nd_req_t),
    .RepWidths     ('{default: 32'd32})
  ) i_idma_nd_midend (
    .clk_i,
    .rst_ni,
    .nd_req_i          (nd_req),
    .nd_req_valid_i    (nd_req_valid && !empty_req),
    .nd_req_ready_o    (nd_req_ready),
    .nd_rsp_o          (nd_rsp),
    .nd_rsp_valid_o    (nd_rsp_valid),
    .nd_rsp_ready_i    (1'b1),
    .burst_req_o       (burst_req),
    .burst_req_valid_o (burst_req_valid),
    .burst_req_ready_i (burst_req_ready),
    .burst_rsp_i       (burst_rsp),
    .burst_rsp_valid_i (burst_rsp_valid),
    .burst_rsp_ready_o (burst_rsp_ready),
    .busy_o            (midend_busy)
  );

  idma_backend_rw_axi #(
    .DataWidth            (AxiDataWidth),
    .AddrWidth            (AxiAddrWidth),
    .UserWidth            (32'd1),
    .AxiIdWidth           (AxiIdWidth),
    .NumAxInFlight        (NumAxInFlight),
    .BufferDepth          (32'd3),
    .TFLenWidth           (TfLenWidth),
    .ErrorCap             (idma_pkg::NO_ERROR_HANDLING),
    .idma_req_t           (idma_req_t),
    .idma_rsp_t           (idma_rsp_t),
    .idma_eh_req_t        (idma_pkg::idma_eh_req_t),
    .idma_busy_t          (idma_pkg::idma_busy_t),
    .axi_req_t            (axi_req_t),
    .axi_rsp_t            (axi_rsp_t),
    .read_meta_channel_t  (read_meta_channel_t),
    .write_meta_channel_t (write_meta_channel_t)
  ) i_idma_backend (
    .clk_i,
    .rst_ni,
    .testmode_i      (1'b0),
    .idma_req_i      (burst_req),
    .req_valid_i     (burst_req_valid && !check_rows && !bad_row),
    .req_ready_o     (backend_ready),
    .idma_rsp_o      (burst_rsp),
    .rsp_valid_o     (burst_rsp_valid),
    .rsp_ready_i     (burst_rsp_ready),
    .idma_eh_req_i   ('0),
    .eh_req_valid_i  (1'b0),
    .eh_req_ready_o  (/* unused, no error handling */),
    .axi_read_req_o  (axi_read_req),
    .axi_read_rsp_i  (axi_read_rsp),
    .axi_write_req_o (axi_write_req),
    .axi_write_rsp_i (axi_write_rsp),
    .busy_o          (backend_busy)
  );

  axi_rw_join #(
    .axi_req_t  (axi_req_t),
    .axi_resp_t (axi_rsp_t)
  ) i_axi_rw_join (
    .clk_i,
    .rst_ni,
    .slv_read_req_i   (axi_read_req),
    .slv_read_resp_o  (axi_read_rsp),
    .slv_write_req_i  (axi_write_req),
    .slv_write_resp_o (axi_write_rsp),
    .mst_req_o        (axi_burst_req),
    .mst_resp_i       (axi_burst_rsp)
  );

  // Register the backend/splitter boundary: the backend's coupled AW/W/R
  // spill logic and the splitter's in-flight counters otherwise close a
  // combinational loop of their own (Vivado DRC LUTLP-1).
  axi_cut #(
    .Bypass     (1'b0),
    .aw_chan_t  (soc_axi_aw_chan_t),
    .w_chan_t   (soc_axi_w_chan_t),
    .b_chan_t   (soc_axi_b_chan_t),
    .ar_chan_t  (soc_axi_ar_chan_t),
    .r_chan_t   (soc_axi_r_chan_t),
    .axi_req_t  (axi_req_t),
    .axi_resp_t (axi_rsp_t)
  ) i_axi_cut_backend (
    .clk_i,
    .rst_ni,
    .slv_req_i  (axi_burst_req),
    .slv_resp_o (axi_burst_rsp),
    .mst_req_o  (axi_burst_cut_req),
    .mst_resp_i (axi_burst_cut_rsp)
  );

  axi_burst_splitter #(
    .MaxReadTxns  (32'd4),
    .MaxWriteTxns (32'd4),
    .FullBW       (1'b0),
    .AddrWidth    (AxiAddrWidth),
    .DataWidth    (AxiDataWidth),
    .IdWidth      (AxiIdWidth),
    .UserWidth    (32'd1),
    .axi_req_t    (axi_req_t),
    .axi_resp_t   (axi_rsp_t)
  ) i_axi_burst_splitter (
    .clk_i,
    .rst_ni,
    .slv_req_i  (axi_burst_cut_req),
    .slv_resp_o (axi_burst_cut_rsp),
    .mst_req_o  (axi_split_req),
    .mst_resp_i (axi_split_rsp)
  );

  // Register all five AXI channels at the DMA's fabric boundary. The iDMA
  // backend couples its W stream to its R stream (memcpy), and through a
  // crossbar with combinational W routing that coupling closes a structural
  // combinational loop with the valid-dependent readies of the target
  // adapters (Vivado DRC LUTLP-1). The cut keeps the DMA leg fully
  // registered while CPU paths stay latency-free.
  axi_cut #(
    .Bypass     (1'b0),
    .aw_chan_t  (soc_axi_aw_chan_t),
    .w_chan_t   (soc_axi_w_chan_t),
    .b_chan_t   (soc_axi_b_chan_t),
    .ar_chan_t  (soc_axi_ar_chan_t),
    .r_chan_t   (soc_axi_r_chan_t),
    .axi_req_t  (axi_req_t),
    .axi_resp_t (axi_rsp_t)
  ) i_axi_cut (
    .clk_i,
    .rst_ni,
    .slv_req_i  (axi_split_req),
    .slv_resp_o (axi_split_rsp),
    .mst_req_o  (m_axi_req_o),
    .mst_resp_i (m_axi_rsp_i)
  );

  assign busy_o = midend_busy || (|backend_busy);
  assign done_o = nd_rsp_valid;
  // The RAM's only error today is an address miss. Also latch unexpected
  // bus errors here since the backend is configured without error handling.
  assign error_o = reject || (nd_rsp_valid && nd_rsp.error) ||
                   (m_axi_rsp_i.r_valid && m_axi_req_o.r_ready && m_axi_rsp_i.r.resp[1]) ||
                   (m_axi_rsp_i.b_valid && m_axi_req_o.b_ready && m_axi_rsp_i.b.resp[1]);
endmodule
