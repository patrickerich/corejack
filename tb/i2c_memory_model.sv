// SPDX-License-Identifier: Apache-2.0
//
// I2C memory for the software simulation (sw/c/i2c_smoke): 16 bytes that start
// as 0. A write transfer first sends the address within the memory. A read
// continues from the last address. It does not stretch the clock.

module i2c_memory_model #(
  parameter logic [6:0] Address = 7'h50
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  logic scl_i,
  input  logic sda_i,
  output logic sda_oe_o
);
  typedef enum logic [1:0] {
    StIdle,
    StAddress,
    StWrite,
    StRead
  } state_e;

  state_e          state_q;
  logic            scl_q, sda_q;
  logic      [3:0] bit_cnt_q;      // SCL pulses since the start of the byte
  logic      [7:0] shift_q;
  logic            pointer_set_q;
  logic      [3:0] pointer_q;
  logic [15:0][7:0] mem_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q       <= StIdle;
      scl_q         <= 1'b1;
      sda_q         <= 1'b1;
      bit_cnt_q     <= '0;
      shift_q       <= '0;
      pointer_set_q <= 1'b0;
      pointer_q     <= '0;
      mem_q         <= '0;
      sda_oe_o      <= 1'b0;
    end else begin
      scl_q <= scl_i;
      sda_q <= sda_i;
      if (scl_i && scl_q && (sda_i != sda_q)) begin
        // START or STOP.
        state_q       <= sda_i ? StIdle : StAddress;
        bit_cnt_q     <= '0;
        pointer_set_q <= 1'b0;
        sda_oe_o      <= 1'b0;
      end else if (scl_i && !scl_q) begin
        bit_cnt_q <= bit_cnt_q + 4'd1;
        if (bit_cnt_q < 4'd8) begin
          shift_q <= {shift_q[6:0], sda_i};
        end else if ((state_q == StRead) && sda_i) begin
          state_q <= StIdle;  // the controller wants no more bytes
        end
      end else if (!scl_i && scl_q && (state_q != StIdle)) begin
        if (bit_cnt_q == 4'd9) bit_cnt_q <= '0;
        unique case (state_q)
          StAddress: begin
            sda_oe_o <= (bit_cnt_q == 4'd8) && (shift_q[7:1] == Address);
            if ((bit_cnt_q == 4'd8) && (shift_q[7:1] != Address)) state_q <= StIdle;
            if (bit_cnt_q == 4'd9) begin
              state_q <= shift_q[0] ? StRead : StWrite;
              if (shift_q[0]) sda_oe_o <= !mem_q[pointer_q][7];
            end
          end
          StWrite: begin
            sda_oe_o <= bit_cnt_q == 4'd8;
            if (bit_cnt_q == 4'd8) begin
              pointer_set_q <= 1'b1;
              pointer_q     <= pointer_set_q ? pointer_q + 4'd1 : shift_q[3:0];
              if (pointer_set_q) mem_q[pointer_q] <= shift_q;
            end
          end
          default: begin  // StRead
            if (bit_cnt_q < 4'd8) begin
              sda_oe_o <= !mem_q[pointer_q][3'd7 - bit_cnt_q[2:0]];
            end else begin
              sda_oe_o <= (bit_cnt_q == 4'd9) && !mem_q[pointer_q][7];
            end
            if (bit_cnt_q == 4'd8) pointer_q <= pointer_q + 4'd1;
          end
        endcase
      end
    end
  end
endmodule
