// SPDX-License-Identifier: Apache-2.0
//
module soc_axi_to_apb #(
  parameter int unsigned NumPeripherals = 1,
  parameter logic [NumPeripherals-1:0][31:0] BaseAddr = '0,
  parameter logic [NumPeripherals-1:0][31:0] WindowSize = '1,
  // Only this peripheral has a read-sensitive word (disabled by default).
  parameter int unsigned WordReadPort = 0,
  parameter logic [31:0] WordReadOffset = '1,
  parameter logic [31:0] WordReadMask = '1,
  // AXI slave-port types. Default to the platform initiator-side types; the
  // platform overrides these with the wider master-side types behind the xbar.
  parameter type axi_req_t     = soc_bus_pkg::soc_axi_req_t,
  parameter type axi_resp_t    = soc_bus_pkg::soc_axi_resp_t,
  parameter type axi_aw_chan_t = soc_bus_pkg::soc_axi_aw_chan_t,
  parameter type axi_w_chan_t  = soc_bus_pkg::soc_axi_w_chan_t,
  parameter type axi_ar_chan_t = soc_bus_pkg::soc_axi_ar_chan_t,
  parameter type axi_b_chan_t  = soc_bus_pkg::soc_axi_b_chan_t,
  parameter type axi_r_chan_t  = soc_bus_pkg::soc_axi_r_chan_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  axi_req_t                   s_axi_req_i,
  output axi_resp_t                  s_axi_rsp_o,
  output soc_bus_pkg::soc_apb_req_t  [NumPeripherals-1:0] m_apb_req_o,
  input  soc_bus_pkg::soc_apb_resp_t [NumPeripherals-1:0] m_apb_rsp_i
);
  import axi_pkg::*;

  typedef enum logic [2:0] {
    StateIdle,
    StateSetup,
    StateAccess,
    StateWriteResp,
    StateReadResp
  } state_e;

  state_e state_q;
  axi_aw_chan_t aw_q;
  axi_w_chan_t  w_q;
  axi_ar_chan_t ar_q;
  axi_b_chan_t  b_q;
  axi_r_chan_t  r_q;
  logic         op_write_q;
  // A full-width (size 3) beat at an 8-byte-aligned address covers both 32-bit
  // halves and is split into two APB transfers (low word first), matching
  // soc_axi_to_reg. An unaligned size-3 beat only addresses byte lanes [7:4],
  // so it takes the single-transfer path selected by addr[2].
  logic         split_q;
  logic         second_q;
  logic         err_q;
  // Round-robin tie-break between a pending read and a pending write so
  // neither starves. A write only competes once both AW and W are valid
  // (this adapter captures them together and has no collect state).
  // 1 => a read wins a simultaneous read/write tie.
  logic         rr_prefer_read_q;
  logic         rd_req;
  logic         wr_req;
  logic         arb_read;
  soc_bus_pkg::soc_apb_req_t  apb_req;
  soc_bus_pkg::soc_apb_resp_t apb_rsp;
  logic [NumPeripherals-1:0] apb_hit;
  logic [31:0] word_read_addr;

  assign rd_req   = s_axi_req_i.ar_valid;
  assign wr_req   = s_axi_req_i.aw_valid && s_axi_req_i.w_valid;
  assign arb_read = rd_req && (!wr_req || rr_prefer_read_q);
  assign word_read_addr = s_axi_req_i.ar.addr[31:0] - BaseAddr[WordReadPort];

  // Word address: PSTRB selects the bytes within it.
  function automatic logic [31:0] active_addr(input logic second);
    logic [31:0] addr;
    addr = op_write_q ? aw_q.addr[31:0] : ar_q.addr[31:0];
    return (addr & ~32'h3) + (second ? 32'd4 : 32'd0);
  endfunction

  // Which 32-bit half of the 64-bit AXI data bus the current APB transfer uses.
  function automatic logic active_high_lane(input logic second);
    return split_q ? second : (op_write_q ? aw_q.addr[2] : ar_q.addr[2]);
  endfunction

  function automatic logic [31:0] active_wdata(input logic second);
    return active_high_lane(second) ? w_q.data[63:32] : w_q.data[31:0];
  endfunction

  function automatic logic [3:0] active_strb(input logic second);
    return active_high_lane(second) ? w_q.strb[7:4] : w_q.strb[3:0];
  endfunction

  logic skip_write;
  assign skip_write = op_write_q && (active_strb(second_q) == '0);

  // Decode the registered transfer in both APB phases, including wait states.
  // Keep the request independent of combinational peripheral responses.
  for (genvar i = 0; i < NumPeripherals; i++) begin : gen_apb_ports
    logic [31:0] offset;
    assign offset = apb_req.paddr - BaseAddr[i];
    assign apb_hit[i] = offset < WindowSize[i];

    always_comb begin
      m_apb_req_o[i] = apb_req;
      m_apb_req_o[i].paddr = offset;
      m_apb_req_o[i].psel = apb_req.psel && apb_hit[i];
      m_apb_req_o[i].penable = apb_req.penable && apb_hit[i];
    end
  end

  always_comb begin
    apb_rsp = '{pready: 1'b1, pslverr: 1'b1, prdata: '0};
    for (int unsigned i = 0; i < NumPeripherals; i++) begin
      if (apb_hit[i]) apb_rsp = m_apb_rsp_i[i];
    end
  end

  always_comb begin
    s_axi_rsp_o = '0;
    apb_req = '{
      paddr:   active_addr(second_q),
      pprot:   '0,
      psel:    1'b0,
      penable: 1'b0,
      pwrite:  op_write_q,
      pwdata:  active_wdata(second_q),
      // APB4 requires PSTRB to be driven low during read transfers.
      pstrb:   op_write_q ? active_strb(second_q) : 4'h0
    };

    unique case (state_q)
      StateIdle: begin
        // Serve exactly one side, chosen by arb_read. Gating each channel on
        // the other's valid would leave both readies low forever when the
        // crossbar presents a read and a write in the same cycle - see the
        // identical fix in soc_axi_to_mem.
        if (arb_read) begin
          s_axi_rsp_o.ar_ready = 1'b1;
        end else begin
          s_axi_rsp_o.aw_ready = s_axi_req_i.aw_valid && s_axi_req_i.w_valid;
          s_axi_rsp_o.w_ready  = s_axi_req_i.aw_valid && s_axi_req_i.w_valid;
        end
      end

      // Reject invalid beats before any APB transfer, including reads that
      // would trigger a side effect at the wrong width. Skip unstroked words.
      StateSetup: begin
        apb_req.psel = !err_q && !skip_write;
      end

      StateAccess: begin
        apb_req.psel    = 1'b1;
        apb_req.penable = 1'b1;
      end

      StateWriteResp: begin
        s_axi_rsp_o.b_valid = 1'b1;
        s_axi_rsp_o.b       = b_q;
      end

      StateReadResp: begin
        s_axi_rsp_o.r_valid = 1'b1;
        s_axi_rsp_o.r       = r_q;
      end

      default: begin
      end
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= StateIdle;
      aw_q       <= '0;
      w_q        <= '0;
      ar_q       <= '0;
      b_q        <= '0;
      r_q        <= '0;
      op_write_q <= 1'b0;
      split_q    <= 1'b0;
      second_q   <= 1'b0;
      err_q      <= 1'b0;
      rr_prefer_read_q <= 1'b1;
    end else begin
      unique case (state_q)
        StateIdle: begin
          second_q <= 1'b0;
          if (s_axi_rsp_o.aw_ready && s_axi_req_i.aw_valid && s_axi_req_i.w_valid) begin
            aw_q       <= s_axi_req_i.aw;
            w_q        <= s_axi_req_i.w;
            op_write_q <= 1'b1;
            split_q    <= (s_axi_req_i.aw.size == axi_pkg::size_t'(3)) &&
                          !s_axi_req_i.aw.addr[2];
            err_q      <= (s_axi_req_i.aw.len != '0) ||
                          (s_axi_req_i.aw.size > axi_pkg::size_t'(3));
            rr_prefer_read_q <= 1'b1;  // serving a write; favor a read next
            state_q    <= StateSetup;
          end else if (s_axi_rsp_o.ar_ready && s_axi_req_i.ar_valid) begin
            ar_q       <= s_axi_req_i.ar;
            op_write_q <= 1'b0;
            split_q    <= (s_axi_req_i.ar.size == axi_pkg::size_t'(3)) &&
                          !s_axi_req_i.ar.addr[2];
            err_q      <= (s_axi_req_i.ar.len != '0) || (s_axi_req_i.ar.size > 3'd3) ||
                ((word_read_addr < WindowSize[WordReadPort]) &&
                 soc_bus_pkg::invalid_word_read(word_read_addr, s_axi_req_i.ar.size,
                                                WordReadOffset, WordReadMask));
            r_q.data   <= '0;
            rr_prefer_read_q <= 1'b0;  // just served a read; favor a write next
            state_q    <= StateSetup;
          end
        end

        StateSetup: begin
          if (skip_write && !err_q && split_q && !second_q) begin
            // Only the upper word may have active byte lanes.
            second_q <= 1'b1;
          end else if (err_q || skip_write) begin
            if (op_write_q) begin
              b_q.id   <= aw_q.id;
              b_q.resp <= err_q ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
              b_q.user <= '0;
              state_q  <= StateWriteResp;
            end else begin
              r_q.id   <= ar_q.id;
              r_q.resp <= axi_pkg::RESP_SLVERR;
              r_q.last <= 1'b1;
              r_q.user <= '0;
              state_q  <= StateReadResp;
            end
          end else begin
            state_q <= StateAccess;
          end
        end

        StateAccess: begin
          if (apb_rsp.pready) begin
            err_q <= err_q | apb_rsp.pslverr;
            if (!op_write_q) begin
              if (active_high_lane(second_q)) begin
                r_q.data[63:32] <= apb_rsp.prdata;
              end else begin
                r_q.data[31:0] <= apb_rsp.prdata;
              end
            end

            if (split_q && !second_q) begin
              second_q <= 1'b1;
              state_q  <= StateSetup;
            end else if (op_write_q) begin
              b_q.id   <= aw_q.id;
              b_q.resp <= (err_q | apb_rsp.pslverr) ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
              b_q.user <= '0;
              state_q  <= StateWriteResp;
            end else begin
              r_q.id   <= ar_q.id;
              r_q.resp <= (err_q | apb_rsp.pslverr) ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
              r_q.last <= 1'b1;
              r_q.user <= '0;
              state_q  <= StateReadResp;
            end
          end
        end

        StateWriteResp: begin
          if (s_axi_req_i.b_ready) begin
            state_q <= StateIdle;
          end
        end

        StateReadResp: begin
          if (s_axi_req_i.r_ready) begin
            state_q <= StateIdle;
          end
        end

        default: begin
          state_q <= StateIdle;
        end
      endcase
    end
  end
endmodule
