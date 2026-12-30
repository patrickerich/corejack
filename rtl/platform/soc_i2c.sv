// SPDX-License-Identifier: Apache-2.0
//
// I2C controller, register-compatible with the OpenCores I2C controller.
// rdl/platform/i2c.rdl describes every register; the bus interface, address
// decode and plain registers are generated from it. This module holds the rest:
// the input filters, the bus monitor and the sequencer.
//
// Time runs in phases of (prescaler + 1) clock cycles, five per bit: SCL is low
// for three and high for two. SDA changes after the first low phase. The high
// time starts when SCL is seen high, so a target may stretch the clock. It ends
// early when SCL falls, so the clock follows a second controller.
//
// Both lines are open-drain: a pad pulls its line low while *_oe_o is set and
// leaves it to the pull-up resistor otherwise.

module soc_i2c #(
  parameter type apb_req_t = soc_bus_pkg::soc_apb_req_t,
  parameter type apb_rsp_t = soc_bus_pkg::soc_apb_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  apb_req_t apb_req_i,
  output apb_rsp_t apb_rsp_o,

  input  logic scl_i,
  output logic scl_oe_o,
  input  logic sda_i,
  output logic sda_oe_o,

  output logic irq_o
);
  import soc_i2c_regs_pkg::*;

  localparam int unsigned RegAddrWidth = SOC_I2C_REGS_MIN_ADDR_WIDTH;
  localparam int unsigned PrescaleWidth = 16;
  // A line passes its filter within two of the shortest phases.
  localparam logic [PrescaleWidth-1:0] MinPrescale = 16'd3;
  localparam logic [3:0] AckBit = 4'd8;  // follows the data bits 0 to 7

  typedef enum logic [2:0] {
    StIdle,     // no command, or a new one to look at
    StFree,     // waiting for a free bus before the first START
    StLow,      // SCL low
    StRise,     // SCL released, waiting until it is high
    StHigh,     // SCL high
    StHold,     // START sent, SCL still high
    StRelease   // SDA released for the STOP, waiting until it is high
  } state_e;

  // What the current SCL pulse is for.
  typedef enum logic [1:0] {
    OpBit,
    OpStart,  // repeated START
    OpStop
  } op_e;

  i2c__in_t  reg_in;
  i2c__out_t reg_out;

  logic [PrescaleWidth-1:0] prescale;
  logic                     enable;

  // Input filters.
  logic [PrescaleWidth-5:0] sample_cnt_q;
  logic                     sample;
  logic                     scl_sync, sda_sync;
  logic [1:0]               scl_hist_q, sda_hist_q;
  logic                     scl_q, sda_q;            // filtered lines
  logic                     scl_prev_q, sda_prev_q;  // one cycle earlier
  logic                     bus_start, bus_stop;     // conditions on the bus

  // Command.
  logic cmd_write;  // the command register is written
  logic cmd_new;    // a command to carry out
  logic stop_late;  // a stop written during another command
  logic cmd_start_q, cmd_start_d;
  logic cmd_byte_q, cmd_byte_d;
  logic cmd_stop_q, cmd_stop_d;
  logic read_q;
  logic read_nack_q;

  // Status.
  logic interrupt_q, interrupt_d;
  logic in_progress_q, in_progress_d;
  logic arb_lost_q, arb_lost_d;
  logic busy_q, busy_d;
  logic nack_q, nack_d;

  // Sequencer.
  state_e                   state_q, state_d;
  op_e                      op_q, op_d;
  logic                     owner_q, owner_d;  // from START to STOP
  logic [PrescaleWidth-1:0] cycle_cnt_q, cycle_cnt_d;
  logic [1:0]               phase_cnt_q, phase_cnt_d;
  logic                     timer_restart;
  logic                     phase_done;
  logic                     timer_done;
  logic [3:0]               bit_cnt_q, bit_cnt_d;
  logic [7:0]               shift_q, shift_d;
  logic                     bit_q, bit_d;  // SDA while SCL was high
  logic                     sda_out;       // level for the next SCL pulse
  logic                     sda_checked;   // nothing else may pull SDA low
  logic                     scl_oe_q, scl_oe_d;
  logic                     sda_oe_q, sda_oe_d;
  logic                     next_step;
  logic                     finish;
  logic                     lost;

  // Registers

  soc_i2c_regs i_regs (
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

  // The command register occupies byte lane 0, whose write strobe is any bit of
  // wr_biten, and answers in the cycle of its request.
  assign cmd_write = reg_out.command.req && reg_out.command.req_is_wr &&
                     reg_out.command.wr_biten.start;

  assign reg_in.command.wr_ack = reg_out.command.req && reg_out.command.req_is_wr;

  assign reg_in.rxdata.data.next             = shift_q;
  assign reg_in.status.interrupt.next        = interrupt_q;
  assign reg_in.status.in_progress.next      = in_progress_q;
  assign reg_in.status.arbitration_lost.next = arb_lost_q;
  assign reg_in.status.busy.next             = busy_q;
  assign reg_in.status.nack.next             = nack_q;

  assign enable = reg_out.control.enable.value;
  assign irq_o  = interrupt_q && reg_out.control.interrupt_enable.value;

  always_comb begin
    prescale = {reg_out.prescale_high.prescale.value, reg_out.prescale_low.prescale.value};
    if (prescale < MinPrescale) prescale = MinPrescale;
  end

  // Input filters
  //
  // A line has to have the same level in three samples. The sample interval is
  // 1/16 of a phase, rounded up, so that at 400 kHz pulses of up to 50 ns are
  // removed at any clock frequency. While the controller is disabled, every cycle
  // is a sample: the filters then show the lines before it is enabled, and a line
  // that was low already does not look like a START.

  sync #(
    .STAGES     (2),
    .ResetValue (1'b1)
  ) i_scl_sync (
    .clk_i,
    .rst_ni,
    .serial_i (scl_i),
    .serial_o (scl_sync)
  );

  sync #(
    .STAGES     (2),
    .ResetValue (1'b1)
  ) i_sda_sync (
    .clk_i,
    .rst_ni,
    .serial_i (sda_i),
    .serial_o (sda_sync)
  );

  assign sample = !enable || (sample_cnt_q >= prescale[PrescaleWidth-1:4]);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sample_cnt_q <= '0;
      scl_hist_q   <= '1;
      sda_hist_q   <= '1;
      scl_q        <= 1'b1;
      sda_q        <= 1'b1;
      scl_prev_q   <= 1'b1;
      sda_prev_q   <= 1'b1;
    end else begin
      sample_cnt_q <= sample ? '0 : sample_cnt_q + 12'd1;
      scl_prev_q   <= scl_q;
      sda_prev_q   <= sda_q;
      if (sample) begin
        scl_hist_q <= {scl_hist_q[0], scl_sync};
        sda_hist_q <= {sda_hist_q[0], sda_sync};
        if (scl_hist_q == {2{scl_sync}}) scl_q <= scl_sync;
        if (sda_hist_q == {2{sda_sync}}) sda_q <= sda_sync;
      end
    end
  end

  assign bus_start = scl_q && scl_prev_q && !sda_q && sda_prev_q;
  assign bus_stop  = scl_q && scl_prev_q && sda_q && !sda_prev_q;

  // Commands

  assign cmd_new   = cmd_write && enable && !in_progress_q &&
                     (reg_out.command.wr_data.start || reg_out.command.wr_data.stop ||
                      reg_out.command.wr_data.read || reg_out.command.wr_data.write);
  assign stop_late = cmd_write && in_progress_q && reg_out.command.wr_data.stop;

  // Sequencer

  assign phase_done = cycle_cnt_q == '0;
  assign timer_done = phase_done && (phase_cnt_q == '0);

  always_comb begin
    unique case (op_q)
      OpStart: sda_out = 1'b1;
      OpStop:  sda_out = 1'b0;
      default: begin
        if (bit_cnt_q == AckBit) begin
          sda_out = !read_q || read_nack_q;
        end else begin
          sda_out = read_q || shift_q[7];
        end
      end
    endcase
  end

  assign sda_checked = sda_out && ((op_q == OpStart) || (read_q == (bit_cnt_q == AckBit)));

  always_comb begin
    state_d       = state_q;
    op_d          = op_q;
    owner_d       = owner_q;
    bit_cnt_d     = bit_cnt_q;
    shift_d       = shift_q;
    bit_d         = bit_q;
    scl_oe_d      = scl_oe_q;
    sda_oe_d      = sda_oe_q;
    cmd_start_d   = cmd_start_q;
    cmd_byte_d    = cmd_byte_q;
    cmd_stop_d    = cmd_stop_q || stop_late;
    interrupt_d   = interrupt_q && !(cmd_write && reg_out.command.wr_data.clear_interrupt);
    in_progress_d = in_progress_q;
    arb_lost_d    = arb_lost_q;
    nack_d        = nack_q;
    busy_d        = (busy_q || bus_start) && !bus_stop;
    timer_restart = 1'b0;
    next_step     = 1'b0;
    finish        = 1'b0;
    lost          = 1'b0;

    unique case (state_q)
      StIdle: next_step = in_progress_q;

      StFree: begin
        timer_restart = busy_q || !scl_q || !sda_q;
        if (stop_late) begin
          finish = 1'b1;
        end else if (timer_done && !timer_restart) begin
          state_d  = StHold;
          owner_d  = 1'b1;
          sda_oe_d = 1'b1;
        end
      end

      StLow: begin
        if (phase_done && (phase_cnt_q == 2'd2)) sda_oe_d = !sda_out;
        if (timer_done) begin
          state_d  = StRise;
          scl_oe_d = 1'b0;
        end
      end

      StRise: if (scl_q) state_d = StHigh;

      StHigh: begin
        if (scl_q && (phase_cnt_q == 2'd1)) bit_d = sda_q;
        if (sda_checked && !sda_q) begin
          lost = 1'b1;
        end else if (op_q == OpBit) begin
          if (bus_start || bus_stop) begin
            lost = 1'b1;
          end else if (timer_done || !scl_q) begin
            if (bit_cnt_q == AckBit) begin
              if (!read_q) nack_d = bit_q;
              cmd_byte_d = 1'b0;
              next_step  = 1'b1;
            end else begin
              shift_d   = {shift_q[6:0], bit_q};
              bit_cnt_d = bit_cnt_q + 4'd1;
              state_d   = StLow;
            end
            scl_oe_d = 1'b1;
          end
        end else if (!scl_q) begin
          lost = 1'b1;
        end else if (timer_done) begin
          state_d  = (op_q == OpStart) ? StHold : StRelease;
          sda_oe_d = op_q == OpStart;
        end
      end

      StHold: begin
        if (timer_done || !scl_q) begin
          scl_oe_d    = 1'b1;
          cmd_start_d = 1'b0;
          next_step   = 1'b1;
        end
      end

      StRelease: begin
        if (scl_q && sda_q) begin
          owner_d = 1'b0;
          finish  = 1'b1;
        end else if (timer_done || !scl_q) begin
          lost = 1'b1;
        end
      end

      default: state_d = StIdle;
    endcase

    if (next_step) begin
      bit_cnt_d = '0;
      if (cmd_start_d) begin
        state_d = owner_q ? StLow : StFree;
        op_d    = OpStart;
      end else if (cmd_byte_d) begin
        // Only a read may take the bus without a START, to free a stuck target.
        if (owner_q || (read_q && !busy_q && !arb_lost_q)) begin
          state_d  = StLow;
          op_d     = OpBit;
          owner_d  = 1'b1;
          scl_oe_d = 1'b1;
        end else begin
          lost = 1'b1;
        end
      end else if (cmd_stop_d && owner_q) begin
        state_d = StLow;
        op_d    = OpStop;
      end else begin
        finish = 1'b1;
      end
    end

    if (lost) begin
      arb_lost_d = 1'b1;
      owner_d    = 1'b0;
      scl_oe_d   = 1'b0;
      sda_oe_d   = 1'b0;
      finish     = 1'b1;
    end

    if (finish) begin
      state_d       = StIdle;
      cmd_start_d   = 1'b0;
      cmd_byte_d    = 1'b0;
      cmd_stop_d    = 1'b0;
      in_progress_d = 1'b0;
      interrupt_d   = 1'b1;
    end

    if (cmd_new) begin
      cmd_start_d   = reg_out.command.wr_data.start;
      cmd_byte_d    = reg_out.command.wr_data.read || reg_out.command.wr_data.write;
      cmd_stop_d    = reg_out.command.wr_data.stop;
      in_progress_d = 1'b1;
      if (reg_out.command.wr_data.write) shift_d = reg_out.txdata.data.value;
      if (reg_out.command.wr_data.start) arb_lost_d = 1'b0;
    end

    if (!enable) begin
      state_d       = StIdle;
      owner_d       = 1'b0;
      scl_oe_d      = 1'b0;
      sda_oe_d      = 1'b0;
      cmd_start_d   = 1'b0;
      cmd_byte_d    = 1'b0;
      cmd_stop_d    = 1'b0;
      in_progress_d = 1'b0;
      arb_lost_d    = 1'b0;
      busy_d        = 1'b0;
    end

    // Timer: three phases, or two while SCL is high for a bit or before a STOP.
    phase_cnt_d = phase_cnt_q;
    cycle_cnt_d = cycle_cnt_q - 16'd1;
    if (timer_restart || (state_d != state_q)) begin
      phase_cnt_d = ((state_d inside {StFree, StLow, StHold, StRelease}) ||
                     ((state_d == StHigh) && (op_q == OpStart))) ? 2'd2 : 2'd1;
      cycle_cnt_d = prescale;
    end else if (phase_done) begin
      phase_cnt_d = phase_cnt_q - 2'd1;
      cycle_cnt_d = prescale;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q       <= StIdle;
      op_q          <= OpBit;
      owner_q       <= 1'b0;
      cycle_cnt_q   <= '0;
      phase_cnt_q   <= '0;
      bit_cnt_q     <= '0;
      shift_q       <= '0;
      bit_q         <= 1'b0;
      scl_oe_q      <= 1'b0;
      sda_oe_q      <= 1'b0;
      cmd_start_q   <= 1'b0;
      cmd_byte_q    <= 1'b0;
      cmd_stop_q    <= 1'b0;
      read_q        <= 1'b0;
      read_nack_q   <= 1'b0;
      interrupt_q   <= 1'b0;
      in_progress_q <= 1'b0;
      arb_lost_q    <= 1'b0;
      busy_q        <= 1'b0;
      nack_q        <= 1'b0;
    end else begin
      state_q       <= state_d;
      op_q          <= op_d;
      owner_q       <= owner_d;
      cycle_cnt_q   <= cycle_cnt_d;
      phase_cnt_q   <= phase_cnt_d;
      bit_cnt_q     <= bit_cnt_d;
      shift_q       <= shift_d;
      bit_q         <= bit_d;
      scl_oe_q      <= scl_oe_d;
      sda_oe_q      <= sda_oe_d;
      cmd_start_q   <= cmd_start_d;
      cmd_byte_q    <= cmd_byte_d;
      cmd_stop_q    <= cmd_stop_d;
      interrupt_q   <= interrupt_d;
      in_progress_q <= in_progress_d;
      arb_lost_q    <= arb_lost_d;
      busy_q        <= busy_d;
      nack_q        <= nack_d;
      if (cmd_new) begin
        read_q      <= reg_out.command.wr_data.read;
        read_nack_q <= reg_out.command.wr_data.nack;
      end
    end
  end

  assign scl_oe_o = scl_oe_q;
  assign sda_oe_o = sda_oe_q;
endmodule
