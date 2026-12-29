// SPDX-License-Identifier: Apache-2.0
//
// CRC-32 accelerator (IEEE 802.3, as in Ethernet, gzip and zlib): reads a
// buffer over AXI and calculates its CRC. rdl/platform/crc.rdl describes the
// registers; corejack_accel_region connects the ports to the accelerator socket.
//
// The reads are single-beat and as wide as the bus, several in flight. A word
// that belongs to the buffer completely takes one cycle; the first and the last
// word can hold bytes outside it and take one cycle per byte. A response stays
// on the bus until its bytes are done, so nothing is buffered here.

module soc_crc #(
  // Reads in flight, 1 to 15. For one word per cycle, more than the number of
  // cycles from a request to its response.
  parameter int unsigned MaxOutstanding = 8
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  soc_bus_pkg::soc_apb_req_t  apb_req_i,
  output soc_bus_pkg::soc_apb_resp_t apb_rsp_o,

  output soc_bus_pkg::soc_axi_req_t  m_axi_req_o,
  input  soc_bus_pkg::soc_axi_resp_t m_axi_rsp_i,

  output logic irq_o
);
  import soc_crc_regs_pkg::*;

  localparam int unsigned RegAddrWidth  = SOC_CRC_REGS_MIN_ADDR_WIDTH;
  localparam int unsigned BytesPerWord  = soc_bus_pkg::AxiDataWidth / 8;
  localparam int unsigned OffsetWidth   = $clog2(BytesPerWord);
  localparam int unsigned WordAddrWidth = 32 - OffsetWidth;
  // The polynomial 0x04C11DB7 with its bits reversed, because the CRC takes the
  // least significant bit of each byte first.
  localparam logic [31:0] Polynomial = 32'hEDB8_8320;

  if ((MaxOutstanding < 1) || (MaxOutstanding > 15)) begin : gen_validate_max_outstanding
    $fatal(1, "soc_crc: MaxOutstanding must be 1 to 15");
  end

  crc__in_t  reg_in;
  crc__out_t reg_out;

  logic                     start;
  logic                     finish;
  logic                     busy_q;
  logic                     error_q;
  logic [WordAddrWidth-1:0] word_addr_q;
  logic [WordAddrWidth:0]   words_total;
  logic [WordAddrWidth:0]   words_left_q;   // still to request
  logic [3:0]               outstanding_q;  // requested, not yet consumed
  logic                     ar_valid;
  logic                     ar_fire;
  logic                     r_fire;
  logic                     r_error;
  logic                     last_word;
  logic [OffsetWidth-1:0]   end_offset;     // of the byte after the buffer
  logic [OffsetWidth-1:0]   byte_q;         // next byte within the word
  logic                     whole_word;
  logic                     word_done;
  logic [31:0]              crc_state;
  logic [31:0]              crc_next;

  // CRC state after eight more bits. The state is the CRC with all bits
  // inverted.
  function automatic logic [31:0] add_byte(input logic [31:0] state, input logic [7:0] data);
    logic [31:0] next;
    next = state ^ {24'b0, data};
    for (int unsigned i = 0; i < 8; i++) begin
      next = (next >> 1) ^ (next[0] ? Polynomial : '0);
    end
    return next;
  endfunction

  function automatic logic [31:0] add_word(input logic [31:0] state,
                                           input logic [8*BytesPerWord-1:0] data);
    logic [31:0] next;
    next = state;
    for (int unsigned i = 0; i < BytesPerWord; i++) begin
      next = add_byte(next, data[8*i +: 8]);
    end
    return next;
  endfunction

  soc_crc_regs i_regs (
    .clk           (clk_i),
    .arst_n        (rst_ni),
    .s_apb_psel    (apb_req_i.psel),
    .s_apb_penable (apb_req_i.penable),
    .s_apb_pwrite  (apb_req_i.pwrite),
    .s_apb_pprot   (apb_req_i.pprot),
    .s_apb_paddr   (apb_req_i.paddr[RegAddrWidth-1:0]),
    .s_apb_pwdata  (apb_req_i.pwdata),
    .s_apb_pstrb   (apb_req_i.pstrb),
    .s_apb_pready  (apb_rsp_o.pready),
    .s_apb_prdata  (apb_rsp_o.prdata),
    .s_apb_pslverr (apb_rsp_o.pslverr),
    .hwif_in       (reg_in),
    .hwif_out      (reg_out)
  );

  // The bridge in front of the block decodes the upper address bits.
  logic unused_paddr;
  assign unused_paddr = ^apb_req_i.paddr[31:RegAddrWidth];

  // Requests

  // The register ignores a start while busy.
  assign start = reg_out.ctrl.start.value;

  assign words_total = (WordAddrWidth+1)'(({1'b0, reg_out.length.bytes.value} +
                                           33'(reg_out.src.addr.value[OffsetWidth-1:0]) +
                                           33'(BytesPerWord - 1)) >> OffsetWidth);

  // Once raised, the request stays up until it is accepted: only an accepted
  // request can take either term away.
  assign ar_valid = (words_left_q != '0) && (outstanding_q < 4'(MaxOutstanding));
  assign ar_fire  = ar_valid && m_axi_rsp_i.ar_ready;

  // After an error, the reads in flight still have to finish.
  assign finish = busy_q && (words_left_q == '0) && (outstanding_q == '0);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      busy_q        <= 1'b0;
      error_q       <= 1'b0;
      word_addr_q   <= '0;
      words_left_q  <= '0;
      outstanding_q <= '0;
    end else begin
      outstanding_q <= outstanding_q + 4'(ar_fire) - 4'(r_fire);
      if (start) begin
        busy_q       <= 1'b1;
        error_q      <= 1'b0;
        word_addr_q  <= reg_out.src.addr.value[31:OffsetWidth];
        words_left_q <= (reg_out.length.bytes.value == '0) ? '0 : words_total;
      end else begin
        if (finish) begin
          busy_q <= 1'b0;
        end
        if (r_fire && r_error) begin
          error_q <= 1'b1;
        end
        if (ar_fire) begin
          word_addr_q <= word_addr_q + 1'b1;
        end
        if (error_q) begin
          // Request nothing more, except what is already on the bus.
          words_left_q <= (WordAddrWidth+1)'(ar_valid && !ar_fire);
        end else if (ar_fire) begin
          words_left_q <= words_left_q - 1'b1;
        end
      end
    end
  end

  always_comb begin
    m_axi_req_o          = '0;
    m_axi_req_o.ar.addr  = soc_bus_pkg::AxiAddrWidth'({word_addr_q, {OffsetWidth{1'b0}}});
    m_axi_req_o.ar.size  = axi_pkg::size_t'(OffsetWidth);
    m_axi_req_o.ar.burst = axi_pkg::BURST_INCR;
    m_axi_req_o.ar_valid = ar_valid;
    m_axi_req_o.r_ready  = word_done;
    // This block never writes.
    m_axi_req_o.b_ready  = 1'b1;
  end

  // Responses. They arrive in the order of the requests, which share one ID.

  assign r_error    = m_axi_rsp_i.r.resp != axi_pkg::RESP_OKAY;
  assign last_word  = (words_left_q == '0) && (outstanding_q == 4'd1);
  assign end_offset = reg_out.src.addr.value[OffsetWidth-1:0] +
                      reg_out.length.bytes.value[OffsetWidth-1:0];

  assign whole_word = (byte_q == '0) && !(last_word && (end_offset != '0));
  // After an error the remaining words come through here as well. The CRC has no
  // meaning then.
  assign word_done  = whole_word || (byte_q == '1) ||
                      (last_word && ((byte_q + 1'b1) == end_offset));
  assign r_fire     = m_axi_rsp_i.r_valid && word_done;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      byte_q <= '0;
    end else if (start) begin
      byte_q <= reg_out.src.addr.value[OffsetWidth-1:0];
    end else if (m_axi_rsp_i.r_valid) begin
      byte_q <= word_done ? '0 : (byte_q + 1'b1);
    end
  end

  assign crc_state = ~reg_out.crc.value.value;
  assign crc_next  = whole_word ? add_word(crc_state, m_axi_rsp_i.r.data) :
                                  add_byte(crc_state, m_axi_rsp_i.r.data[8*byte_q +: 8]);

  always_comb begin
    reg_in.src.addr.swwel          = busy_q;
    reg_in.length.bytes.swwel      = busy_q;
    reg_in.crc.value.swwel         = busy_q;
    reg_in.ctrl.start.swwel        = busy_q;
    reg_in.crc.value.we            = m_axi_rsp_i.r_valid;
    reg_in.crc.value.next          = ~crc_next;
    reg_in.status.busy.next        = busy_q;
    reg_in.intr_state.done.hwset   = finish && !error_q;
    reg_in.intr_state.error.hwset  = finish && error_q;
  end

  assign irq_o = (reg_out.intr_state.done.value  && reg_out.intr_enable.done.value) ||
                 (reg_out.intr_state.error.value && reg_out.intr_enable.error.value);

  // The write channels are unused, and the reads need no more than this.
  logic unused_axi;
  assign unused_axi = ^{m_axi_rsp_i.aw_ready, m_axi_rsp_i.w_ready, m_axi_rsp_i.b_valid,
                        m_axi_rsp_i.b, m_axi_rsp_i.r.id, m_axi_rsp_i.r.last, m_axi_rsp_i.r.user};
endmodule
