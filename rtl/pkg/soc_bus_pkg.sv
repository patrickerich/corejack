// SPDX-License-Identifier: Apache-2.0
//
`include "axi/typedef.svh"
`include "apb/typedef.svh"
`include "obi/typedef.svh"
`include "register_interface/typedef.svh"

package soc_bus_pkg;
  localparam int unsigned AxiAddrWidth = 48;
  localparam int unsigned AxiDataWidth = 64;
  localparam int unsigned AxiIdWidth   = 4;
  // Number of AXI initiators entering the system crossbar (core instruction,
  // core data, debug SBA; the iDMA is not an xbar initiator - it has dedicated
  // soc_mem_ss ports). The fabric `axi_xbar` prepends the slave-port index to
  // the AXI ID, so its master ports carry a wider ID; this is the single
  // source for that width. Keep in sync with `soc_top` CoreAxiPorts.
  localparam int unsigned AxiNumInitiators = 3;
  localparam int unsigned AxiMstIdWidth    = AxiIdWidth + $clog2(AxiNumInitiators);
  localparam int unsigned ApbAddrWidth = 32;
  localparam int unsigned ApbDataWidth = 32;
  localparam int unsigned ApbStrbWidth = ApbDataWidth / 8;
  // Wide enough for the largest register window behind a soc_axi_to_reg
  // adapter: the PLIC's standard layout places claim/complete at +0x200004
  // inside a 4 MiB window, so offsets need 24 bits (CLINT and the iDMA
  // window decode only their low bits and are unaffected).
  localparam int unsigned RegAddrWidth = 24;
  localparam int unsigned RegDataWidth = 32;
  localparam int unsigned RegStrbWidth = RegDataWidth / 8;

  typedef logic [AxiAddrWidth-1:0] axi_addr_t;
  typedef logic [AxiDataWidth-1:0] axi_data_t;
  typedef logic [AxiIdWidth-1:0]   axi_id_t;
  typedef logic [AxiMstIdWidth-1:0] axi_mst_id_t;
  typedef logic [AxiDataWidth/8-1:0] axi_strb_t;
  typedef logic [0:0] axi_user_t;

  // Reject a read that would touch a side-effect register as part of a
  // different access. The mask follows the peripheral's address decode.
  // An all-ones word_offset cannot match a word-aligned address.
  function automatic logic invalid_word_read(
    input logic [31:0] offset,
    input axi_pkg::size_t size,
    input logic [31:0] word_offset,
    input logic [31:0] mask
  );
    logic [31:0] first_word;
    first_word = offset & 32'hffff_fffc;
    return (((first_word & mask) == word_offset) ||
            ((size == 3'd3) && (((first_word | 32'd4) & mask) == word_offset))) &&
           ((size != 3'd2) || (offset[1:0] != 2'b00));
  endfunction

  // axi_xbar address rule at the fabric's address width. axi_pkg only offers
  // 32- and 64-bit rules, and common_cells' addr_decode_dync asserts that the
  // rule width matches the address it decodes.
  typedef struct packed {
    int unsigned idx;
    axi_addr_t   start_addr;
    axi_addr_t   end_addr;
  } xbar_rule_t;

  // Initiator/slave-side fabric types (core instruction, core data, debug SBA).
  `AXI_TYPEDEF_ALL(soc_axi, axi_addr_t, axi_id_t, axi_data_t, axi_strb_t, axi_user_t)

  // Crossbar master-side fabric types: identical except for the wider ID the
  // `axi_xbar` produces (`AxiIdWidth + $clog2(AxiNumInitiators)`). Used on the
  // xbar master ports and the target adapters behind them.
  `AXI_TYPEDEF_ALL(soc_axi_mst, axi_addr_t, axi_mst_id_t, axi_data_t, axi_strb_t, axi_user_t)

  `OBI_TYPEDEF_MINIMAL_A_OPTIONAL(soc_obi_a_optional_t)
  `OBI_TYPEDEF_A_CHAN_T(soc_obi_a_chan_t, AxiAddrWidth, AxiDataWidth, AxiIdWidth,
                        soc_obi_a_optional_t)
  `OBI_TYPEDEF_REQ_T(soc_obi_req_t, soc_obi_a_chan_t)
  `OBI_TYPEDEF_MINIMAL_R_OPTIONAL(soc_obi_r_optional_t)
  `OBI_TYPEDEF_R_CHAN_T(soc_obi_r_chan_t, AxiDataWidth, AxiIdWidth, soc_obi_r_optional_t)
  `OBI_TYPEDEF_RSP_T(soc_obi_rsp_t, soc_obi_r_chan_t)

  typedef logic [ApbAddrWidth-1:0] apb_addr_t;
  typedef logic [ApbDataWidth-1:0] apb_data_t;
  typedef logic [ApbStrbWidth-1:0] apb_strb_t;
  `APB_TYPEDEF_ALL(soc_apb, apb_addr_t, apb_data_t, apb_strb_t)

  typedef logic [RegAddrWidth-1:0] reg_addr_t;
  typedef logic [RegDataWidth-1:0] reg_data_t;
  typedef logic [RegStrbWidth-1:0] reg_strb_t;
  `REG_BUS_TYPEDEF_ALL(soc_reg, reg_addr_t, reg_data_t, reg_strb_t)
endpackage
