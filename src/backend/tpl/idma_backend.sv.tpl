// Copyright 2023 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// Authors:
// - Thomas Benz <tbenz@iis.ee.ethz.ch>
// - Tobias Senti <tsenti@ethz.ch>

`include "axi/typedef.svh"
`include "common_cells/registers.svh"
`include "idma/guard.svh"
<% region_capable = ('axi' in used_read_protocols) and ('obi' in used_write_protocols) %>
<% wregion_capable = ('axi' in used_write_protocols) and not region_capable %>
/// The iDMA backend implements an arbitrary 1D copy engine
module idma_backend_${name_uniqueifier} #(
    /// Data width
    parameter int unsigned DataWidth        = 32'd16,
    /// Address width
    parameter int unsigned AddrWidth        = 32'd24,
    /// AXI user width
    parameter int unsigned UserWidth        = 32'd1,
    /// AXI ID width
    parameter int unsigned AxiIdWidth       = 32'd1,
    /// Number of transaction that can be in-flight concurrently
    parameter int unsigned NumAxInFlight    = 32'd2,
    /// The depth of the internal reorder buffer:
    /// - '2': minimal possible configuration
    /// - '3': efficiently handle misaligned transfers (recommended)
    parameter int unsigned BufferDepth      = 32'd2,
    /// With of a transfer: max transfer size is `2**TFLenWidth` bytes
    parameter int unsigned TFLenWidth       = 32'd24,
    /// The depth of the memory system the backend is attached to
    parameter int unsigned MemSysDepth      = 32'd0,
    /// Should both data shifts be done before the dataflow element?
    /// If this is enabled, then the data inserted into the dataflow element
    /// will no longer be word aligned, but only a single shifter is needed
    parameter bit          CombinedShifter  = 1'b0,
    /// Should the `R`-`AW` coupling hardware be present? (recommended)
    parameter bit          RAWCouplingAvail = 1'b\
% if one_read_port and one_write_port and ('axi' in used_read_protocols) and ('axi' in used_write_protocols):
1,
% else:
0,
%endif
    /// Mask invalid data on the manager interface
    parameter bit MaskInvalidData            = 1'b1,
    /// Should hardware legalization be present? (recommended)
    /// If not, software legalization is required to ensure the transfers are
    /// AXI4-conformal
    parameter bit HardwareLegalizer          = 1'b1,
    /// Reject zero-length transfers
    parameter bit RejectZeroTransfers        = 1'b1,
    /// Read regions (backends with an AXI read and an OBI write port only). The AXI reads of a
    /// transfer whose source is in region r carry the AXI ID r, and their data goes through lane r
    /// of the datapath (its own request queues, buffer and write side), so the regions may answer
    /// in any order with respect to each other. Each region must return its own reads in order.
    /// Transfers that read through OBI or INIT go through lane 0. 1: no regions, one lane.
    /// Needs the hardware legalizer, no error handling, no R-AW coupler and
    /// `$clog2(NumReadRegions) <= AxiIdWidth`. A transfer must not cross a region boundary.
    parameter int unsigned NumReadRegions    = 32'd1,
    /// Region r > 0 holds the addresses `ReadRegionStart[r] <= addr < ReadRegionEnd[r]`; region 0
    /// every other address (entry 0 is not used)
    parameter logic [NumReadRegions-1:0][AddrWidth-1:0] ReadRegionStart = '0,
    parameter logic [NumReadRegions-1:0][AddrWidth-1:0] ReadRegionEnd   = '0,
    /// Write regions (backends with an AXI write port and no read regions). The AXI writes of a
    /// transfer whose destination is in region r carry the AXI ID r, and their B responses
    /// complete the transfer through a last-flag store of their own, so the regions may answer
    /// B in any order with respect to each other. Each region must answer its own B in order.
    /// The datapath is shared: the W data follows the AW order. 1: no regions.
    /// Needs the hardware legalizer, no error handling, no R-AW coupler and
    /// `$clog2(NumWriteRegions) <= AxiIdWidth`. A transfer must not cross a region boundary.
    parameter int unsigned NumWriteRegions   = 32'd1,
    /// Region r > 0 holds the addresses `WriteRegionStart[r] <= addr < WriteRegionEnd[r]`;
    /// region 0 every other address (entry 0 is not used)
    parameter logic [NumWriteRegions-1:0][AddrWidth-1:0] WriteRegionStart = '0,
    parameter logic [NumWriteRegions-1:0][AddrWidth-1:0] WriteRegionEnd   = '0,
    /// Should the error handler be present?
    parameter idma_pkg::error_cap_e ErrorCap = idma_pkg::NO_ERROR_HANDLING,
    /// Print the info of the FIFO configuration
    parameter bit PrintFifoInfo              = 1'b0,
    /// 1D iDMA request type
    parameter type idma_req_t                = logic,
    /// iDMA response type
    parameter type idma_rsp_t                = logic,
    /// Error Handler request type
    parameter type idma_eh_req_t             = logic,
    /// iDMA busy signal
    parameter type idma_busy_t               = logic\
% for protocol in used_protocols:
,
    /// ${database[protocol]['full_name']} Request and Response channel type
    % if database[protocol]['read_slave'] == 'true':
        % if (protocol in used_read_protocols) and (protocol in used_write_protocols):
    parameter type ${protocol}_read_req_t = logic,
    parameter type ${protocol}_read_rsp_t = logic,

    parameter type ${protocol}_write_req_t = logic,
    parameter type ${protocol}_write_rsp_t = logic\
        % elif protocol in used_read_protocols:
    parameter type ${protocol}_read_req_t = logic,
    parameter type ${protocol}_read_rsp_t = logic\
        % elif protocol in used_write_protocols:
    parameter type ${protocol}_write_req_t = logic,
    parameter type ${protocol}_write_rsp_t = logic\
        % endif
    % else:
    parameter type ${protocol}_req_t = logic,
    parameter type ${protocol}_rsp_t = logic\
    % endif
% endfor
,
    /// Burst Len (for actual burst length do 8 byte * 2^(Burst_len))
    parameter int unsigned Burst_len = 4'd5,
    /// Address Read Channel type
    parameter type read_meta_channel_t  = logic,
    /// Address Write Channel type
    parameter type write_meta_channel_t = logic,
    /// Strobe Width (do not override!)
    parameter int unsigned StrbWidth    = DataWidth / 8,
    /// Offset Width (do not override!)
    parameter int unsigned OffsetWidth  = $clog2(StrbWidth)
)(
    /// Clock
    input  logic clk_i,
    /// Asynchronous reset, active low
    input  logic rst_ni,
    /// Testmode in
    input  logic testmode_i,

    /// 1D iDMA request
    input  idma_req_t idma_req_i,
    /// 1D iDMA request valid
    input  logic req_valid_i,
    /// 1D iDMA request ready
    output logic req_ready_o,

    /// iDMA response
    output idma_rsp_t idma_rsp_o,
    /// iDMA response valid
    output logic rsp_valid_o,
    /// iDMA response ready
    input  logic rsp_ready_i,

    /// Error handler request
    input  idma_eh_req_t idma_eh_req_i,
    /// Error handler request valid
    input  logic eh_req_valid_i,
    /// Error handler request ready
    output logic eh_req_ready_o,
% for protocol in used_read_protocols:

    /// ${database[protocol]['full_name']} read request
% if database[protocol]['passive_req'] == 'true':
    input  ${protocol}\
% if database[protocol]['read_slave'] == 'true':
_read\
% endif
_req_t ${protocol}_read_req_i,
% else:
    output ${protocol}\
% if database[protocol]['read_slave'] == 'true':
_read\
% endif
_req_t ${protocol}_read_req_o,
% endif
    /// ${database[protocol]['full_name']} read response
% if database[protocol]['passive_req'] == 'true':
    output ${protocol}\
% if database[protocol]['read_slave'] == 'true':
_read\
% endif
_rsp_t ${protocol}_read_rsp_o,
% else:
    input  ${protocol}\
% if database[protocol]['read_slave'] == 'true':
_read\
% endif
_rsp_t ${protocol}_read_rsp_i,
% endif
% endfor
% for protocol in used_write_protocols:

    /// ${database[protocol]['full_name']} write request
    output ${protocol}\
% if database[protocol]['read_slave'] == 'true':
_write\
% endif
_req_t ${protocol}_write_req_o,
    /// ${database[protocol]['full_name']} write response
    input  ${protocol}\
% if database[protocol]['read_slave'] == 'true':
_write\
% endif
_rsp_t ${protocol}_write_rsp_i,
% endfor

    /// iDMA busy flags
    output idma_busy_t busy_o
);

    /// The localparam MetaFifoDepth holds the maximum number of transfers that can be
    /// in-flight under any circumstances.
    localparam int unsigned MetaFifoDepth = BufferDepth + NumAxInFlight + MemSysDepth;

    /// Address type
    typedef logic [AddrWidth-1:0]   addr_t;
    /// DAta type
    typedef logic [DataWidth-1:0]   data_t;
    /// Strobe type
    typedef logic [StrbWidth-1:0]   strb_t;
    /// User type
    typedef logic [UserWidth-1:0]   user_t;
    /// ID type
    typedef logic [AxiIdWidth-1:0]  id_t;
    /// Offset type
    typedef logic [OffsetWidth-1:0] offset_t;
    /// Transfer length type
    typedef logic [TFLenWidth-1:0]  tf_len_t;

    /// The datapath read request type holds all the information required to configure the read
    /// part of the datapath. The type consists of:
    /// - `offset`: The bus offset of the read
    /// - `trailer`: How many empty bytes are required to pad the transfer to a multiple of the
    ///              bus width.
    /// - `shift`: The amount the data needs to be shifted
    /// - `decouple_aw`: If the transfer has the AW decoupled from the R
    /// - `is_single`: Is this transfer just one beat long? `(len == 0)`
    typedef struct packed {
        idma_pkg::protocol_e src_protocol;
        offset_t             offset;
        offset_t             tailer;
        offset_t             shift;
        logic                decouple_aw;
        logic                is_single;
    } r_dp_req_t;

    /// The datapath read response type provides feedback from the read part of the datapath:
    /// - `resp`: The response from the R channel of the AXI4 manager interface
    /// - `last`: The last flag from the R channel of the AXI4 manager interface
    /// - `first`: Is the current item first beat in the burst
    typedef struct packed {
        axi_pkg::resp_t resp;
        logic           last;
        logic           first;
    } r_dp_rsp_t;

    /// The datapath write request type holds all the information required to configure the write
    /// part of the datapath. The type consists of:
    /// - `offset`: The bus offset of the write
    /// - `trailer`: How many empty bytes are required to pad the transfer to a multiple of the
    ///              bus width.
    /// - `shift`: The amount the data needs to be shifted
    /// - `num_beats`: The number of beats this burst consist of
    /// - `is_single`: Is this transfer just one beat long? `(len == 0)`
    typedef struct packed {
        idma_pkg::protocol_e dst_protocol;
        offset_t             offset;
        offset_t             tailer;
        offset_t             shift;
        axi_pkg::len_t       num_beats;
        logic                is_single;
    } w_dp_req_t;

    /// The datapath write response type provides feedback from the write part of the datapath:
    /// - `resp`: The response from the B channel of the AXI4 manager interface
    /// - `user`: The user field from the B channel of the AXI4 manager interface
    /// - `id`: The ID from the B channel of the AXI4 manager interface (0 for other protocols)
    typedef struct packed {
        axi_pkg::resp_t resp;
        user_t          user;
        id_t            id;
    } w_dp_rsp_t;

    /// The iDMA read request bundles an `AR` type and a datapath read response type together.
    typedef struct packed {
        r_dp_req_t          r_dp_req;
        read_meta_channel_t ar_req;
    } idma_r_req_t;
% if not one_read_port:
    typedef struct packed {
        idma_pkg::protocol_e src_protocol;
        read_meta_channel_t  ar_req;
    } read_meta_channel_tagged_t;
% endif

    /// The iDMA write request bundles an `AW` type and a datapath write response type together. It
    /// has an additional flags:
    /// - `last`: indicating the current burst is the last one of the generic 1D transfer currently
    ///    being processed
    /// - `midend_last`: The current transfer is marked by the controlling as last
    /// - `decouple_aw`: indicates this is an R-AW decoupled transfer
    typedef struct packed {
        w_dp_req_t           w_dp_req;
        write_meta_channel_t aw_req;
        logic                last;
        logic                super_last;
        logic                decouple_aw;
    } idma_w_req_t;
% if not one_write_port:
    typedef struct packed {
        idma_pkg::protocol_e dst_protocol;
        write_meta_channel_t aw_req;
    } write_meta_channel_tagged_t;
% endif

    /// The mutable transfer options type holds important information that is mutated by the
    /// `legalizer` block.
    typedef struct packed {
        idma_pkg::protocol_e    src_protocol;
        idma_pkg::protocol_e    dst_protocol;
        offset_t                read_shift;
        offset_t                write_shift;
        logic                   decouple_rw;
        logic                   decouple_aw;
        logic [2:0]             src_max_llen;
        logic [2:0]             dst_max_llen;
        logic                   src_reduce_len;
        logic                   dst_reduce_len;
        id_t                    axi_id;
        idma_pkg::axi_options_t src_axi_opt;
        idma_pkg::axi_options_t dst_axi_opt;
        logic                   super_last;
    } idma_mut_tf_opt_t;

    /// The mutable transfer type holds important information that is mutated by the
    /// `legalizer` block.
    typedef struct packed {
        tf_len_t length;
        addr_t   addr;
        logic    valid;
        addr_t   base_addr;
        user_t   user;
    } idma_mut_tf_t;


    // datapath busy indicates the datapath is actively working on a transfer. It is composed of
    // the activity of the buffer as well as both the read and write machines
    logic dp_busy;
    // blanks invalid data
    logic dp_poison;

    // read and write requests and their handshaking signals
    idma_r_req_t r_req;
    idma_w_req_t w_req;
    logic        r_valid, w_valid;
    logic        r_ready, w_ready;
% if not one_read_port:
    read_meta_channel_tagged_t  r_meta_req_tagged;
% endif
% if not one_write_port:
    write_meta_channel_tagged_t w_meta_req_tagged;
%endif

    // It the current transfer the last burst in the 1D transfer?
    logic w_last_burst;
    logic w_last_ready;

    // Super last flag: The current transfer is indicated as the last one by the controlling
    // unit; e.g. by a midend
    logic w_super_last;

    // Datapath FIFO signals -> used to decouple legalizer and datapath
    logic r_dp_req_in_ready,  w_dp_req_in_ready;
    logic r_dp_req_out_valid, w_dp_req_out_valid;
    logic r_dp_req_out_ready, w_dp_req_out_ready;
    r_dp_req_t r_dp_req_out;
    w_dp_req_t w_dp_req_out;

    // datapah responses
    r_dp_rsp_t r_dp_rsp;
    w_dp_rsp_t w_dp_rsp;
    logic r_dp_rsp_valid, w_dp_rsp_valid;
    logic r_dp_rsp_ready, w_dp_rsp_ready;

    // Ax handshaking
    logic ar_ready,    ar_ready_dp;
    logic aw_ready,    aw_ready_dp;
    logic aw_valid_dp, ar_valid_dp;

    // Ax request from R-AW coupler to datapath
% if one_write_port:
    write_meta_channel_t aw_req_dp;
% else:
    write_meta_channel_tagged_t aw_req_dp;
% endif

    // Ax request from the decoupling stage to the datapath
% if one_read_port:
    read_meta_channel_t ar_req_dp;
% else:
    read_meta_channel_tagged_t ar_req_dp;
% endif

    // flush and preemptively empty the legalizer
    logic legalizer_flush, legalizer_kill;

    /// intermediate signals to reject zero length transfers
    logic      is_length_zero;
    logic      req_valid;
    idma_rsp_t idma_rsp;
    logic      rsp_valid;
    logic      rsp_ready;

    // Respone Channel valid and ready -> needed for bursting
    logic r_chan_valid;
    logic r_chan_ready;

    // legalizer handshake (read regions: behind the queue of the launch order)
    logic leg_valid, leg_ready;
    // read burst to the datapath (lane 0 when there are read regions)
    logic r_valid_dp;
    // the last flag store holds a write burst
    logic w_last_valid;
    // read bursts to the AR register; write bursts to the datapath queues and their ready (lane 0
    // when there are read regions)
    logic r_valid_ar;
    logic w_valid_dp, w_ready_dp;
    // AR of the read bursts (with the region as AXI ID when there are read regions)
    read_meta_channel_t r_ar_req;
    // AW of the write bursts (with the region as AXI ID when there are write regions), and the
    // push and pop of the last-flag store (lane 0 when there are write regions)
    write_meta_channel_t w_aw_req;
    logic w_last_push, w_last_pop;
% if wregion_capable:

    // transport layer busy flags (completions may still be pending when there are write regions)
    logic tl_r_dp_busy, tl_w_dp_busy, tl_buffer_busy;
% endif
% if region_capable:

    // transport layer ports and busy flags (lane 0 when there are read regions)
    axi_req_t tl_axi_read_req;
    axi_rsp_t tl_axi_read_rsp;
    obi_req_t tl_obi_write_req;
    obi_rsp_t tl_obi_write_rsp;
% if 'init' in used_write_protocols:
    init_req_t tl_init_write_req;
    init_rsp_t tl_init_write_rsp;
% endif
    logic     tl_r_dp_busy, tl_w_dp_busy, tl_buffer_busy;
% endif

    //--------------------------------------
    // Reject Zero Length Transfers
    //--------------------------------------
    if (RejectZeroTransfers) begin : gen_reject_zero_transfers
        // is the current transfer length 0?
        assign is_length_zero = idma_req_i.length == '0;

        // bypass valid as long as length is not zero, otherwise suppress it
        assign req_valid = is_length_zero ? 1'b0 : req_valid_i;

        // modify response
        always_comb begin : proc_modify_response_zero_length
            // default: bypass
            idma_rsp_o  = idma_rsp;
            rsp_ready   = rsp_ready_i;
            rsp_valid_o = rsp_valid;

            // a zero transfer happens
            if (is_length_zero & req_valid_i & req_ready_o) begin
                // block backend
                rsp_ready = 1'b0;
                // generate new response
                rsp_valid_o             = 1'b1;
                idma_rsp_o              =  '0;
                // last only for the last burst of the transfer, as on the
                // normal path (super_last): the ND midend completes the
                // transfer on the response with last set
                idma_rsp_o.last         = idma_req_i.opt.last;
                idma_rsp_o.error        = 1'b1;
                idma_rsp_o.pld.err_type = idma_pkg::BACKEND;
            end
        end

    // just bypass signals
    end else begin : gen_bypass_zero_transfers
        // bypass
        assign req_valid   = req_valid_i;
        assign idma_rsp_o  = idma_rsp;
        assign rsp_ready   = rsp_ready_i;
        assign rsp_valid_o = rsp_valid;
    end


    //--------------------------------------
    // Legalization
    //--------------------------------------
    if (HardwareLegalizer) begin : gen_hw_legalizer
        // hardware legalizer is present
        idma_legalizer_${name_uniqueifier} #(
            .CombinedShifter   ( CombinedShifter   ),
            .DataWidth         ( DataWidth         ),
            .AddrWidth         ( AddrWidth         ),
            .Burst_len         ( Burst_len         ),
            .idma_req_t        ( idma_req_t        ),
            .idma_r_req_t      ( idma_r_req_t      ),
            .idma_w_req_t      ( idma_w_req_t      ),
            .idma_mut_tf_t     ( idma_mut_tf_t     ),
            .idma_mut_tf_opt_t ( idma_mut_tf_opt_t )
        ) i_idma_legalizer (
            .clk_i        ( clk_i             ),
            .rst_ni       ( rst_ni            ),
            .req_i        ( idma_req_i        ),
            .valid_i      ( leg_valid         ),
            .ready_o      ( leg_ready         ),
            .r_req_o      ( r_req             ),
            .w_req_o      ( w_req             ),
            .r_valid_o    ( r_valid           ),
            .w_valid_o    ( w_valid           ),
            .r_ready_i    ( r_ready           ),
            .w_ready_i    ( w_ready           ),
            .flush_i   ( legalizer_flush   ),
            .kill_i    ( legalizer_kill    ),
            .r_busy_o  ( busy_o.r_leg_busy ),
            .w_busy_o  ( busy_o.w_leg_busy )
        );

    end else begin : gen_no_hw_legalizer
        // stream fork is used to synchronize the two decoupled channels without the need for a
        // FIFO here.
        stream_fork #(
            .N_OUP   ( 32'd2 )
        ) i_stream_fork (
            .clk_i   ( clk_i                ),
            .rst_ni  ( rst_ni               ),
            .valid_i ( leg_valid            ),
            .ready_o ( leg_ready            ),
            .valid_o ( { r_valid, w_valid } ),
            .ready_i ( { r_ready, w_ready } )
        );

        // local signal holding the length -> explicitly only doing the computation once
        axi_pkg::len_t len;
        assign len = ((idma_req_i.length + idma_req_i.src_addr[OffsetWidth-1:0] -
                     'd1) >> OffsetWidth);

        // assemble read datapath request
        assign r_req.r_dp_req = '{
            src_protocol: idma_req_i.opt.src_protocol,
            offset:      idma_req_i.src_addr[OffsetWidth-1:0],
            tailer:      OffsetWidth'(idma_req_i.length + idma_req_i.src_addr[OffsetWidth-1:0]),
            shift:       OffsetWidth'(idma_req_i.src_addr[OffsetWidth-1:0]),
            decouple_aw: idma_req_i.opt.beo.decouple_aw,
            is_single:   len == '0
        };

        // assemble write datapath request
        assign w_req.w_dp_req = '{
            dst_protocol: idma_req_i.opt.dst_protocol,
            offset:    idma_req_i.dst_addr[OffsetWidth-1:0],
            tailer:    OffsetWidth'(idma_req_i.length + idma_req_i.dst_addr[OffsetWidth-1:0]),
            shift:     OffsetWidth'(- idma_req_i.dst_addr[OffsetWidth-1:0]),
            num_beats: len,
            is_single: len == '0
        };

        // if the legalizer is bypassed; every burst is the last of the 1D transfer
        assign w_req.last = 1'b1;

        // assign the last flag of the controlling unit
        assign w_req.super_last = idma_req_i.opt.last;

        // bypass decouple signal
        assign w_req.decouple_aw = idma_req_i.opt.beo.decouple_aw;

        // there is no unit to be busy
        assign busy_o.r_leg_busy = 1'b0;
        assign busy_o.w_leg_busy = 1'b0;
    end

    // data path, meta channels, and last queues have to be ready for the legalizer to be ready
% if region_capable:
    // (r_ready: see "Read regions" below)
% else:
    assign r_ready = r_dp_req_in_ready & ar_ready;
% endif
    assign w_ready_dp = w_dp_req_in_ready & aw_ready & w_last_ready;
% if region_capable or wregion_capable:
    // (w_ready: see "Read regions" / "Write regions" below)
% else:
    assign w_ready    = w_ready_dp;
% endif


    //--------------------------------------
    // Error handler
    //--------------------------------------
    if (ErrorCap == idma_pkg::ERROR_HANDLING) begin : gen_error_handler
% if one_read_port and one_write_port and ('axi' in used_read_protocols) and ('axi' in used_write_protocols):
        idma_error_handler #(
            .MetaFifoDepth ( MetaFifoDepth ),
            .PrintFifoInfo ( PrintFifoInfo ),
            .idma_rsp_t    ( idma_rsp_t    ),
            .idma_eh_req_t ( idma_eh_req_t ),
            .addr_t        ( addr_t        ),
            .r_dp_rsp_t    ( r_dp_rsp_t    ),
            .w_dp_rsp_t    ( w_dp_rsp_t    )
        ) i_idma_error_handler (
            .clk_i             ( clk_i              ),
            .rst_ni            ( rst_ni             ),
            .testmode_i        ( testmode_i         ),
            .rsp_o             ( idma_rsp           ),
            .rsp_valid_o       ( rsp_valid          ),
            .rsp_ready_i       ( rsp_ready          ),
            .req_valid_i       ( req_valid          ),
            .req_ready_i       ( req_ready_o        ),
            .eh_i              ( idma_eh_req_i      ),
            .eh_valid_i        ( eh_req_valid_i     ),
            .eh_ready_o        ( eh_req_ready_o     ),
            .r_addr_i          ( r_req.ar_req.axi.ar_chan.addr ),
            .w_addr_i          ( w_req.aw_req.axi.aw_chan.addr ),
            .r_consume_i       ( r_valid & r_ready  ),
            .w_consume_i       ( w_valid & w_ready  ),
            .legalizer_flush_o ( legalizer_flush    ),
            .legalizer_kill_o  ( legalizer_kill     ),
            .dp_busy_i         ( dp_busy            ),
            .dp_poison_o       ( dp_poison          ),
            .r_dp_rsp_i        ( r_dp_rsp           ),
            .r_dp_valid_i      ( r_dp_rsp_valid     ),
            .r_dp_ready_o      ( r_dp_rsp_ready     ),
            .w_dp_rsp_i        ( w_dp_rsp           ),
            .w_dp_valid_i      ( w_dp_rsp_valid     ),
            .w_dp_ready_o      ( w_dp_rsp_ready     ),
            .w_last_burst_i    ( w_last_burst       ),
            .w_super_last_i    ( w_super_last       ),
            .fsm_busy_o        ( busy_o.eh_fsm_busy ),
            .cnt_busy_o        ( busy_o.eh_cnt_busy )
        );
% else:
        `IDMA_NONSYNTH_BLOCK(
        initial begin
            $fatal(1, "Error Handling only implemented for AXI to AXI DMA!");
        end
        )
% endif
    end else if (ErrorCap == idma_pkg::NO_ERROR_HANDLING) begin : gen_no_error_handler
        // bypass the signals, assign their neutral values
        assign idma_rsp.error     = 1'b0;
        assign idma_rsp.pld       = 1'b0;
% if region_capable or wregion_capable:
        // idma_rsp.last and rsp_valid: see "Read regions" / "Write regions" below
% else:
        assign idma_rsp.last      = w_super_last;
        assign rsp_valid          = w_dp_rsp_valid & w_last_burst;
% endif
        assign eh_req_ready_o     = 1'b0;
        assign legalizer_flush    = 1'b0;
        assign legalizer_kill     = 1'b0;
        assign dp_poison          = 1'b0;
        assign r_dp_rsp_ready     = rsp_ready;
% if region_capable or wregion_capable:
        // w_dp_rsp_ready: see "Read regions" / "Write regions" below
% else:
        assign w_dp_rsp_ready     = rsp_ready;
% endif
        assign busy_o.eh_fsm_busy = 1'b0;
        assign busy_o.eh_cnt_busy = 1'b0;

    end else begin : gen_param_error
        `IDMA_NONSYNTH_BLOCK(
        initial begin
            $fatal(1, "Unexpected Error Capability");
        end
        )
    end


    //--------------------------------------
    // Datapath busy signal
    //--------------------------------------
    assign dp_busy = busy_o.buffer_busy |
                     busy_o.r_dp_busy   |
                     busy_o.w_dp_busy;


    //--------------------------------------
    // Datapath decoupling
    //--------------------------------------
    stream_fifo_optimal_wrap #(
        .Depth     ( NumAxInFlight ),
        .type_t    ( r_dp_req_t    ),
        .PrintInfo ( PrintFifoInfo )
    ) i_r_dp_req (
        .clk_i      ( clk_i               ),
        .rst_ni     ( rst_ni              ),
        .testmode_i ( testmode_i          ),
        .flush_i    ( 1'b0                ),
        .usage_o    ( /* NOT CONNECTED */ ),
        .data_i     ( r_req.r_dp_req      ),
        .valid_i    ( r_valid_dp          ),
        .ready_o    ( r_dp_req_in_ready   ),
        .data_o     ( r_dp_req_out        ),
        .valid_o    ( r_dp_req_out_valid  ),
        .ready_i    ( r_dp_req_out_ready  )
    );

    stream_fifo_optimal_wrap #(
        .Depth     ( NumAxInFlight ),
        .type_t    ( w_dp_req_t    ),
        .PrintInfo ( PrintFifoInfo )
    ) i_w_dp_req (
        .clk_i      ( clk_i               ),
        .rst_ni     ( rst_ni              ),
        .testmode_i ( testmode_i          ),
        .flush_i    ( 1'b0                ),
        .usage_o    ( /* NOT CONNECTED */ ),
        .data_i     ( w_req.w_dp_req      ),
        .valid_i    ( w_valid_dp          ),
        .ready_o    ( w_dp_req_in_ready   ),
        .data_o     ( w_dp_req_out        ),
        .valid_o    ( w_dp_req_out_valid  ),
        .ready_i    ( w_dp_req_out_ready  )
    );

    // Add fall-through register to allow the input to be ready if the output is not. This
    // does not add a cycle of delay
% if not one_read_port:
    always_comb begin : assign_r_meta_req
        r_meta_req_tagged.src_protocol = r_req.r_dp_req.src_protocol;
        r_meta_req_tagged.ar_req       = r_ar_req;
    end
% endif

    fall_through_register #(
        .T          (\
% if one_read_port:
 read_meta_channel_t\
% else:
 read_meta_channel_tagged_t\
% endif
 )
    ) i_ar_fall_through_register (
        .clk_i      ( clk_i             ),
        .rst_ni     ( rst_ni            ),
        .testmode_i ( testmode_i        ),
        .clr_i      ( 1'b0              ),
        .valid_i    ( r_valid_ar        ),
        .ready_o    ( ar_ready          ),
        .data_i     (\
% if one_read_port:
 r_ar_req\
% else:
 r_meta_req_tagged\
% endif
 ),
        .valid_o    ( ar_valid_dp       ),
        .ready_i    ( ar_ready_dp       ),
        .data_o     ( ar_req_dp         )
    );


    //--------------------------------------
    // Last flag store
    //--------------------------------------
    stream_fifo_optimal_wrap #(
        .Depth        ( MetaFifoDepth ),
        .type_t       ( logic [1:0]   ),
        .PrintInfo    ( PrintFifoInfo )
    ) i_w_last (
        .clk_i      ( clk_i                           ),
        .rst_ni     ( rst_ni                          ),
        .testmode_i ( testmode_i                      ),
        .flush_i    ( 1'b0                            ),
        .usage_o    ( /* NOT CONNECTED */             ),
        .data_i     ( {w_req.super_last, w_req.last}  ),
        .valid_i    ( w_last_push                     ),
        .ready_o    ( w_last_ready                    ),
        .data_o     ( {w_super_last, w_last_burst}    ),
        .valid_o    ( w_last_valid                    ),
        .ready_i    ( w_last_pop                      )
    );

    //--------------------------------------
    // Transport Layer / Datapath
    //--------------------------------------
    idma_transport_layer_${name_uniqueifier} #(
        .NumAxInFlight               ( NumAxInFlight               ),
        .DataWidth                   ( DataWidth                   ),
        .BufferDepth                 ( BufferDepth                 ),
        .MaskInvalidData             ( MaskInvalidData             ),
        .PrintFifoInfo               ( PrintFifoInfo               ),
        .r_dp_req_t                  ( r_dp_req_t                  ),
        .w_dp_req_t                  ( w_dp_req_t                  ),
        .r_dp_rsp_t                  ( r_dp_rsp_t                  ),
        .w_dp_rsp_t                  ( w_dp_rsp_t                  ),
        .write_meta_channel_t        ( write_meta_channel_t        ),
% if not one_write_port:
        .write_meta_channel_tagged_t ( write_meta_channel_tagged_t ),
% endif
        .read_meta_channel_t         ( read_meta_channel_t         )\
% if not one_read_port:
,
        .read_meta_channel_tagged_t  ( read_meta_channel_tagged_t  )\
% endif
% for protocol in used_protocols:
,
    % if database[protocol]['read_slave'] == 'true':
        % if (protocol in used_read_protocols) and (protocol in used_write_protocols):
        .${protocol}_read_req_t              ( ${protocol}_read_req_t              ),
        .${protocol}_read_rsp_t              ( ${protocol}_read_rsp_t              ),
        .${protocol}_write_req_t             ( ${protocol}_write_req_t             ),
        .${protocol}_write_rsp_t             ( ${protocol}_write_rsp_t             )\
        % elif protocol in used_read_protocols:
        .${protocol}_read_req_t              ( ${protocol}_read_req_t              ),
        .${protocol}_read_rsp_t              ( ${protocol}_read_rsp_t              )\
        % else:
        .${protocol}_write_req_t             ( ${protocol}_write_req_t             ),
        .${protocol}_write_rsp_t             ( ${protocol}_write_rsp_t             )\
        % endif
    % else:
        .${protocol}_req_t                   ( ${protocol}_req_t                   ),
        .${protocol}_rsp_t                   ( ${protocol}_rsp_t                   )\
    % endif
% endfor

    ) i_idma_transport_layer (
        .clk_i           ( clk_i                ),
        .rst_ni          ( rst_ni               ),
        .testmode_i      ( testmode_i           )\
% for protocol in used_read_protocols:
,
% if database[protocol]['passive_req'] == 'true':
        .${protocol}_read_req_i  ( ${protocol}_read_req_i       ),
        .${protocol}_read_rsp_o  ( ${protocol}_read_rsp_o       )\
% elif region_capable and protocol == 'axi':
        .${protocol}_read_req_o  ( tl_${protocol}_read_req      ),
        .${protocol}_read_rsp_i  ( tl_${protocol}_read_rsp      )\
% else:
        .${protocol}_read_req_o  ( ${protocol}_read_req_o       ),
        .${protocol}_read_rsp_i  ( ${protocol}_read_rsp_i       )\
% endif
% endfor
% for protocol in used_write_protocols:
,
% if region_capable and protocol in ['obi', 'init']:
        .${protocol}_write_req_o ( tl_${protocol}_write_req     ),
        .${protocol}_write_rsp_i ( tl_${protocol}_write_rsp     )\
% else:
        .${protocol}_write_req_o ( ${protocol}_write_req_o      ),
        .${protocol}_write_rsp_i ( ${protocol}_write_rsp_i      )\
% endif
% endfor
,
        .r_dp_req_i      ( r_dp_req_out         ),
        .r_dp_valid_i    ( r_dp_req_out_valid   ),
        .r_dp_ready_o    ( r_dp_req_out_ready   ),
        .r_dp_rsp_o      ( r_dp_rsp             ),
        .r_dp_valid_o    ( r_dp_rsp_valid       ),
        .r_dp_ready_i    ( r_dp_rsp_ready       ),
        .w_dp_req_i      ( w_dp_req_out         ),
        .w_dp_valid_i    ( w_dp_req_out_valid   ),
        .w_dp_ready_o    ( w_dp_req_out_ready   ),
        .w_dp_rsp_o      ( w_dp_rsp             ),
        .w_dp_valid_o    ( w_dp_rsp_valid       ),
        .w_dp_ready_i    ( w_dp_rsp_ready       ),
        .ar_req_i        ( ar_req_dp            ),
        .ar_valid_i      ( ar_valid_dp          ),
        .ar_ready_o      ( ar_ready_dp          ),
        .aw_req_i        ( aw_req_dp            ),
        .aw_valid_i      ( aw_valid_dp          ),
        .aw_ready_o      ( aw_ready_dp          ),
        .dp_poison_i     ( dp_poison            ),
% if region_capable or wregion_capable:
        .r_dp_busy_o     ( tl_r_dp_busy         ),
        .w_dp_busy_o     ( tl_w_dp_busy         ),
        .buffer_busy_o   ( tl_buffer_busy       ),
% else:
        .r_dp_busy_o     ( busy_o.r_dp_busy     ),
        .w_dp_busy_o     ( busy_o.w_dp_busy     ),
        .buffer_busy_o   ( busy_o.buffer_busy   ),
% endif
        .r_chan_ready_o  ( r_chan_ready         ),
        .r_chan_valid_o  ( r_chan_valid         )
    );

    //--------------------------------------
    // Read regions
    //--------------------------------------
% if region_capable:
    if (NumReadRegions > 32'd1) begin : gen_read_regions
        // Read regions: lane r of the datapath serves the transfers whose AXI source is in region
        // r, and its reads carry the AXI ID r. A region returns its reads in order, so each lane
        // is the in-order datapath of the backend: its own request queues, last-flag store,
        // transport layer (buffer, read and write units). Lane 0 is the datapath above, and also
        // serves the transfers that read through OBI or INIT. The lanes share:
        // - the legalizer, which works on one transfer at a time: its bursts go to the lane of the
        //   transfer (`lane_q`);
        // - the AR register and the AXI read port: the R beats go to the lane their ID names;
        // - the OBI and INIT write ports, through an arbiter that keeps a lane until its request
        //   is taken; the responses come back in that order and go to the lane that wrote.
        // Completion: a lane completes its transfers in order, the lanes not in order with each
        // other. Each lane counts its completed transfers, and a queue of the lane of each
        // transfer, in launch order, reports them in launch order.
        localparam int unsigned LaneWidth  = cf_math_pkg::idx_width(NumReadRegions);
        localparam int unsigned OrderDepth = MetaFifoDepth;
        localparam int unsigned CntWidth   = $clog2(OrderDepth + 1);
        localparam int unsigned OwnerDepth = NumReadRegions * NumAxInFlight;
        typedef logic [LaneWidth-1:0] lane_t;
        typedef logic [CntWidth-1:0]  cnt_t;

        // region of an address: the first region r > 0 that holds it, else 0
        function automatic lane_t region_of(addr_t addr);
            region_of = '0;
            for (int unsigned r = NumReadRegions - 1; r > 0; r--) begin
                if ((addr >= ReadRegionStart[r]) && (addr < ReadRegionEnd[r])) begin
                    region_of = lane_t'(r);
                end
            end
        endfunction

        // lane of the transfer in the legalizer
        lane_t lane_d, lane_q;
        logic  order_full, order_empty, order_push, order_pop, head_super_last;
        lane_t head_lane;

        // per lane: request queues and datapath (index 0: the datapath above)
        logic      [NumReadRegions-1:0] ln_r_ready, ln_w_ready;
        logic      [NumReadRegions-1:0] ln_r_dp_busy, ln_w_dp_busy, ln_buffer_busy;
        logic      [NumReadRegions-1:0] ln_done;
        cnt_t      [NumReadRegions-1:0] done_cnt_d, done_cnt_q;
        axi_req_t  [NumReadRegions-1:0] ln_axi_read_req;
        axi_rsp_t  [NumReadRegions-1:0] ln_axi_read_rsp;
        obi_req_t  [NumReadRegions-1:0] ln_obi_write_req;
        obi_rsp_t  [NumReadRegions-1:0] ln_obi_write_rsp;
% if 'init' in used_write_protocols:
        init_req_t [NumReadRegions-1:0] ln_init_write_req;
        init_rsp_t [NumReadRegions-1:0] ln_init_write_rsp;
% endif
        lane_t r_lane;

        //--------------------------------------
        // Transfers: lane and launch order
        //--------------------------------------
        assign lane_d = (idma_req_i.opt.src_protocol == idma_pkg::AXI) ?
                        region_of(idma_req_i.src_addr) : '0;

        // a transfer is taken when its lane can be queued in the launch order
        assign leg_valid   = req_valid & ~order_full;
        assign req_ready_o = leg_ready & ~order_full;
        assign order_push  = leg_valid & leg_ready;

        `FFL(lane_q, lane_d, order_push, '0, clk_i, rst_ni)

        fifo_v3 #(
            .FALL_THROUGH ( 1'b0                 ),
            .DEPTH        ( OrderDepth           ),
            .dtype        ( logic [LaneWidth:0]  )
        ) i_launch_order (
            .clk_i      ( clk_i                                  ),
            .rst_ni     ( rst_ni                                 ),
            .flush_i    ( 1'b0                                   ),
            .testmode_i ( testmode_i                             ),
            .full_o     ( order_full                             ),
            .empty_o    ( order_empty                            ),
            .usage_o    ( /* NOT CONNECTED */                    ),
            .data_i     ( {idma_req_i.opt.last, lane_d}          ),
            .push_i     ( order_push                             ),
            .data_o     ( {head_super_last, head_lane}           ),
            .pop_i      ( order_pop                              )
        );

        // the oldest transfer is reported once its lane has completed it
        assign rsp_valid     = ~order_empty & (done_cnt_q[head_lane] != '0);
        assign idma_rsp.last = head_super_last;
        assign order_pop     = rsp_valid & rsp_ready;

        always_comb begin : proc_done_cnt
            for (int unsigned l = 0; l < NumReadRegions; l++) begin
                done_cnt_d[l] = done_cnt_q[l] + cnt_t'(ln_done[l]) -
                                cnt_t'(order_pop & (head_lane == lane_t'(l)));
            end
        end

        `FF(done_cnt_q, done_cnt_d, '0, clk_i, rst_ni)

        //--------------------------------------
        // Read and write bursts: to the lane of the transfer
        //--------------------------------------
        // the AR of every read burst goes to the AR register, with the region as AXI ID
        assign r_valid_ar = r_valid;
        always_comb begin : proc_ar_id
            r_ar_req = r_req.ar_req;
            if (r_req.r_dp_req.src_protocol == idma_pkg::AXI) begin
                r_ar_req.axi.ar_chan.id = id_t'(lane_q);
            end
        end

        // lane 0: the datapath above
        assign r_valid_dp      = r_valid & (lane_q == '0);
        assign w_valid_dp      = w_valid & (lane_q == '0);
        assign ln_r_ready[0]   = r_dp_req_in_ready;
        assign ln_w_ready[0]   = w_ready_dp;
        assign ln_done[0]      = w_dp_rsp_valid & w_dp_rsp_ready & w_last_burst;
        assign ln_r_dp_busy[0]   = tl_r_dp_busy;
        assign ln_w_dp_busy[0]   = tl_w_dp_busy;
        assign ln_buffer_busy[0] = tl_buffer_busy;
        assign ln_axi_read_req[0]  = tl_axi_read_req;
        assign tl_axi_read_rsp     = ln_axi_read_rsp[0];
        assign ln_obi_write_req[0] = tl_obi_write_req;
        assign tl_obi_write_rsp    = ln_obi_write_rsp[0];
% if 'init' in used_write_protocols:
        assign ln_init_write_req[0] = tl_init_write_req;
        assign tl_init_write_rsp    = ln_init_write_rsp[0];
% endif

        // the legalizer only offers a burst when its queues are ready
        assign r_ready = ar_ready & ln_r_ready[lane_q];
        assign w_ready = ln_w_ready[lane_q];

        // write responses: always taken (counted in done_cnt_q)
        assign w_dp_rsp_ready = 1'b1;
        assign w_aw_req       = w_req.aw_req;
        assign w_last_push    = w_valid_dp & w_ready_dp;
        assign w_last_pop     = w_dp_rsp_valid & w_dp_rsp_ready;

        // lanes 1 and up
        for (genvar l = 1; l < NumReadRegions; l++) begin : gen_lane
            logic      r_dp_req_in_ready_l, r_dp_req_out_valid_l, r_dp_req_out_ready_l;
            logic      w_dp_req_in_ready_l, w_dp_req_out_valid_l, w_dp_req_out_ready_l;
            r_dp_req_t r_dp_req_out_l;
            w_dp_req_t w_dp_req_out_l;
            r_dp_rsp_t r_dp_rsp_l;
            w_dp_rsp_t w_dp_rsp_l;
            logic      r_dp_rsp_valid_l, w_dp_rsp_valid_l;
            logic      w_last_ready_l, w_last_valid_l, w_last_burst_l, w_super_last_l;
            logic      aw_ready_l, aw_valid_dp_l, aw_ready_dp_l;
            logic      r_chan_valid_l, r_chan_ready_l;
            logic      w_valid_l;
% if one_write_port:
            write_meta_channel_t aw_req_dp_l;
% else:
            write_meta_channel_tagged_t aw_req_dp_l;
% endif

            assign w_valid_l     = w_valid & (lane_q == lane_t'(l));
            assign ln_r_ready[l] = r_dp_req_in_ready_l;
            assign ln_w_ready[l] = w_dp_req_in_ready_l & aw_ready_l & w_last_ready_l;
            assign ln_done[l]    = w_dp_rsp_valid_l & w_last_burst_l;

            stream_fifo_optimal_wrap #(
                .Depth     ( NumAxInFlight ),
                .type_t    ( r_dp_req_t    ),
                .PrintInfo ( PrintFifoInfo )
            ) i_r_dp_req (
                .clk_i      ( clk_i                                ),
                .rst_ni     ( rst_ni                               ),
                .testmode_i ( testmode_i                           ),
                .flush_i    ( 1'b0                                 ),
                .usage_o    ( /* NOT CONNECTED */                  ),
                .data_i     ( r_req.r_dp_req                       ),
                .valid_i    ( r_valid & (lane_q == lane_t'(l))     ),
                .ready_o    ( r_dp_req_in_ready_l                  ),
                .data_o     ( r_dp_req_out_l                       ),
                .valid_o    ( r_dp_req_out_valid_l                 ),
                .ready_i    ( r_dp_req_out_ready_l                 )
            );

            stream_fifo_optimal_wrap #(
                .Depth     ( NumAxInFlight ),
                .type_t    ( w_dp_req_t    ),
                .PrintInfo ( PrintFifoInfo )
            ) i_w_dp_req (
                .clk_i      ( clk_i                ),
                .rst_ni     ( rst_ni               ),
                .testmode_i ( testmode_i           ),
                .flush_i    ( 1'b0                 ),
                .usage_o    ( /* NOT CONNECTED */  ),
                .data_i     ( w_req.w_dp_req       ),
                .valid_i    ( w_valid_l            ),
                .ready_o    ( w_dp_req_in_ready_l  ),
                .data_o     ( w_dp_req_out_l       ),
                .valid_o    ( w_dp_req_out_valid_l ),
                .ready_i    ( w_dp_req_out_ready_l )
            );

            stream_fifo_optimal_wrap #(
                .Depth        ( MetaFifoDepth ),
                .type_t       ( logic [1:0]   ),
                .PrintInfo    ( PrintFifoInfo )
            ) i_w_last (
                .clk_i      ( clk_i                                ),
                .rst_ni     ( rst_ni                               ),
                .testmode_i ( testmode_i                           ),
                .flush_i    ( 1'b0                                 ),
                .usage_o    ( /* NOT CONNECTED */                  ),
                .data_i     ( {w_req.super_last, w_req.last}       ),
                .valid_i    ( w_valid_l & ln_w_ready[l]            ),
                .ready_o    ( w_last_ready_l                       ),
                .data_o     ( {w_super_last_l, w_last_burst_l}     ),
                .valid_o    ( w_last_valid_l                       ),
                .ready_i    ( w_dp_rsp_valid_l                     )
            );

% if combined_aw_and_w:
            stream_fifo_optimal_wrap #(
                .Depth        ( 2                    ),
                .type_t       (\
    % if one_write_port:
 write_meta_channel_t ),
    % else:
 write_meta_channel_tagged_t ),
    % endif
                .PrintInfo    ( PrintFifoInfo        )
            ) i_aw_fifo (
                .clk_i,
                .rst_ni,
                .testmode_i,
                .flush_i   ( 1'b0                           ),
                .usage_o   ( /* NOT CONNECTED */            ),
                .data_i    ( \
    % if one_write_port:
 w_aw_req                  ),
    % else:
 w_meta_req_tagged         ),
    % endif
                .valid_i   ( w_valid_l && aw_ready_l        ),
                .ready_o   ( aw_ready_l                     ),
                .data_o    ( aw_req_dp_l                    ),
                .valid_o   ( aw_valid_dp_l                  ),
                .ready_i   ( aw_ready_dp_l && aw_valid_dp_l )
            );
% else:
            fall_through_register #(
                .T          (\
    % if one_write_port:
 write_meta_channel_t        )
    % else:
 write_meta_channel_tagged_t )
    % endif
            ) i_aw_fall_through_register (
                .clk_i      ( clk_i             ),
                .rst_ni     ( rst_ni            ),
                .testmode_i ( testmode_i        ),
                .clr_i      ( 1'b0              ),
                .valid_i    ( w_valid_l         ),
                .ready_o    ( aw_ready_l        ),
                .data_i     (\
    % if one_write_port:
 w_aw_req          ),
    % else:
 w_meta_req_tagged ),
    % endif
                .valid_o    ( aw_valid_dp_l     ),
                .ready_i    ( aw_ready_dp_l     ),
                .data_o     ( aw_req_dp_l       )
            );
% endif

            // the lane's datapath: AXI reads only (the AR goes through lane 0)
            idma_transport_layer_${name_uniqueifier} #(
                .NumAxInFlight               ( NumAxInFlight               ),
                .DataWidth                   ( DataWidth                   ),
                .BufferDepth                 ( BufferDepth                 ),
                .MaskInvalidData             ( MaskInvalidData             ),
                .PrintFifoInfo               ( PrintFifoInfo               ),
                .r_dp_req_t                  ( r_dp_req_t                  ),
                .w_dp_req_t                  ( w_dp_req_t                  ),
                .r_dp_rsp_t                  ( r_dp_rsp_t                  ),
                .w_dp_rsp_t                  ( w_dp_rsp_t                  ),
                .write_meta_channel_t        ( write_meta_channel_t        ),
% if not one_write_port:
                .write_meta_channel_tagged_t ( write_meta_channel_tagged_t ),
% endif
                .read_meta_channel_t         ( read_meta_channel_t         )\
% if not one_read_port:
,
                .read_meta_channel_tagged_t  ( read_meta_channel_tagged_t  )\
% endif
% for protocol in used_protocols:
,
    % if database[protocol]['read_slave'] == 'true':
        % if (protocol in used_read_protocols) and (protocol in used_write_protocols):
                .${protocol}_read_req_t              ( ${protocol}_read_req_t              ),
                .${protocol}_read_rsp_t              ( ${protocol}_read_rsp_t              ),
                .${protocol}_write_req_t             ( ${protocol}_write_req_t             ),
                .${protocol}_write_rsp_t             ( ${protocol}_write_rsp_t             )\
        % elif protocol in used_read_protocols:
                .${protocol}_read_req_t              ( ${protocol}_read_req_t              ),
                .${protocol}_read_rsp_t              ( ${protocol}_read_rsp_t              )\
        % else:
                .${protocol}_write_req_t             ( ${protocol}_write_req_t             ),
                .${protocol}_write_rsp_t             ( ${protocol}_write_rsp_t             )\
        % endif
    % else:
                .${protocol}_req_t                   ( ${protocol}_req_t                   ),
                .${protocol}_rsp_t                   ( ${protocol}_rsp_t                   )\
    % endif
% endfor

            ) i_idma_transport_layer (
                .clk_i           ( clk_i                )\
% for protocol in used_read_protocols:
,
% if database[protocol]['passive_req'] == 'true':
                .${protocol}_read_req_i  ( '0                       ),
                .${protocol}_read_rsp_o  ( /* NOT CONNECTED */      )\
% elif protocol == 'axi':
                .${protocol}_read_req_o  ( ln_axi_read_req[l]       ),
                .${protocol}_read_rsp_i  ( ln_axi_read_rsp[l]       )\
% else:
                .${protocol}_read_req_o  ( /* NOT CONNECTED */      ),
                .${protocol}_read_rsp_i  ( '0                       )\
% endif
% endfor
% for protocol in used_write_protocols:
,
% if protocol in ['obi', 'init']:
                .${protocol}_write_req_o ( ln_${protocol}_write_req[l] ),
                .${protocol}_write_rsp_i ( ln_${protocol}_write_rsp[l] )\
% else:
                .${protocol}_write_req_o ( /* NOT CONNECTED */      ),
                .${protocol}_write_rsp_i ( '0                       )\
% endif
% endfor
,
                .rst_ni          ( rst_ni                 ),
                .testmode_i      ( testmode_i             ),
                .r_dp_req_i      ( r_dp_req_out_l         ),
                .r_dp_valid_i    ( r_dp_req_out_valid_l   ),
                .r_dp_ready_o    ( r_dp_req_out_ready_l   ),
                .r_dp_rsp_o      ( r_dp_rsp_l             ),
                .r_dp_valid_o    ( r_dp_rsp_valid_l       ),
                .r_dp_ready_i    ( 1'b1                   ),
                .w_dp_req_i      ( w_dp_req_out_l         ),
                .w_dp_valid_i    ( w_dp_req_out_valid_l   ),
                .w_dp_ready_o    ( w_dp_req_out_ready_l   ),
                .w_dp_rsp_o      ( w_dp_rsp_l             ),
                .w_dp_valid_o    ( w_dp_rsp_valid_l       ),
                .w_dp_ready_i    ( 1'b1                   ),
                .ar_req_i        ( '0                     ),
                .ar_valid_i      ( 1'b0                   ),
                .ar_ready_o      ( /* NOT CONNECTED */    ),
                .aw_req_i        ( aw_req_dp_l            ),
                .aw_valid_i      ( aw_valid_dp_l          ),
                .aw_ready_o      ( aw_ready_dp_l          ),
                .dp_poison_i     ( dp_poison              ),
                .r_dp_busy_o     ( ln_r_dp_busy[l]        ),
                .w_dp_busy_o     ( ln_w_dp_busy[l]        ),
                .buffer_busy_o   ( ln_buffer_busy[l]      ),
                .r_chan_ready_o  ( r_chan_ready_l         ),
                .r_chan_valid_o  ( r_chan_valid_l         )
            );
        end

        //--------------------------------------
        // AXI read port
        //--------------------------------------
        // the AR comes from lane 0; each R beat goes to the lane its ID names
        assign r_lane = lane_t'(axi_read_rsp_i.r.id);

        always_comb begin : proc_axi_read_port
            axi_read_req_o         = ln_axi_read_req[0];
            axi_read_req_o.r_ready = 1'b0;
            for (int unsigned l = 0; l < NumReadRegions; l++) begin
                ln_axi_read_rsp[l]         = axi_read_rsp_i;
                ln_axi_read_rsp[l].r_valid = axi_read_rsp_i.r_valid & (r_lane == lane_t'(l));
                if (l != 0) begin
                    ln_axi_read_rsp[l].ar_ready = 1'b0;
                end
                if (r_lane == lane_t'(l)) begin
                    axi_read_req_o.r_ready = ln_axi_read_req[l].r_ready;
                end
            end
        end

        //--------------------------------------
        // OBI write port
        //--------------------------------------
        // one lane at a time, kept until its request is granted (OBI keeps the address phase
        // stable until gnt); the responses come back in grant order, to the lane that wrote
        logic  [NumReadRegions-1:0] obi_w_req, obi_w_gnt;
        obi_req_t obi_w_sel;
        lane_t    obi_w_idx, obi_rsp_lane;
        logic     obi_owner_full, obi_owner_empty, obi_w_req_o;

        for (genvar l = 0; l < NumReadRegions; l++) begin : gen_obi_w_req
            assign obi_w_req[l] = ln_obi_write_req[l].req;
        end

        rr_arb_tree #(
            .NumIn     ( NumReadRegions ),
            .DataType  ( obi_req_t      ),
            .ExtPrio   ( 1'b0           ),
            .AxiVldRdy ( 1'b0           ),
            .LockIn    ( 1'b1           )
        ) i_obi_write_arb (
            .clk_i   ( clk_i                 ),
            .rst_ni  ( rst_ni                ),
            .flush_i ( 1'b0                  ),
            .rr_i    ( '0                    ),
            .req_i   ( obi_w_req             ),
            .gnt_o   ( obi_w_gnt             ),
            .data_i  ( ln_obi_write_req      ),
            .req_o   ( obi_w_req_o           ),
            .gnt_i   ( obi_write_rsp_i.gnt   ),
            .data_o  ( obi_w_sel             ),
            .idx_o   ( obi_w_idx             )
        );

        fifo_v3 #(
            .FALL_THROUGH ( 1'b0       ),
            .DEPTH        ( OwnerDepth ),
            .dtype        ( lane_t     )
        ) i_obi_write_owner (
            .clk_i      ( clk_i                                         ),
            .rst_ni     ( rst_ni                                        ),
            .flush_i    ( 1'b0                                          ),
            .testmode_i ( testmode_i                                    ),
            .full_o     ( obi_owner_full                                ),
            .empty_o    ( obi_owner_empty                               ),
            .usage_o    ( /* NOT CONNECTED */                           ),
            .data_i     ( obi_w_idx                                     ),
            .push_i     ( obi_w_req_o & obi_write_rsp_i.gnt             ),
            .data_o     ( obi_rsp_lane                                  ),
            .pop_i      ( obi_write_rsp_i.rvalid & obi_write_req_o.rready )
        );

        always_comb begin : proc_obi_write_port
            obi_write_req_o        = obi_w_sel;
            obi_write_req_o.req    = obi_w_req_o;
            obi_write_req_o.rready = ln_obi_write_req[obi_rsp_lane].rready;
            for (int unsigned l = 0; l < NumReadRegions; l++) begin
                ln_obi_write_rsp[l]        = obi_write_rsp_i;
                ln_obi_write_rsp[l].gnt    = obi_w_gnt[l];
                ln_obi_write_rsp[l].rvalid = obi_write_rsp_i.rvalid & ~obi_owner_empty &
                                             (obi_rsp_lane == lane_t'(l));
            end
        end
% if 'init' in used_write_protocols:

        //--------------------------------------
        // INIT write port (AXI to INIT: data discarded)
        //--------------------------------------
        // as the OBI write port: one lane at a time, responses in request order
        logic  [NumReadRegions-1:0] init_w_req, init_w_gnt;
        init_req_t init_w_sel;
        lane_t     init_w_idx, init_rsp_lane;
        logic      init_owner_full, init_owner_empty, init_w_req_o;

        for (genvar l = 0; l < NumReadRegions; l++) begin : gen_init_w_req
            assign init_w_req[l] = ln_init_write_req[l].req_valid;
        end

        rr_arb_tree #(
            .NumIn     ( NumReadRegions ),
            .DataType  ( init_req_t     ),
            .ExtPrio   ( 1'b0           ),
            .AxiVldRdy ( 1'b0           ),
            .LockIn    ( 1'b1           )
        ) i_init_write_arb (
            .clk_i   ( clk_i                       ),
            .rst_ni  ( rst_ni                      ),
            .flush_i ( 1'b0                        ),
            .rr_i    ( '0                          ),
            .req_i   ( init_w_req                  ),
            .gnt_o   ( init_w_gnt                  ),
            .data_i  ( ln_init_write_req           ),
            .req_o   ( init_w_req_o                ),
            .gnt_i   ( init_write_rsp_i.req_ready  ),
            .data_o  ( init_w_sel                  ),
            .idx_o   ( init_w_idx                  )
        );

        fifo_v3 #(
            .FALL_THROUGH ( 1'b0       ),
            .DEPTH        ( OwnerDepth ),
            .dtype        ( lane_t     )
        ) i_init_write_owner (
            .clk_i      ( clk_i                                               ),
            .rst_ni     ( rst_ni                                              ),
            .flush_i    ( 1'b0                                                ),
            .testmode_i ( testmode_i                                          ),
            .full_o     ( init_owner_full                                     ),
            .empty_o    ( init_owner_empty                                    ),
            .usage_o    ( /* NOT CONNECTED */                                 ),
            .data_i     ( init_w_idx                                          ),
            .push_i     ( init_w_req_o & init_write_rsp_i.req_ready           ),
            .data_o     ( init_rsp_lane                                       ),
            .pop_i      ( init_write_rsp_i.rsp_valid & init_write_req_o.rsp_ready )
        );

        always_comb begin : proc_init_write_port
            init_write_req_o           = init_w_sel;
            init_write_req_o.req_valid = init_w_req_o;
            init_write_req_o.rsp_ready = ln_init_write_req[init_rsp_lane].rsp_ready;
            for (int unsigned l = 0; l < NumReadRegions; l++) begin
                ln_init_write_rsp[l]           = init_write_rsp_i;
                ln_init_write_rsp[l].req_ready = init_w_gnt[l];
                ln_init_write_rsp[l].rsp_valid = init_write_rsp_i.rsp_valid & ~init_owner_empty &
                                                 (init_rsp_lane == lane_t'(l));
            end
        end
% endif

        //--------------------------------------
        // Busy
        //--------------------------------------
        assign busy_o.r_dp_busy   = |ln_r_dp_busy;
        assign busy_o.w_dp_busy   = (|ln_w_dp_busy) | ~order_empty;
        assign busy_o.buffer_busy = |ln_buffer_busy;

        //--------------------------------------
        // Assertions
        //--------------------------------------
        `IDMA_NONSYNTH_BLOCK(
        // a transfer reads from one region only
        transfer_in_one_region : assert property (@(posedge clk_i) disable iff (!rst_ni)
            (order_push & (idma_req_i.opt.src_protocol == idma_pkg::AXI) &
             (idma_req_i.length != '0)) |->
            (region_of(idma_req_i.src_addr) ==
             region_of(idma_req_i.src_addr + addr_t'(idma_req_i.length) - addr_t'(1))))
            else $error("A transfer reads across a read region boundary!");
        // only the write ports the lanes have
        lane_write_protocol : assert property (@(posedge clk_i) disable iff (!rst_ni)
            (order_push & (lane_d != '0)) |->
            (idma_req_i.opt.dst_protocol inside {idma_pkg::OBI\
% if 'init' in used_write_protocols:
, idma_pkg::INIT\
% endif
}))
            else $error("A transfer of a read region > 0 must write through OBI or INIT!");
        // every R beat names a lane
        r_id_in_range : assert property (@(posedge clk_i) disable iff (!rst_ni)
            axi_read_rsp_i.r_valid |-> (axi_read_rsp_i.r.id < NumReadRegions))
            else $error("An R beat with an ID that names no read region!");
        // the owner queues never overflow
        obi_owner_room : assert property (@(posedge clk_i) disable iff (!rst_ni)
            (obi_w_req_o & obi_write_rsp_i.gnt) |-> ~obi_owner_full)
            else $error("OBI write owner queue overflow!");
% if 'init' in used_write_protocols:
        init_owner_room : assert property (@(posedge clk_i) disable iff (!rst_ni)
            (init_w_req_o & init_write_rsp_i.req_ready) |-> ~init_owner_full)
            else $error("INIT write owner queue overflow!");
% endif
        )

    end else begin : gen_one_lane
        assign leg_valid          = req_valid;
        assign req_ready_o        = leg_ready;
        assign r_valid_dp         = r_valid;
        assign r_valid_ar         = r_valid_dp;
        assign r_ar_req           = r_req.ar_req;
        assign r_ready            = r_dp_req_in_ready & ar_ready;
        assign w_valid_dp         = w_valid;
        assign w_ready            = w_ready_dp;
        assign w_dp_rsp_ready     = rsp_ready;
        assign w_aw_req           = w_req.aw_req;
        assign w_last_push        = w_valid_dp & w_ready_dp;
        assign w_last_pop         = w_dp_rsp_valid & w_dp_rsp_ready;
        assign axi_read_req_o     = tl_axi_read_req;
        assign obi_write_req_o    = tl_obi_write_req;
        assign tl_axi_read_rsp    = axi_read_rsp_i;
        assign tl_obi_write_rsp   = obi_write_rsp_i;
% if 'init' in used_write_protocols:
        assign init_write_req_o   = tl_init_write_req;
        assign tl_init_write_rsp  = init_write_rsp_i;
% endif
        assign idma_rsp.last      = w_super_last;
        assign rsp_valid          = w_dp_rsp_valid & w_last_burst;
        assign busy_o.r_dp_busy   = tl_r_dp_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy;
        assign busy_o.buffer_busy = tl_buffer_busy;
    end
% else:
    // read regions not available: this backend has no AXI read and OBI write port
    assign r_valid_dp  = r_valid;
    assign r_valid_ar  = r_valid_dp;
    assign r_ar_req    = r_req.ar_req;
    assign w_valid_dp  = w_valid;
% if wregion_capable:

    //--------------------------------------
    // Write regions
    //--------------------------------------
    if (NumWriteRegions > 32'd1) begin : gen_write_regions
        // Write regions: the AXI writes of a transfer whose destination is in region r carry the
        // AXI ID r. A region answers its own B in order, the regions not in order with each other.
        // The W data follows the AW order, so the datapath stays as it is; only the completion
        // changes. Each lane has its own last-flag store, pushed with the write bursts of its
        // transfers and popped by their responses: lane r < NumWriteRegions by the B of ID r,
        // lane OtherLane by the responses of the other write ports (e.g. INIT), which answer in
        // their own order. The transport layer passes the responses on in the order of the
        // protocols of the bursts, but takes any B for an AXI turn, so a response of another port
        // can overtake an older AXI write: it must not pop an AXI lane. A one-bit queue of the
        // protocol of each burst, popped by each response, tells the two apart.
        // A lane completes its transfers in order: it counts them, and a queue of the lane of
        // each transfer, in launch order, reports them in launch order.
        localparam bit          HasOtherWrites = 1'b${'1' if len(used_write_protocols) > 1 else '0'};
        localparam int unsigned NumLanes   = NumWriteRegions + 32'(HasOtherWrites);
        localparam int unsigned OtherLane  = NumWriteRegions;   // used if HasOtherWrites
        localparam int unsigned LaneWidth  = cf_math_pkg::idx_width(NumLanes);
        localparam int unsigned OrderDepth = MetaFifoDepth;
        localparam int unsigned CntWidth   = $clog2(OrderDepth + 1);
        typedef logic [LaneWidth-1:0] lane_t;
        typedef logic [CntWidth-1:0]  cnt_t;

        // region of an address: the first region r > 0 that holds it, else 0
        function automatic lane_t region_of(addr_t addr);
            region_of = '0;
            for (int unsigned r = NumWriteRegions - 1; r > 0; r--) begin
                if ((addr >= WriteRegionStart[r]) && (addr < WriteRegionEnd[r])) begin
                    region_of = lane_t'(r);
                end
            end
        endfunction

        lane_t lane_d, lane_q, head_lane, rsp_lane;
        logic  order_full, order_empty, order_push, order_pop, head_super_last;
        logic  rsp_is_axi, proto_full, proto_empty, burst_push;
        logic  [NumLanes-1:0] ln_last_ready, ln_done;
        cnt_t  [NumLanes-1:0] done_cnt_d, done_cnt_q;

        //--------------------------------------
        // Transfers: lane and launch order
        //--------------------------------------
        // AXI destination: its region; any other write port: OtherLane
        assign lane_d = (idma_req_i.opt.dst_protocol == idma_pkg::AXI) ?
                        region_of(idma_req_i.dst_addr) :
                        (HasOtherWrites ? lane_t'(OtherLane) : '0);

        // a transfer is taken when its region can be queued in the launch order
        assign leg_valid   = req_valid & ~order_full;
        assign req_ready_o = leg_ready & ~order_full;
        assign order_push  = leg_valid & leg_ready;

        `FFL(lane_q, lane_d, order_push, '0, clk_i, rst_ni)

        fifo_v3 #(
            .FALL_THROUGH ( 1'b0                ),
            .DEPTH        ( OrderDepth          ),
            .dtype        ( logic [LaneWidth:0] )
        ) i_launch_order (
            .clk_i      ( clk_i                         ),
            .rst_ni     ( rst_ni                        ),
            .flush_i    ( 1'b0                          ),
            .testmode_i ( testmode_i                    ),
            .full_o     ( order_full                    ),
            .empty_o    ( order_empty                   ),
            .usage_o    ( /* NOT CONNECTED */           ),
            .data_i     ( {idma_req_i.opt.last, lane_d} ),
            .push_i     ( order_push                    ),
            .data_o     ( {head_super_last, head_lane}  ),
            .pop_i      ( order_pop                     )
        );

        // the oldest transfer is reported once its region has completed it
        assign rsp_valid     = ~order_empty & (done_cnt_q[head_lane] != '0);
        assign idma_rsp.last = head_super_last;
        assign order_pop     = rsp_valid & rsp_ready;

        always_comb begin : proc_done_cnt
            for (int unsigned l = 0; l < NumLanes; l++) begin
                done_cnt_d[l] = done_cnt_q[l] + cnt_t'(ln_done[l]) -
                                cnt_t'(order_pop & (head_lane == lane_t'(l)));
            end
        end

        `FF(done_cnt_q, done_cnt_d, '0, clk_i, rst_ni)

        //--------------------------------------
        // Write bursts and responses
        //--------------------------------------
        // the AW of every AXI write burst carries the region of its transfer as ID
        always_comb begin : proc_aw_id
            w_aw_req = w_req.aw_req;
            if (w_req.w_dp_req.dst_protocol == idma_pkg::AXI) begin
                w_aw_req.axi.aw_chan.id = id_t'(lane_q);
            end
        end

        // a write burst leaves the legalizer
        assign burst_push = w_valid & w_ready;

        // protocol of each burst, in the order of the transport layer: tells whether the next
        // response is a B (AXI) or the response of another write port
        if (HasOtherWrites) begin : gen_proto_order
            fifo_v3 #(
                .FALL_THROUGH ( 1'b0          ),
                .DEPTH        ( MetaFifoDepth ),
                .dtype        ( logic         )
            ) i_proto_order (
                .clk_i      ( clk_i                                                  ),
                .rst_ni     ( rst_ni                                                 ),
                .flush_i    ( 1'b0                                                   ),
                .testmode_i ( testmode_i                                             ),
                .full_o     ( proto_full                                             ),
                .empty_o    ( proto_empty                                            ),
                .usage_o    ( /* NOT CONNECTED */                                    ),
                .data_i     ( w_req.w_dp_req.dst_protocol == idma_pkg::AXI           ),
                .push_i     ( burst_push                                             ),
                .data_o     ( rsp_is_axi                                             ),
                .pop_i      ( w_dp_rsp_valid                                         )
            );
        end else begin : gen_no_proto_order
            assign proto_full  = 1'b0;
            assign proto_empty = 1'b0;
            assign rsp_is_axi  = 1'b1;
        end

        // a B belongs to the region its ID names; a response of another port to OtherLane
        assign rsp_lane = rsp_is_axi ? lane_t'(w_dp_rsp.id) : lane_t'(OtherLane);

        // write responses: always taken (counted in done_cnt_q)
        assign w_dp_rsp_ready = 1'b1;

        // lane 0 (region 0): the last-flag store above
        assign w_last_push      = burst_push & (lane_q == '0);
        assign w_last_pop       = w_dp_rsp_valid & (rsp_lane == '0);
        assign ln_last_ready[0] = w_last_ready;
        assign ln_done[0]       = w_last_pop & w_last_burst;

        // lanes 1 and up: regions 1 and up, then OtherLane
        for (genvar l = 1; l < NumLanes; l++) begin : gen_lane
            logic last_burst_l;
            assign ln_done[l] = w_dp_rsp_valid & (rsp_lane == lane_t'(l)) & last_burst_l;

            stream_fifo_optimal_wrap #(
                .Depth        ( MetaFifoDepth ),
                .type_t       ( logic         ),
                .PrintInfo    ( PrintFifoInfo )
            ) i_w_last (
                .clk_i      ( clk_i                                      ),
                .rst_ni     ( rst_ni                                     ),
                .testmode_i ( testmode_i                                 ),
                .flush_i    ( 1'b0                                       ),
                .usage_o    ( /* NOT CONNECTED */                        ),
                .data_i     ( w_req.last                                 ),
                .valid_i    ( burst_push & (lane_q == lane_t'(l))        ),
                .ready_o    ( ln_last_ready[l]                           ),
                .data_o     ( last_burst_l                               ),
                .valid_o    ( /* NOT CONNECTED */                        ),
                .ready_i    ( w_dp_rsp_valid & (rsp_lane == lane_t'(l))  )
            );
        end

        // the legalizer only offers a write burst when its queues are ready
        assign w_ready = w_dp_req_in_ready & aw_ready & ln_last_ready[lane_q] & ~proto_full;

        assign busy_o.r_dp_busy   = tl_r_dp_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy | ~order_empty;
        assign busy_o.buffer_busy = tl_buffer_busy;

        //--------------------------------------
        // Assertions
        //--------------------------------------
        `IDMA_NONSYNTH_BLOCK(
        // a transfer writes into one region only
        transfer_in_one_region : assert property (@(posedge clk_i) disable iff (!rst_ni)
            (order_push & (idma_req_i.opt.dst_protocol == idma_pkg::AXI) &
             (idma_req_i.length != '0)) |->
            (region_of(idma_req_i.dst_addr) ==
             region_of(idma_req_i.dst_addr + addr_t'(idma_req_i.length) - addr_t'(1))))
            else $error("A transfer writes across a write region boundary!");
        // every B names a region
        b_id_in_range : assert property (@(posedge clk_i) disable iff (!rst_ni)
            (w_dp_rsp_valid & rsp_is_axi) |-> (w_dp_rsp.id < NumWriteRegions))
            else $error("A write response with an ID that names no write region!");
        // every response answers a burst the protocol queue knows
        rsp_has_burst : assert property (@(posedge clk_i) disable iff (!rst_ni)
            w_dp_rsp_valid |-> ~proto_empty)
            else $error("A write response without a write burst in the protocol queue!");
        )

    end else begin : gen_one_write_lane
        assign leg_valid          = req_valid;
        assign req_ready_o        = leg_ready;
        assign w_ready            = w_ready_dp;
        assign w_dp_rsp_ready     = rsp_ready;
        assign w_aw_req           = w_req.aw_req;
        assign w_last_push        = w_valid_dp & w_ready_dp;
        assign w_last_pop         = w_dp_rsp_valid & w_dp_rsp_ready;
        assign idma_rsp.last      = w_super_last;
        assign rsp_valid          = w_dp_rsp_valid & w_last_burst;
        assign busy_o.r_dp_busy   = tl_r_dp_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy;
        assign busy_o.buffer_busy = tl_buffer_busy;
    end
% else:
    // write regions not available: this backend has no AXI write port, or has read regions
    assign leg_valid   = req_valid;
    assign req_ready_o = leg_ready;
    assign w_aw_req    = w_req.aw_req;
    assign w_last_push = w_valid_dp & w_ready_dp;
    assign w_last_pop  = w_dp_rsp_valid & w_dp_rsp_ready;
% endif
% endif

    //--------------------------------------
    // R-AW channel coupler
    //--------------------------------------
% if not one_write_port:
    always_comb begin : assign_tagged_w_req // need to have an always_comb block for Questa to not crap itself
        w_meta_req_tagged.dst_protocol = w_req.w_dp_req.dst_protocol;
        w_meta_req_tagged.aw_req = w_aw_req;
    end
% endif

    if (RAWCouplingAvail) begin : gen_r_aw_coupler
% if one_read_port and one_write_port and (used_read_protocols[0] == used_write_protocols[0]):
        // instantiate the channel coupler
        idma_channel_coupler #(
            .NumAxInFlight   ( NumAxInFlight               ),
            .AddrWidth       ( AddrWidth                   ),
            .UserWidth       ( UserWidth                   ),
            .AxiIdWidth      ( AxiIdWidth                  ),
            .PrintFifoInfo   ( PrintFifoInfo               ),
            .axi_aw_chan_t   (\
% if one_write_port:
 write_meta_channel_t        )
% else:
 write_meta_channel_tagged_t )
% endif
        ) i_idma_channel_coupler (
            .clk_i            ( clk_i                       ),
            .rst_ni           ( rst_ni                      ),
            .testmode_i       ( testmode_i                  ),
            .r_rsp_valid_i    ( r_chan_valid                ),
            .r_rsp_ready_i    ( r_chan_ready                ),
            .r_rsp_first_i    ( r_dp_rsp.first              ),
            .r_decouple_aw_i  ( r_dp_req_out.decouple_aw    ),
            .aw_decouple_aw_i ( \
% if one_write_port:
w_req.decouple_aw\
% else:
w_req.decouple_aw || (w_req.w_dp_req.dst_protocol inside {\
    % for index, protocol in enumerate(used_non_bursting_write_protocols):
 idma_pkg::${database[protocol]['protocol_enum']}\
        % if index != len(used_non_bursting_write_protocols)-1:
,\
        % endif
    % endfor
 })\
% endif
 ),
            .aw_req_i         (\
% if one_write_port:
 w_aw_req                    ),
% else:           
 w_meta_req_tagged           ),
% endif
            .aw_valid_i       ( w_valid_dp                  ),
            .aw_ready_o       ( aw_ready                    ),
            .aw_req_o         ( aw_req_dp                   ),
            .aw_valid_o       ( aw_valid_dp                 ),
            .aw_ready_i       ( aw_ready_dp                 ),
            .busy_o           ( busy_o.raw_coupler_busy     )
        );
% else:
        `IDMA_NONSYNTH_BLOCK(
        initial begin
            $fatal(1, "Channel Coupler only implemented for AXI DMAs!");
        end
        )
% endif
    end else begin : gen_r_aw_bypass
% if combined_aw_and_w:
        // Atleast one write protocol uses combined aw and w -> Need to buffer read meta requests
        // As a write could depend on up to two reads
        stream_fifo_optimal_wrap #(
            .Depth        ( 2                    ),
            .type_t       (\
    % if one_write_port:
 write_meta_channel_t ),
    % else:
 write_meta_channel_tagged_t ),
    % endif
            .PrintInfo    ( PrintFifoInfo        )
        ) i_aw_fifo (
            .clk_i,
            .rst_ni,
            .testmode_i,
            .flush_i   ( 1'b0                       ),
            .usage_o   ( /* NOT CONNECTED */        ),
            .data_i    ( \
    % if one_write_port:
 w_aw_req                  ),
    % else:
 w_meta_req_tagged         ),
    % endif
            .valid_i   ( w_valid_dp && aw_ready     ),
            .ready_o   ( aw_ready                   ),
            .data_o    ( aw_req_dp                  ),
            .valid_o   ( aw_valid_dp                ),
            .ready_i   ( aw_ready_dp && aw_valid_dp )
        );
% else:
        // Add fall-through register to allow the input to be ready if the output is not. This
        // does not add a cycle of delay
        fall_through_register #(
            .T          (\
    % if one_write_port:
 write_meta_channel_t        )
    % else:
 write_meta_channel_tagged_t )
    % endif
        ) i_aw_fall_through_register (
            .clk_i      ( clk_i             ),
            .rst_ni     ( rst_ni            ),
            .testmode_i ( testmode_i        ),
            .clr_i      ( 1'b0              ),
            .valid_i    ( w_valid_dp        ),
            .ready_o    ( aw_ready          ),
            .data_i     (\
    % if one_write_port:
 w_aw_req          ),
    % else:
 w_meta_req_tagged ),
    % endif
            .valid_o    ( aw_valid_dp       ),
            .ready_i    ( aw_ready_dp       ),
            .data_o     ( aw_req_dp         )
        );
% endif

        // no unit: not busy
        assign busy_o.raw_coupler_busy = 1'b0;
    end


    //--------------------------------------
    // Assertions
    //--------------------------------------
    `IDMA_NONSYNTH_BLOCK(
    initial begin : proc_assert_params
        axi_addr_width : assert(AddrWidth >= 32'd12) else
            $fatal(1, "Parameter AddrWidth has to be >= 12!");
        axi_id_width   : assert(AxiIdWidth > 32'd0) else
            $fatal(1, "Parameter AxiIdWidth has to be > 0!");
        axi_data_width : assert(DataWidth inside {32'd16, 32'd32, 32'd64, 32'd128, 32'd256,
                                                  32'd512, 32'd1024}) else
            $fatal(1, "Parameter DataWidth has to be at least 16 and inside the AXI4 spec!");
        axi_user_width : assert(UserWidth > 32'd0) else
            $fatal(1, "Parameter UserWidth has to be > 0!");
        num_ax_in_flight : assert(NumAxInFlight > 32'd1) else
            $fatal(1, "Parameter NumAxInFlight has to be > 1!");
        buffer_depth : assert(BufferDepth > 32'd1) else
            $fatal(1, "Parameter BufferDepth has to be > 1!");
        tf_len_width : assert(TFLenWidth >= 32'd12) else
            $fatal(1, "Parameter BufferDepth has to be >= 12!");
        tf_len_width_max : assert(TFLenWidth <= AddrWidth) else
            $fatal(1, "Parameter TFLenWidth has to be <= AddrWidth!");
% if region_capable:
        read_regions : assert(NumReadRegions == 32'd1 || (HardwareLegalizer &&
            ErrorCap == idma_pkg::NO_ERROR_HANDLING && !RAWCouplingAvail &&
            $clog2(NumReadRegions) <= AxiIdWidth)) else
            $fatal(1, "NumReadRegions > 1 needs HardwareLegalizer, no error handling, no R-AW coupler and $clog2(NumReadRegions) <= AxiIdWidth!");
        read_regions_min : assert(NumReadRegions >= 32'd1) else
            $fatal(1, "NumReadRegions has to be >= 1!");
        write_regions : assert(NumWriteRegions == 32'd1) else
            $fatal(1, "NumWriteRegions > 1 needs an AXI write port and no read regions!");
% elif wregion_capable:
        read_regions : assert(NumReadRegions == 32'd1) else
            $fatal(1, "NumReadRegions > 1 needs an AXI read and an OBI write port!");
        write_regions : assert(NumWriteRegions == 32'd1 || (HardwareLegalizer &&
            ErrorCap == idma_pkg::NO_ERROR_HANDLING && !RAWCouplingAvail &&
            $clog2(NumWriteRegions) <= AxiIdWidth)) else
            $fatal(1, "NumWriteRegions > 1 needs HardwareLegalizer, no error handling, no R-AW coupler and $clog2(NumWriteRegions) <= AxiIdWidth!");
        write_regions_min : assert(NumWriteRegions >= 32'd1) else
            $fatal(1, "NumWriteRegions has to be >= 1!");
% else:
        read_regions : assert(NumReadRegions == 32'd1) else
            $fatal(1, "NumReadRegions > 1 needs an AXI read and an OBI write port!");
        write_regions : assert(NumWriteRegions == 32'd1) else
            $fatal(1, "NumWriteRegions > 1 needs an AXI write port and no read regions!");
% endif
    end
    )

endmodule
