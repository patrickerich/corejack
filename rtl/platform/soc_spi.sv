// SPDX-License-Identifier: Apache-2.0
//
// SPI controller, register-compatible with SiFive's SPI for one data line in
// each direction. rdl/platform/spi.rdl describes every register; the bus
// interface, address decode and plain registers are generated from it. This
// module holds the rest: the FIFOs, the chip selects and the frame sequencer.
//
// The sequencer counts half SCK periods. A frame of n bits takes 2n of them,
// and bit i is on MOSI during halves 2i and 2i+1 in every clock mode. MISO is
// always sampled in the middle, between those two halves. The phase only decides
// in which of the two SCK is active: the odd one for pha = 0, which leaves half a
// period before the first edge, or the even one for pha = 1, which leaves half a
// period after the last edge.
//
// MISO passes a two-stage synchronizer, because its delay from SCK is unknown.
// The sample strobe is delayed by the same two cycles, so the level that counts
// is still the one on the pin at the SCK edge.

module soc_spi #(
  parameter int unsigned NumCs = 1,  // chip selects, 1 to 8
  parameter type apb_req_t = soc_bus_pkg::soc_apb_req_t,
  parameter type apb_rsp_t = soc_bus_pkg::soc_apb_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  apb_req_t apb_req_i,
  output apb_rsp_t apb_rsp_o,

  output logic             sck_o,
  output logic [NumCs-1:0] cs_o,
  output logic             mosi_o,
  input  logic             miso_i,

  output logic irq_o
);
  import soc_spi_regs_pkg::*;

  localparam int unsigned RegAddrWidth = SOC_SPI_REGS_MIN_ADDR_WIDTH;
  localparam int unsigned MaxCs = 8;
  localparam int unsigned FifoDepth = 8;
  localparam int unsigned FifoCntWidth = $clog2(FifoDepth);
  localparam logic [MaxCs-1:0] CsMask = {MaxCs{1'b1}} >> (MaxCs - NumCs);
  // Bits that a chip select ID needs: none if there is only one.
  localparam logic [2:0] CsIdMask = 3'((32'd1 << $clog2(NumCs)) - 32'd1);

  localparam logic [1:0] CsModeHold = 2'd2;
  localparam logic [1:0] CsModeOff  = 2'd3;

  if (NumCs < 1 || NumCs > MaxCs) begin : gen_bad_num_cs
    $error("NumCs must be 1 to 8");
  end

  typedef enum logic [2:0] {
    StIdle,      // no chip select asserted, no frame
    StCsSetup,   // chip select asserted, waiting for delay0.cssck
    StFrame,     // SCK running
    StFrameGap,  // delay1.interxfr after a frame
    StHeld,      // chip select kept asserted, no frame
    StCsHold,    // delay0.sckcs before the chip select is released
    StCsGap      // delay1.intercs after the chip select is released
  } state_e;

  // One received bit on its way through the MISO synchronizer.
  typedef struct packed {
    logic       valid;
    logic       first;
    logic       last;
    logic       discard;
    logic [2:0] pos;     // bit position in the received byte
  } sample_t;

  spi__in_t  reg_in;
  spi__out_t reg_out;

  logic [2:0]       csid_q;
  logic [MaxCs-1:0] csdef_q;

  logic                    tx_push;
  logic                    tx_full;
  logic                    tx_empty;
  logic [FifoCntWidth-1:0] tx_usage;
  logic [7:0]              tx_data;
  logic                    rx_push;
  logic                    rx_pop;
  logic                    rx_full;
  logic                    rx_empty;
  logic [FifoCntWidth-1:0] rx_usage;
  logic [7:0]              rx_data;

  state_e state_q, state_d;
  logic   frame_start;  // take the next frame from the transmit FIFO
  logic   boundary;     // the next frame may start, or the chip select be released
  logic   cs_off;       // release the chip select

  // Time: clk_cnt_q counts one half SCK period, halves_q the ones that follow.
  logic [11:0] div_q;
  logic [11:0] clk_cnt_q, clk_cnt_d;
  logic [8:0]  halves_q, halves_d;
  logic        half_done;
  logic        phase_done;

  // Clock mode and format in use.
  logic       pha_q;
  logic       pol_q;
  logic       mode_current;
  logic [3:0] frame_bits;
  logic [3:0] bits_q;
  logic       lsb_first_q;
  logic       discard_q;
  logic       sck_q;
  logic [7:0] tx_shift_q;
  logic [7:0] tx_data_reversed;

  // Chip select in use, with the values it was asserted with.
  logic             cs_on_q, cs_on_d;
  logic [2:0]       cs_id_q, cs_id_d;
  logic             cs_level_q, cs_level_d;
  logic [4:0]       cs_cfg;
  logic [4:0]       cs_cfg_q;
  logic             cs_changed;
  logic             cs_changed_q;
  logic             cs_release;
  logic [NumCs-1:0] cs_q, cs_d;

  logic          miso_sync;
  logic [2:0]    bit_idx;
  sample_t       sample;
  sample_t [1:0] sample_q;
  logic [7:0]    rx_byte;
  logic [7:0]    rx_byte_q;

  // Registers

  soc_spi_regs i_regs (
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

  // Every external register answers in the cycle of its request. They occupy
  // byte lane 0, whose write strobe is any bit of wr_biten.
  always_comb begin
    reg_in.csid.rd_ack     = reg_out.csid.req && !reg_out.csid.req_is_wr;
    reg_in.csid.wr_ack     = reg_out.csid.req && reg_out.csid.req_is_wr;
    reg_in.csid.rd_data    = '0;
    reg_in.csid.rd_data.id = csid_q;

    reg_in.csdef.rd_ack       = reg_out.csdef.req && !reg_out.csdef.req_is_wr;
    reg_in.csdef.wr_ack       = reg_out.csdef.req && reg_out.csdef.req_is_wr;
    reg_in.csdef.rd_data      = '0;
    reg_in.csdef.rd_data.pins = csdef_q;

    reg_in.txdata.rd_ack       = reg_out.txdata.req && !reg_out.txdata.req_is_wr;
    reg_in.txdata.wr_ack       = reg_out.txdata.req && reg_out.txdata.req_is_wr;
    reg_in.txdata.rd_data      = '0;
    reg_in.txdata.rd_data.full = tx_full;

    reg_in.rxdata.rd_ack        = reg_out.rxdata.req && !reg_out.rxdata.req_is_wr;
    reg_in.rxdata.rd_data       = '0;
    reg_in.rxdata.rd_data.data  = rx_empty ? 8'h00 : rx_data;
    reg_in.rxdata.rd_data.empty = rx_empty;

    // A full FIFO has a usage of 0, with the full flag as the bit above it.
    reg_in.ip.txwm.next = {tx_full, tx_usage} < {1'b0, reg_out.txmark.txmark.value};
    reg_in.ip.rxwm.next = {rx_full, rx_usage} > {1'b0, reg_out.rxmark.rxmark.value};
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      csid_q  <= '0;
      csdef_q <= CsMask;
    end else begin
      if (reg_in.csid.wr_ack && reg_out.csid.wr_biten.id[0]) begin
        csid_q <= reg_out.csid.wr_data.id & CsIdMask;
      end
      if (reg_in.csdef.wr_ack && reg_out.csdef.wr_biten.pins[0]) begin
        csdef_q <= reg_out.csdef.wr_data.pins & CsMask;
      end
    end
  end

  assign irq_o = (reg_in.ip.txwm.next && reg_out.ie.txwm.value) ||
                 (reg_in.ip.rxwm.next && reg_out.ie.rxwm.value);

  // FIFOs

  assign tx_push = reg_in.txdata.wr_ack && reg_out.txdata.wr_biten.data[0] && !tx_full;
  assign rx_pop  = reg_in.rxdata.rd_ack && !rx_empty;

  fifo_v3 #(
    .DATA_WIDTH (8),
    .DEPTH      (FifoDepth)
  ) i_tx_fifo (
    .clk_i,
    .rst_ni,
    .flush_i    (1'b0),
    .testmode_i (1'b0),
    .full_o     (tx_full),
    .empty_o    (tx_empty),
    .usage_o    (tx_usage),
    .data_i     (reg_out.txdata.wr_data.data),
    .push_i     (tx_push),
    .data_o     (tx_data),
    .pop_i      (frame_start)
  );

  fifo_v3 #(
    .DATA_WIDTH (8),
    .DEPTH      (FifoDepth)
  ) i_rx_fifo (
    .clk_i,
    .rst_ni,
    .flush_i    (1'b0),
    .testmode_i (1'b0),
    .full_o     (rx_full),
    .empty_o    (rx_empty),
    .usage_o    (rx_usage),
    .data_i     (rx_byte),
    .push_i     (rx_push),
    .data_o     (rx_data),
    .pop_i      (rx_pop)
  );

  // Frame sequencer

  assign half_done  = clk_cnt_q == '0;
  assign phase_done = half_done && (halves_q == '0);

  // Last value of halves_q for a delay of so many SCK periods (not 0).
  function automatic logic [8:0] delay_halves(input logic [7:0] periods);
    return {periods, 1'b0} - 9'd1;
  endfunction

  assign frame_bits = (reg_out.fmt.len.value inside {[4'd1:4'd8]}) ? reg_out.fmt.len.value : 4'd8;

  assign mode_current = (pha_q == reg_out.sckmode.pha.value) &&
                        (pol_q == reg_out.sckmode.pol.value);

  // A chip select outside HOLD mode lasts one frame. In HOLD mode it ends when
  // software changes something about it, at any time since it was asserted.
  assign cs_cfg     = {reg_out.csmode.mode.value == CsModeHold, csid_q, csdef_q[csid_q]};
  assign cs_changed = cs_cfg != cs_cfg_q;
  assign cs_release = cs_changed || cs_changed_q || (reg_out.csmode.mode.value != CsModeHold);

  always_comb begin
    state_d     = state_q;
    halves_d    = halves_q;
    clk_cnt_d   = clk_cnt_q;
    cs_on_d     = cs_on_q;
    cs_id_d     = cs_id_q;
    cs_level_d  = cs_level_q;
    frame_start = 1'b0;
    boundary    = 1'b0;
    cs_off      = 1'b0;

    if (!half_done) begin
      clk_cnt_d = clk_cnt_q - 12'd1;
    end else if (halves_q != '0) begin
      clk_cnt_d = div_q;
      halves_d  = halves_q - 9'd1;
    end

    unique case (state_q)
      StIdle: begin
        // SCK has to be at its idle level before a chip select is asserted.
        if (!tx_empty && mode_current && (sck_q == pol_q)) begin
          if (reg_out.csmode.mode.value == CsModeOff) begin
            frame_start = 1'b1;
          end else begin
            cs_on_d    = 1'b1;
            cs_id_d    = csid_q;
            cs_level_d = !csdef_q[csid_q];
            if (reg_out.delay0.cssck.value == '0) begin
              frame_start = 1'b1;
            end else begin
              state_d  = StCsSetup;
              halves_d = delay_halves(reg_out.delay0.cssck.value);
            end
          end
        end
      end

      StCsSetup: frame_start = phase_done;

      StFrame: begin
        if (phase_done) begin
          if ((reg_out.delay1.interxfr.value != '0) &&
              (cs_on_q ? !cs_release : (reg_out.csmode.mode.value == CsModeOff))) begin
            state_d  = StFrameGap;
            halves_d = delay_halves(reg_out.delay1.interxfr.value);
          end else begin
            boundary = 1'b1;
          end
        end
      end

      StFrameGap: boundary = phase_done;

      StHeld: boundary = 1'b1;

      StCsHold: cs_off = phase_done;

      StCsGap: begin
        if (phase_done) state_d = StIdle;
      end

      default: state_d = StIdle;
    endcase

    if (boundary) begin
      if (cs_on_q && cs_release) begin
        if (reg_out.delay0.sckcs.value == '0) begin
          cs_off = 1'b1;
        end else begin
          state_d  = StCsHold;
          halves_d = delay_halves(reg_out.delay0.sckcs.value);
        end
      end else if (cs_on_q) begin
        frame_start = !tx_empty;
        state_d     = StHeld;
      end else begin
        frame_start = !tx_empty && mode_current && (reg_out.csmode.mode.value == CsModeOff);
        state_d     = StIdle;
      end
    end

    if (cs_off) begin
      cs_on_d = 1'b0;
      if (reg_out.delay1.intercs.value == '0) begin
        state_d = StIdle;
      end else begin
        state_d  = StCsGap;
        halves_d = delay_halves(reg_out.delay1.intercs.value);
      end
    end

    if (frame_start) begin
      state_d  = StFrame;
      halves_d = {4'b0, frame_bits, 1'b0} - 9'd1;
    end

    if (frame_start || (state_d != state_q)) begin
      clk_cnt_d = reg_out.sckdiv.div.value;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q      <= StIdle;
      halves_q     <= '0;
      clk_cnt_q    <= '0;
      div_q        <= '0;
      pha_q        <= 1'b0;
      pol_q        <= 1'b0;
      bits_q       <= '0;
      lsb_first_q  <= 1'b0;
      discard_q    <= 1'b0;
      cs_on_q      <= 1'b0;
      cs_id_q      <= '0;
      cs_level_q   <= 1'b0;
      cs_cfg_q     <= '0;
      cs_changed_q <= 1'b0;
    end else begin
      state_q      <= state_d;
      halves_q     <= halves_d;
      clk_cnt_q    <= clk_cnt_d;
      cs_on_q      <= cs_on_d;
      cs_id_q      <= cs_id_d;
      cs_level_q   <= cs_level_d;
      cs_cfg_q     <= cs_cfg;
      cs_changed_q <= cs_on_q && cs_on_d && (cs_changed_q || cs_changed);
      if (frame_start || (state_d != state_q)) begin
        div_q <= reg_out.sckdiv.div.value;
      end
      if (state_q inside {StIdle, StCsGap}) begin
        pha_q <= reg_out.sckmode.pha.value;
        pol_q <= reg_out.sckmode.pol.value;
      end
      if (frame_start) begin
        bits_q      <= frame_bits;
        lsb_first_q <= reg_out.fmt.endian.value;
        discard_q   <= reg_out.fmt.dir.value;
      end
    end
  end

  // Pins

  always_comb begin
    for (int unsigned i = 0; i < NumCs; i++) begin
      cs_d[i] = (cs_on_d && (cs_id_d == 3'(i))) ? cs_level_d : csdef_q[i];
    end
  end

  for (genvar i = 0; i < 8; i++) begin : gen_reverse
    assign tx_data_reversed[i] = tx_data[7-i];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sck_q      <= 1'b0;
      cs_q       <= '1;
      tx_shift_q <= '0;
    end else begin
      // halves_d counts down from an odd number: its bit 0 is 1 in even halves.
      sck_q <= pol_q ^ ((state_d == StFrame) && (halves_d[0] == pha_q));
      cs_q  <= cs_d;
      if (frame_start) begin
        tx_shift_q <= reg_out.fmt.endian.value ? tx_data_reversed : tx_data;
      end else if ((state_q == StFrame) && half_done && !halves_q[0] && (halves_q != '0)) begin
        tx_shift_q <= tx_shift_q << 1;
      end
    end
  end

  assign sck_o  = sck_q;
  assign cs_o   = cs_q;
  assign mosi_o = tx_shift_q[7];

  // Receive path

  assign bit_idx = 3'(bits_q - 4'd1) - halves_q[3:1];

  assign sample = '{
    valid:   (state_q == StFrame) && half_done && halves_q[0],
    first:   bit_idx == '0,
    last:    halves_q[3:1] == '0,
    discard: discard_q,
    pos:     lsb_first_q ? bit_idx : ~bit_idx
  };

  sync #(
    .STAGES (2)
  ) i_miso_sync (
    .clk_i,
    .rst_ni,
    .serial_i (miso_i),
    .serial_o (miso_sync)
  );

  always_comb begin
    rx_byte = sample_q[1].first ? '0 : rx_byte_q;
    rx_byte[sample_q[1].pos] = miso_sync;
  end

  assign rx_push = sample_q[1].valid && sample_q[1].last && !sample_q[1].discard && !rx_full;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sample_q  <= '0;
      rx_byte_q <= '0;
    end else begin
      sample_q <= {sample_q[0], sample};
      if (sample_q[1].valid) rx_byte_q <= rx_byte;
    end
  end
endmodule
