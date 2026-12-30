// SPDX-License-Identifier: Apache-2.0
//
// Selects the accelerator in the SoC's accelerator socket, like
// corejack_core_region selects the core. To add one, give it a value in
// platform_pkg::accel_type_e and a branch here.
//
// The accelerator gets its registers at soc_top's AccelBaseAddr (the APB
// addresses start at 0), one interrupt on PLIC source 5, and a 64-bit AXI
// manager that reaches the RAM only. Reads and writes run independently and
// have to be single-beat (len == 0). An address outside the RAM gets an error
// response.

module corejack_accel_region #(
  parameter int unsigned AccelType = platform_pkg::AccelCrc,
  // Transactions that the memory path holds in flight, for reads and for writes.
  parameter int unsigned MemOutstanding = 8
) (
  accel_socket_if.accel sock
);
  if (AccelType == platform_pkg::AccelCrc) begin : gen_crc
    soc_crc #(
      .MaxOutstanding (MemOutstanding)
    ) i_crc (
      .clk_i       (sock.clk),
      .rst_ni      (sock.rst_n),
      .apb_req_i   (sock.csr_req),
      .apb_rsp_o   (sock.csr_rsp),
      .m_axi_req_o (sock.mem_req),
      .m_axi_rsp_i (sock.mem_rsp),
      .irq_o       (sock.irq_o)
    );
  end else if (AccelType == platform_pkg::AccelNone) begin : gen_none
    logic unused_socket;

    // An access to the empty socket gets a bus error.
    assign sock.csr_rsp = '{pready: 1'b1, prdata: '0, pslverr: 1'b1};
    assign sock.mem_req = '0;
    assign sock.irq_o   = 1'b0;

    assign unused_socket = ^{sock.csr_req, sock.mem_rsp};
  end else begin : gen_unsupported
    $fatal(1, "corejack_accel_region: unsupported AccelType");
  end

`ifndef SYNTHESIS
  // No platform power controller exists yet.
  always_ff @(posedge sock.clk) begin
    if (sock.rst_n) begin
      assert (sock.power_en && !sock.isolate && !sock.retain && sock.clk_en)
        else $error("accel socket power pins must be in the static active state");
    end
  end
`endif
endmodule
