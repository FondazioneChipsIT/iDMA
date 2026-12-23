// Copyright 2023 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// Authors:
// - Michael Rogenmoser <michaero@iis.ee.ethz.ch>
// - Thomas Benz <tbenz@iis.ee.ethz.ch>

<%
    # Config-bus port of the frontend (idma.mk IDMA_REG_CPUIF). The PeakRDL register block is always
    # generated with the passthrough CPUIF; the bus glue below adapts it to the selected port.
    # See src/frontend/reg/README.md for the protocol details.
    if cpuif not in ('reg', 'obi'):
        raise Exception("idma_reg.sv.tpl: unsupported config bus '%s' (reg or obi)" % cpuif)
    pkg = 'idma_%s_reg_pkg' % identifier
%>\
/// Description: Register-based front-end for iDMA
module idma_${identifier} #(
  /// Number of configuration register ports
  parameter int unsigned NumRegs        = 32'd1,
  /// Number of streams (max ${pkg}::NumStreamRegs)
  parameter int unsigned NumStreams     = 32'd1,
  /// Width of the transfer id (max 32-bit)
  parameter int unsigned IdCounterWidth = 32'd32,
  /// Dependent parameter: Stream Idx
  parameter int unsigned StreamWidth    = cf_math_pkg::idx_width(NumStreams),
% if cpuif == 'reg':
  /// Register_interface request type
  parameter type         reg_req_t      = logic,
  /// Register_interface response type
  parameter type         reg_rsp_t      = logic,
% else:
  /// OBI request type (OBI default configuration: no rready, the response is always accepted)
  parameter type         obi_req_t      = logic,
  /// OBI response type
  parameter type         obi_rsp_t      = logic,
% endif
  /// DMA 1d or ND burst request type
  parameter type         dma_req_t      = logic,
  /// Dependent type for IdCounterWidth
  parameter type         cnt_width_t    = logic [IdCounterWidth-1:0],
  /// Dependent type for StreamWidth
  parameter type         stream_t       = logic [StreamWidth-1:0],
  /// Width of the User field
  parameter int unsigned UserWidth      = 32'd32
) (
  input  logic clk_i,
  input  logic rst_ni,
% if cpuif == 'reg':
  /// Register interface control slave
  input  reg_req_t [NumRegs-1:0] dma_ctrl_req_i,
  output reg_rsp_t [NumRegs-1:0] dma_ctrl_rsp_o,
% else:
  /// OBI control slave
  input  obi_req_t [NumRegs-1:0] dma_ctrl_req_i,
  output obi_rsp_t [NumRegs-1:0] dma_ctrl_rsp_o,
% endif
  /// Request signals
  output dma_req_t   dma_req_o,
  output logic       req_valid_o,
  input  logic       req_ready_i,
  input  cnt_width_t next_id_i,
  output stream_t    stream_idx_o,
  /// Status signals
  input  cnt_width_t           [NumStreams-1:0] done_id_i,
  input  idma_pkg::idma_busy_t [NumStreams-1:0] busy_i,
  input  logic                 [NumStreams-1:0] midend_busy_i
);

  /// Number of status/next_id/done_id register slots in the map (RDL parameter NumStreamRegs,
  /// idma.mk IDMA_REG_NUM_STREAMS). Kept small (2) to avoid unused registers in the instances.
  localparam int unsigned MaxNumStreams = ${pkg}::NumStreamRegs;
  /// Address width of the register block
  localparam int unsigned RegAddrWidth  = ${pkg}::IDMA_${identifier.upper()}_REG_TOP_MIN_ADDR_WIDTH;

  if (NumStreams > MaxNumStreams) begin : gen_num_streams_check
    $fatal(1, "idma_${identifier}: NumStreams (%0d) exceeds the register slots (%0d)",
           NumStreams, MaxNumStreams);
  end

  // register connections
  ${pkg}::idma_reg__out_t dma_reg2hw [NumRegs-1:0];
  ${pkg}::idma_reg__in_t  dma_hw2reg [NumRegs-1:0];

  // arbitration
  dma_req_t [NumRegs-1:0] arb_dma_req;
  logic     [NumRegs-1:0] arb_valid;
  logic     [NumRegs-1:0] arb_ready;
  stream_t  [NumRegs-1:0] arb_stream;
  logic [cf_math_pkg::idx_width(NumRegs)-1:0] arb_idx;

  // stream of the launch currently offered by the arbiter
  assign stream_idx_o = arb_stream[arb_idx];

  // generate the registers
  for (genvar i = 0; i < NumRegs; i++) begin : gen_core_regs

    // ------------------------------------------------------------------------------------------
    // Config bus <-> PeakRDL passthrough CPUIF
    // ------------------------------------------------------------------------------------------
    // The block takes a single-cycle request strobe and acknowledges it in the same cycle, except
    // for an external register (next_id while a launch waits for the arbiter): then the ack comes
    // later and the block stalls. A bus request is held by the master until it is acknowledged, so
    // it is presented to the block once and marked outstanding until its ack.
    logic                    cpuif_req;
    logic                    cpuif_req_is_wr;
    logic [RegAddrWidth-1:0] cpuif_addr;
    logic [31:0]             cpuif_wr_data;
    logic [31:0]             cpuif_wr_biten;
    logic                    cpuif_rd_ack;
    logic                    cpuif_rd_err;
    logic [31:0]             cpuif_rd_data;
    logic                    cpuif_wr_ack;
    logic                    cpuif_wr_err;
    logic                    cpuif_ack;
    logic                    bus_req;
    logic                    outstanding_q;

    assign cpuif_ack = cpuif_rd_ack | cpuif_wr_ack;
    assign cpuif_req = bus_req & ~outstanding_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin : proc_outstanding
      if (!rst_ni) begin
        outstanding_q <= 1'b0;
      end else if (cpuif_ack) begin
        outstanding_q <= 1'b0;
      end else if (cpuif_req) begin
        outstanding_q <= 1'b1;
      end
    end

% if cpuif == 'reg':
    // register_interface: valid/ready, the response is returned in the ready cycle
    assign bus_req         = dma_ctrl_req_i[i].valid;
    assign cpuif_req_is_wr = dma_ctrl_req_i[i].write;
    assign cpuif_addr      = dma_ctrl_req_i[i].addr[RegAddrWidth-1:0];
    assign cpuif_wr_data   = dma_ctrl_req_i[i].wdata;
    for (genvar b = 0; b < 4; b++) begin : gen_biten
      assign cpuif_wr_biten[8*b+:8] = {8{dma_ctrl_req_i[i].wstrb[b]}};
    end

    always_comb begin : proc_reg_rsp
      dma_ctrl_rsp_o[i]       = '0;
      dma_ctrl_rsp_o[i].ready = cpuif_ack;
      dma_ctrl_rsp_o[i].rdata = cpuif_rd_data;
      dma_ctrl_rsp_o[i].error = cpuif_rd_err | cpuif_wr_err;
    end
% else:
    // OBI: the request is granted in the cycle the block acknowledges it, the response follows in
    // the next cycle (registered)
    logic                                        rvalid_q;
    logic [31:0]                                 rdata_q;
    logic                                        err_q;
    logic [$bits(dma_ctrl_req_i[i].a.aid)-1:0]   rid_q;

    assign bus_req         = dma_ctrl_req_i[i].req;
    assign cpuif_req_is_wr = dma_ctrl_req_i[i].a.we;
    assign cpuif_addr      = {dma_ctrl_req_i[i].a.addr[RegAddrWidth-1:2], 2'b00};
    assign cpuif_wr_data   = dma_ctrl_req_i[i].a.wdata;
    for (genvar b = 0; b < 4; b++) begin : gen_biten
      assign cpuif_wr_biten[8*b+:8] = {8{dma_ctrl_req_i[i].a.be[b]}};
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : proc_obi_rsp
      if (!rst_ni) begin
        rvalid_q <= 1'b0;
        rdata_q  <= '0;
        err_q    <= 1'b0;
        rid_q    <= '0;
      end else begin
        rvalid_q <= bus_req & cpuif_ack;
        if (bus_req & cpuif_ack) begin
          rdata_q <= cpuif_rd_data;
          err_q   <= cpuif_rd_err | cpuif_wr_err;
          rid_q   <= dma_ctrl_req_i[i].a.aid;
        end
      end
    end

    always_comb begin : proc_obi_rsp_out
      dma_ctrl_rsp_o[i]          = '0;
      dma_ctrl_rsp_o[i].gnt      = bus_req & cpuif_ack;
      dma_ctrl_rsp_o[i].rvalid   = rvalid_q;
      dma_ctrl_rsp_o[i].r.rdata  = rdata_q;
      dma_ctrl_rsp_o[i].r.err    = err_q;
      dma_ctrl_rsp_o[i].r.rid    = rid_q;
    end
% endif

    idma_${identifier}_reg_top i_idma_${identifier}_reg_top (
      .clk                  ( clk_i                ),
      .arst_n               ( rst_ni               ),
      .s_cpuif_req          ( cpuif_req            ),
      .s_cpuif_req_is_wr    ( cpuif_req_is_wr      ),
      .s_cpuif_addr         ( cpuif_addr           ),
      .s_cpuif_wr_data      ( cpuif_wr_data        ),
      .s_cpuif_wr_biten     ( cpuif_wr_biten       ),
      .s_cpuif_req_stall_wr ( /* NC: only stalls while outstanding */ ),
      .s_cpuif_req_stall_rd ( /* NC: only stalls while outstanding */ ),
      .s_cpuif_rd_ack       ( cpuif_rd_ack         ),
      .s_cpuif_rd_err       ( cpuif_rd_err         ),
      .s_cpuif_rd_data      ( cpuif_rd_data        ),
      .s_cpuif_wr_ack       ( cpuif_wr_ack         ),
      .s_cpuif_wr_err       ( cpuif_wr_err         ),
      .hwif_in              ( dma_hw2reg       [i] ),
      .hwif_out             ( dma_reg2hw       [i] )
    );

    // ------------------------------------------------------------------------------------------
    // Launch: reading next_id[c] launches a transfer on stream c
    // ------------------------------------------------------------------------------------------
    // The block issues the (external) next_id read as a single-cycle strobe and then waits for
    // its ack. The ack is given when the arbiter accepts the launch; until then the launch is
    // kept pending. The block accepts no other access meanwhile, so the transfer registers stay
    // stable and the request needs no holding register.
    logic    launch_req;
    stream_t launch_stream;
    logic    pending_q;
    stream_t pending_stream_q;

    always_comb begin : proc_launch
      launch_req    = 1'b0;
      launch_stream = '0;
      for (int unsigned c = 0; c < NumStreams; c++) begin
        if (dma_reg2hw[i].next_id[c].req && !dma_reg2hw[i].next_id[c].req_is_wr) begin
          launch_req    = 1'b1;
          launch_stream = stream_t'(c);
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : proc_launch_pending
      if (!rst_ni) begin
        pending_q        <= 1'b0;
        pending_stream_q <= '0;
      end else if (arb_ready[i]) begin
        pending_q        <= 1'b0;
      end else if (launch_req) begin
        pending_q        <= 1'b1;
        pending_stream_q <= launch_stream;
      end
    end

    assign arb_valid[i]  = launch_req | pending_q;
    assign arb_stream[i] = pending_q ? pending_stream_q : launch_stream;

    // user field: generate-time selection so the wide slice is only
    // elaborated when UserWidth > 32 (avoids unsigned underflow in the index)
    logic [UserWidth-1:0] user_field;

    if (UserWidth > 32) begin : gen_user_wide
      assign user_field = {dma_reg2hw[i].user_high.user.value,
                           dma_reg2hw[i].user_low.user.value[UserWidth-33:0]};
    end else begin : gen_user_narrow
      assign user_field = dma_reg2hw[i].user_low.user.value[UserWidth-1:0];
    end

    // assign request struct
    always_comb begin : proc_hw_req_conv
      // all fields are zero per default
      arb_dma_req[i] = '0;

      // address and length
% if bit_width == '32':
      arb_dma_req[i]${sep}length   = dma_reg2hw[i].length[0].length.value;
      arb_dma_req[i]${sep}src_addr = dma_reg2hw[i].src_addr[0].src_addr.value;
      arb_dma_req[i]${sep}dst_addr = dma_reg2hw[i].dst_addr[0].dst_addr.value;
% else:
      arb_dma_req[i]${sep}length   = {dma_reg2hw[i].length[1].length.value,
                                     dma_reg2hw[i].length[0].length.value};
      arb_dma_req[i]${sep}src_addr = {dma_reg2hw[i].src_addr[1].src_addr.value,
                                     dma_reg2hw[i].src_addr[0].src_addr.value};
      arb_dma_req[i]${sep}dst_addr = {dma_reg2hw[i].dst_addr[1].dst_addr.value,
                                     dma_reg2hw[i].dst_addr[0].dst_addr.value};
% endif

      // user field
      arb_dma_req[i]${sep}user = user_field;

      // Protocols
      arb_dma_req[i]${sep}opt.src_protocol = idma_pkg::protocol_e'(dma_reg2hw[i].conf.src_protocol.value);
      arb_dma_req[i]${sep}opt.dst_protocol = idma_pkg::protocol_e'(dma_reg2hw[i].conf.dst_protocol.value);

      // Current backend only supports incremental burst
      arb_dma_req[i]${sep}opt.src.burst = axi_pkg::BURST_INCR;
      arb_dma_req[i]${sep}opt.dst.burst = axi_pkg::BURST_INCR;
        // this frontend currently does not support cache variations
      arb_dma_req[i]${sep}opt.src.cache = axi_pkg::CACHE_MODIFIABLE;
      arb_dma_req[i]${sep}opt.dst.cache = axi_pkg::CACHE_MODIFIABLE;

      // Backend options
      arb_dma_req[i]${sep}opt.beo.decouple_aw    = dma_reg2hw[i].conf.decouple_aw.value;
      arb_dma_req[i]${sep}opt.beo.decouple_rw    = dma_reg2hw[i].conf.decouple_rw.value;
      arb_dma_req[i]${sep}opt.beo.src_max_llen   = dma_reg2hw[i].conf.src_max_llen.value;
      arb_dma_req[i]${sep}opt.beo.dst_max_llen   = dma_reg2hw[i].conf.dst_max_llen.value;
      arb_dma_req[i]${sep}opt.beo.src_reduce_len = dma_reg2hw[i].conf.src_reduce_len.value;
      arb_dma_req[i]${sep}opt.beo.dst_reduce_len = dma_reg2hw[i].conf.dst_reduce_len.value;

% if num_dim != 1:
      // ND connections
% for nd in range(0, num_dim-1):
% if bit_width == '32':
      arb_dma_req[i].d_req[${nd}].reps        = dma_reg2hw[i].dim[${nd}].reps[0].reps.value;
      arb_dma_req[i].d_req[${nd}].src_strides = dma_reg2hw[i].dim[${nd}].src_stride[0].src_stride.value;
      arb_dma_req[i].d_req[${nd}].dst_strides = dma_reg2hw[i].dim[${nd}].dst_stride[0].dst_stride.value;
% else:
      arb_dma_req[i].d_req[${nd}].reps        = {dma_reg2hw[i].dim[${nd}].reps[1].reps.value,
                                                dma_reg2hw[i].dim[${nd}].reps[0].reps.value};
      arb_dma_req[i].d_req[${nd}].src_strides = {dma_reg2hw[i].dim[${nd}].src_stride[1].src_stride.value,
                                                dma_reg2hw[i].dim[${nd}].src_stride[0].src_stride.value};
      arb_dma_req[i].d_req[${nd}].dst_strides = {dma_reg2hw[i].dim[${nd}].dst_stride[1].dst_stride.value,
                                                dma_reg2hw[i].dim[${nd}].dst_stride[0].dst_stride.value};
% endif
% endfor

      // Disable higher dimensions
      if ( dma_reg2hw[i].conf.enable_nd.value == 0) begin
% for nd in range(0, num_dim-1):
        arb_dma_req[i].d_req[${nd}].reps = ${"'0" if nd != num_dim-2 else "'d1"};
% endfor
      end
% for nd in range(1, num_dim-1):
      else if ( dma_reg2hw[i].conf.enable_nd.value == ${nd}) begin
% for snd in range(nd, num_dim-1):
        arb_dma_req[i].d_req[${snd}].reps = 'd1;
% endfor
      end
% endfor
% endif
    end

    // ------------------------------------------------------------------------------------------
    // Observational (external) registers
    // ------------------------------------------------------------------------------------------
    for (genvar c = 0; c < MaxNumStreams; c++) begin : gen_hw2reg_connections
      if (c < NumStreams) begin : gen_used
        assign dma_hw2reg[i].status[c].rd_ack  = dma_reg2hw[i].status[c].req &
                                                 ~dma_reg2hw[i].status[c].req_is_wr;
        assign dma_hw2reg[i].status[c].rd_data = '{busy: {midend_busy_i[c], busy_i[c]}, default: '0};
        // acknowledged once the launch is accepted
        assign dma_hw2reg[i].next_id[c].rd_ack = arb_valid[i] & arb_ready[i] &
                                                 (arb_stream[i] == stream_t'(c));
        assign dma_hw2reg[i].next_id[c].rd_data = '{next_id: 32'(next_id_i), default: '0};
        assign dma_hw2reg[i].done_id[c].rd_ack  = dma_reg2hw[i].done_id[c].req &
                                                  ~dma_reg2hw[i].done_id[c].req_is_wr;
        assign dma_hw2reg[i].done_id[c].rd_data = '{done_id: 32'(done_id_i[c]), default: '0};
      end else begin : gen_unused
        // unused stream slots read as zero (and launch nothing)
        assign dma_hw2reg[i].status[c].rd_ack   = dma_reg2hw[i].status[c].req &
                                                  ~dma_reg2hw[i].status[c].req_is_wr;
        assign dma_hw2reg[i].status[c].rd_data  = '0;
        assign dma_hw2reg[i].next_id[c].rd_ack  = dma_reg2hw[i].next_id[c].req &
                                                  ~dma_reg2hw[i].next_id[c].req_is_wr;
        assign dma_hw2reg[i].next_id[c].rd_data = '0;
        assign dma_hw2reg[i].done_id[c].rd_ack  = dma_reg2hw[i].done_id[c].req &
                                                  ~dma_reg2hw[i].done_id[c].req_is_wr;
        assign dma_hw2reg[i].done_id[c].rd_data = '0;
      end
    end

  end

  // arbitration
  rr_arb_tree #(
    .NumIn     ( NumRegs   ),
    .DataType  ( dma_req_t ),
    .ExtPrio   ( 0         ),
    .AxiVldRdy ( 1         ),
    .LockIn    ( 1         )
  ) i_rr_arb_tree (
    .clk_i,
    .rst_ni,
    .flush_i ( 1'b0        ),
    .rr_i    ( '0          ),
    .req_i   ( arb_valid   ),
    .gnt_o   ( arb_ready   ),
    .data_i  ( arb_dma_req ),
    .gnt_i   ( req_ready_i ),
    .req_o   ( req_valid_o ),
    .data_o  ( dma_req_o   ),
    .idx_o   ( arb_idx     )
  );

endmodule
