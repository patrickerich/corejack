// SPDX-License-Identifier: Apache-2.0
//
package platform_pkg;

  typedef enum int unsigned {
    CoreIbex = 0,
    CoreCv32e40p = 1,
    CoreCv32e40x = 2,
    CoreCv32e40s = 3,
    CoreCva6 = 4,
    CoreServ = 5,
    CorePicorv32 = 6,
    CoreCvw = 7,
    CoreVeerEl2 = 8
  } core_type_e;

  // The block in the accelerator socket, see corejack_accel_region.
  typedef enum int unsigned {
    AccelNone = 0,
    AccelCrc = 1
  } accel_type_e;

  typedef enum logic [1:0] {
    MapLinear,
    MapInterleaved,
    MapBlockInterleaved,
    MapCustom
  } mem_map_mode_e;

  typedef enum logic [1:0] {
    MemTechBehavioral,
    MemTechXilinxBram,
    MemTechFoundry
  } mem_tech_e;

  typedef enum logic [1:0] {
    IcAxiFlat,
    IcAxiHierarchical,
    IcObiSimple
  } interconnect_e;

endpackage
