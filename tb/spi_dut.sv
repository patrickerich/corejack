// SPDX-License-Identifier: Apache-2.0
//
// Testbench wrapper exposing soc_spi's APB port as flat signals for the
// cocotb regression (tb/test_spi.py).

module spi_dut #(
  parameter int unsigned NumCs = 1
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

  output logic             sck_o,
  output logic [NumCs-1:0] cs_o,
  output logic             mosi_o,
  input  logic             miso_i,
  output logic             irq_o
);
  soc_bus_pkg::soc_apb_req_t  apb_req;
  soc_bus_pkg::soc_apb_resp_t apb_rsp;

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

  soc_spi #(
    .NumCs (NumCs)
  ) i_spi (
    .clk_i,
    .rst_ni,
    .apb_req_i (apb_req),
    .apb_rsp_o (apb_rsp),
    .sck_o,
    .cs_o,
    .mosi_o,
    .miso_i,
    .irq_o
  );
endmodule
