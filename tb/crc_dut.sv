// SPDX-License-Identifier: Apache-2.0
//
// Testbench wrapper exposing soc_crc's APB port and its AXI read channels as
// flat signals for the cocotb regression (tb/test_crc.py), which plays the
// memory.

module crc_dut #(
  parameter int unsigned MaxOutstanding = 8
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  input  logic        psel_i,
  input  logic        penable_i,
  input  logic        pwrite_i,
  input  logic [31:0] paddr_i,
  input  logic [31:0] pwdata_i,
  input  logic [3:0]  pstrb_i,
  output logic        pready_o,
  output logic [31:0] prdata_o,
  output logic        pslverr_o,

  output logic        ar_valid_o,
  output logic [47:0] ar_addr_o,
  input  logic        ar_ready_i,
  input  logic        r_valid_i,
  input  logic [63:0] r_data_i,
  input  logic        r_error_i,
  output logic        r_ready_o,

  output logic        irq_o
);
  soc_bus_pkg::soc_apb_req_t  apb_req;
  soc_bus_pkg::soc_apb_resp_t apb_rsp;
  soc_bus_pkg::soc_axi_req_t  axi_req;
  soc_bus_pkg::soc_axi_resp_t axi_rsp;

  assign apb_req = '{
    paddr:   paddr_i,
    pprot:   '0,
    psel:    psel_i,
    penable: penable_i,
    pwrite:  pwrite_i,
    pwdata:  pwdata_i,
    pstrb:   pstrb_i
  };

  assign pready_o  = apb_rsp.pready;
  assign prdata_o  = apb_rsp.prdata;
  assign pslverr_o = apb_rsp.pslverr;

  assign ar_valid_o = axi_req.ar_valid;
  assign ar_addr_o  = axi_req.ar.addr;
  assign r_ready_o  = axi_req.r_ready;

  always_comb begin
    axi_rsp          = '0;
    axi_rsp.ar_ready = ar_ready_i;
    axi_rsp.r_valid  = r_valid_i;
    axi_rsp.r.data   = r_data_i;
    axi_rsp.r.resp   = r_error_i ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
    axi_rsp.r.last   = 1'b1;
  end

  soc_crc #(
    .MaxOutstanding (MaxOutstanding)
  ) i_crc (
    .clk_i,
    .rst_ni,
    .apb_req_i   (apb_req),
    .apb_rsp_o   (apb_rsp),
    .m_axi_req_o (axi_req),
    .m_axi_rsp_i (axi_rsp),
    .irq_o
  );

  soc_axi_protocol_checker i_axi_checker (
    .clk_i,
    .rst_ni,
    .req_i (axi_req),
    .rsp_i (axi_rsp)
  );

  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      assert (!axi_req.aw_valid && !axi_req.w_valid) else $error("soc_crc must not write");
      if (axi_req.ar_valid) begin
        assert ((axi_req.ar.size == 3'd3) && (axi_req.ar.addr[2:0] == '0))
          else $error("reads must be whole 64-bit words");
      end
    end
  end
endmodule
