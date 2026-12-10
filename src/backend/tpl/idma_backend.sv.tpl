// Copyright 2023 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// Authors:
// - Thomas Benz <tbenz@iis.ee.ethz.ch>
// - Tobias Senti <tsenti@ethz.ch>

`include "axi/typedef.svh"
`include "common_cells/registers.svh"
`include "idma/guard.svh"
<% route_capable = ('axi' in used_read_protocols) and ('obi' in used_write_protocols) %>
<% wroute_capable = ('axi' in used_write_protocols) and not route_capable %>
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
    /// Route the read data by AXI ID (backends with an AXI read and an OBI write port only):
    /// AXI to OBI transfers, and AXI to INIT ones (discard), then accept AXI read data in any
    /// order (`idma_route_axi_obi`).
    /// Needs the hardware legalizer, no error handling and `$clog2(NumAxInFlight) <= AxiIdWidth`
    parameter bit RouteReadsById             = 1'b0,
    /// Route the write responses by AXI ID (backends with an AXI write port and without
    /// `RouteReadsById` support only): every AXI write burst in flight has its own AXI ID (its
    /// slot, 0 to `NumAxInFlight`-1), so the B responses may come back in any order.
    /// Needs no error handling and `$clog2(NumAxInFlight) <= AxiIdWidth`
    parameter bit RouteWritesById            = 1'b0,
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
    /// - `num_beats`: The number of beats this burst consist of, minus one (the AXI `len`)
    /// - `is_single`: Is this transfer just one beat long? `(len == 0)`
    typedef struct packed {
        idma_pkg::protocol_e src_protocol;
        offset_t             offset;
        offset_t             tailer;
        offset_t             shift;
        logic                decouple_aw;
        axi_pkg::len_t       num_beats;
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
    /// - `id`: The ID from the B channel of the AXI4 manager interface ('0 for other protocols)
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

    // legalizer handshake, behind the wait for a change of path (route by ID)
    logic leg_valid, leg_ready;
    // read burst: destination address and last burst of the 1D transfer (route by ID)
    logic [AddrWidth-1:0] r_dst_addr;
    logic                 r_last;
    // read burst to the datapath (the ones not routed by ID)
    logic r_valid_dp;
    // the last flag store holds a write burst
    logic w_last_valid;
    // last flag store handshake
    logic w_last_push, w_last_pop;
    // AW of the write burst leaving the legalizer (its ID is the slot with route writes by ID)
    write_meta_channel_t w_aw_req;
% if route_capable:

    // transport layer ports and busy flags, before the router by ID takes the ports over
    axi_req_t tl_axi_read_req;
    axi_rsp_t tl_axi_read_rsp;
    obi_req_t tl_obi_write_req;
    obi_rsp_t tl_obi_write_rsp;
    logic     tl_r_dp_busy, tl_w_dp_busy, tl_buffer_busy;
% elif wroute_capable:

    // transport layer busy flags, before the write routing by ID adds its own
    logic tl_r_dp_busy, tl_w_dp_busy, tl_buffer_busy;
    // response to the frontend and write response handshake, without error handler
    logic wr_rsp_valid, wr_rsp_last, wr_dp_rsp_ready;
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
            .RouteReadsById    ( RouteReadsById    ),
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
            .r_dst_addr_o ( r_dst_addr        ),
            .r_last_o     ( r_last            ),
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

        // every request is one burst; no routing by ID without the legalizer
        assign r_dst_addr = '0;
        assign r_last     = 1'b1;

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
            num_beats:   len,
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
% if route_capable:
    // (r_ready: see "Route by ID" below)
% else:
    assign r_ready = r_dp_req_in_ready & ar_ready;
% endif
% if wroute_capable:
    // (w_ready: see "Route writes by ID" below)
% else:
    assign w_ready = w_dp_req_in_ready & aw_ready & w_last_ready;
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
% if route_capable:
        // idma_rsp.last and rsp_valid: see "Route by ID" below
% elif wroute_capable:
        // see "Route writes by ID" below
        assign idma_rsp.last      = wr_rsp_last;
        assign rsp_valid          = wr_rsp_valid;
% else:
        assign idma_rsp.last      = w_super_last;
        assign rsp_valid          = w_dp_rsp_valid & w_last_burst;
% endif
        assign eh_req_ready_o     = 1'b0;
        assign legalizer_flush    = 1'b0;
        assign legalizer_kill     = 1'b0;
        assign dp_poison          = 1'b0;
        assign r_dp_rsp_ready     = rsp_ready;
% if wroute_capable:
        assign w_dp_rsp_ready     = wr_dp_rsp_ready;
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
        .valid_i    ( w_valid             ),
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
        r_meta_req_tagged.ar_req       = r_req.ar_req;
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
        .valid_i    ( r_valid_dp        ),
        .ready_o    ( ar_ready          ),
        .data_i     (\
% if one_read_port:
 r_req.ar_req\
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
% elif route_capable and protocol == 'axi':
        .${protocol}_read_req_o  ( tl_${protocol}_read_req      ),
        .${protocol}_read_rsp_i  ( tl_${protocol}_read_rsp      )\
% else:
        .${protocol}_read_req_o  ( ${protocol}_read_req_o       ),
        .${protocol}_read_rsp_i  ( ${protocol}_read_rsp_i       )\
% endif
% endfor
% for protocol in used_write_protocols:
,
% if route_capable and protocol == 'obi':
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
% if route_capable or wroute_capable:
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
    // Route by ID
    //--------------------------------------
% if route_capable:
    if (RouteReadsById) begin : gen_route
        // AXI to OBI transfers go through the router: their read data may come back in any order.
        // So do AXI to INIT transfers, whose data is discarded (the INIT write port is not used).
        // The two paths complete independently, so a transfer of the other path waits until the
        // current one is idle: the responses stay in order.
        logic     req_route, route_mode_q, route_wait, path_idle;
        logic     route_ready, route_busy, route_rsp_valid, route_rsp_super_last;
        axi_req_t route_axi_read_req;
        axi_rsp_t route_axi_read_rsp;
        obi_req_t route_obi_write_req;
        obi_rsp_t route_obi_write_rsp;

        assign req_route = (idma_req_i.opt.src_protocol == idma_pkg::AXI) &
                           (idma_req_i.opt.dst_protocol inside {idma_pkg::OBI\
% if 'init' in used_write_protocols:
, idma_pkg::INIT\
% endif
});

        assign path_idle = route_mode_q ?
            (~busy_o.r_leg_busy & ~route_busy) :
            (~busy_o.r_leg_busy & ~busy_o.w_leg_busy & ~tl_r_dp_busy & ~tl_w_dp_busy &
             ~tl_buffer_busy & ~w_last_valid);

        // zero-length transfers never reach the legalizer: they do not wait
        assign route_wait  = (idma_req_i.length != '0) & (req_route != route_mode_q) & ~path_idle;
        assign leg_valid   = req_valid & ~route_wait;
        assign req_ready_o = leg_ready & ~route_wait;

        `FFL(route_mode_q, req_route, req_valid & req_ready_o, 1'b0, clk_i, rst_ni)

        // read bursts: to the router or to the datapath
        assign r_valid_dp = r_valid & ~route_mode_q;
        assign r_ready    = route_mode_q ? route_ready : (r_dp_req_in_ready & ar_ready);

        idma_route_axi_obi #(
            .DataWidth        ( DataWidth           ),
            .AddrWidth        ( AddrWidth           ),
            .AxiIdWidth       ( AxiIdWidth          ),
            .NumSlots         ( NumAxInFlight       ),
            .NumTags          ( NumAxInFlight       ),
            .read_meta_chan_t ( read_meta_channel_t ),
            .axi_req_t        ( axi_req_t           ),
            .axi_rsp_t        ( axi_rsp_t           ),
            .obi_req_t        ( obi_req_t           ),
            .obi_rsp_t        ( obi_rsp_t           )
        ) i_idma_route_axi_obi (
            .clk_i            ( clk_i                    ),
            .rst_ni           ( rst_ni                   ),
            .testmode_i       ( testmode_i               ),
            .ar_req_i         ( r_req.ar_req             ),
            .offset_i         ( r_req.r_dp_req.offset    ),
            .tailer_i         ( r_req.r_dp_req.tailer    ),
            .dst_addr_i       ( r_dst_addr               ),
            .last_i           ( r_last                   ),
% if 'init' in used_write_protocols:
            .discard_i        ( w_req.w_dp_req.dst_protocol == idma_pkg::INIT ),
% else:
            .discard_i        ( 1'b0                     ),
% endif
            .super_last_i     ( w_req.super_last         ),
            .valid_i          ( r_valid & route_mode_q   ),
            .ready_o          ( route_ready              ),
            .rsp_valid_o      ( route_rsp_valid          ),
            .rsp_ready_i      ( rsp_ready                ),
            .rsp_super_last_o ( route_rsp_super_last     ),
            .axi_read_req_o   ( route_axi_read_req       ),
            .axi_read_rsp_i   ( route_axi_read_rsp       ),
            .obi_write_req_o  ( route_obi_write_req      ),
            .obi_write_rsp_i  ( route_obi_write_rsp      ),
            .busy_o           ( route_busy               )
        );

        // ports: the path of the transfers in flight owns them
        assign axi_read_req_o      = route_mode_q ? route_axi_read_req  : tl_axi_read_req;
        assign obi_write_req_o     = route_mode_q ? route_obi_write_req : tl_obi_write_req;
        assign route_axi_read_rsp  = route_mode_q ? axi_read_rsp_i  : '0;
        assign route_obi_write_rsp = route_mode_q ? obi_write_rsp_i : '0;
        assign tl_axi_read_rsp     = route_mode_q ? '0 : axi_read_rsp_i;
        assign tl_obi_write_rsp    = route_mode_q ? '0 : obi_write_rsp_i;

        // responses: one per 1D transfer, from the path in use
        assign idma_rsp.last = route_mode_q ? route_rsp_super_last : w_super_last;
        assign rsp_valid     = route_mode_q ? route_rsp_valid : (w_dp_rsp_valid & w_last_burst);

        assign busy_o.r_dp_busy   = tl_r_dp_busy | route_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy | route_busy;
        assign busy_o.buffer_busy = tl_buffer_busy;

    end else begin : gen_no_route
        assign leg_valid          = req_valid;
        assign req_ready_o        = leg_ready;
        assign r_valid_dp         = r_valid;
        assign r_ready            = r_dp_req_in_ready & ar_ready;
        assign axi_read_req_o     = tl_axi_read_req;
        assign obi_write_req_o    = tl_obi_write_req;
        assign tl_axi_read_rsp    = axi_read_rsp_i;
        assign tl_obi_write_rsp   = obi_write_rsp_i;
        assign idma_rsp.last      = w_super_last;
        assign rsp_valid          = w_dp_rsp_valid & w_last_burst;
        assign busy_o.r_dp_busy   = tl_r_dp_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy;
        assign busy_o.buffer_busy = tl_buffer_busy;
    end
% else:
    // not available: this backend has no AXI read and OBI write port
    assign r_valid_dp  = r_valid;
% if not wroute_capable:
    assign leg_valid   = req_valid;
    assign req_ready_o = leg_ready;
% endif
% endif

    //--------------------------------------
    // Route writes by ID
    //--------------------------------------
% if wroute_capable:
    if (RouteWritesById) begin : gen_route_writes
        // Every AXI write burst in flight has its own slot, whose index is the AXI ID of its AW: the
        // B responses may come back in any order (e.g. from different subordinates), a B marks
        // its slot as done. The W data follows the AW order, so the datapath stays as it is; only
        // the completion changes. The slots retire in launch order: a transfer whose last burst
        // retires has completed. The other write ports (e.g. INIT) answer in their own order: the
        // last-flag store above holds their bursts. The transport layer passes the responses on in
        // the order of the protocols of the bursts, but takes any B for an AXI turn, so a response
        // of another port can overtake an older AXI write: a one-bit queue of the protocol of each
        // burst, popped by each response, tells the two apart.
        // The AXI transfers and the other ones complete in order among themselves: each counts
        // them, and a queue of the kind of each transfer, in launch order, reports them in launch
        // order.
        localparam bit          HasOtherWrites = 1'b${'1' if len(used_write_protocols) > 1 else '0'};
        localparam int unsigned NumSlots   = NumAxInFlight;
        localparam int unsigned SlotWidth  = cf_math_pkg::idx_width(NumSlots);
        localparam int unsigned OrderDepth = MetaFifoDepth;
        localparam int unsigned CntWidth   = $clog2(OrderDepth + 1);
        typedef logic [SlotWidth-1:0] slot_t;
        typedef logic [CntWidth-1:0]  cnt_t;

        logic  order_full, order_empty, order_push, order_pop, head_is_axi, head_super_last;
        logic  burst_is_axi, burst_push, rsp_is_axi, proto_full, proto_empty;
        logic  slot_alloc, slot_retire, b_valid, axi_done, oth_done;
        slot_t tail_q, tail_d, head_q, head_d, b_slot;
        logic  [NumSlots-1:0] busy_d, busy_q, done_d, done_q, last_d, last_q;
        cnt_t  axi_cnt_d, axi_cnt_q, oth_cnt_d, oth_cnt_q;

        //--------------------------------------
        // Transfers: launch order
        //--------------------------------------
        // a transfer is taken when its kind can be queued in the launch order
        assign leg_valid   = req_valid & ~order_full;
        assign req_ready_o = leg_ready & ~order_full;
        assign order_push  = leg_valid & leg_ready;

        fifo_v3 #(
            .FALL_THROUGH ( 1'b0       ),
            .DEPTH        ( OrderDepth ),
            .dtype        ( logic[1:0] )
        ) i_launch_order (
            .clk_i      ( clk_i                                                            ),
            .rst_ni     ( rst_ni                                                           ),
            .flush_i    ( 1'b0                                                             ),
            .testmode_i ( testmode_i                                                       ),
            .full_o     ( order_full                                                       ),
            .empty_o    ( order_empty                                                      ),
            .usage_o    ( /* NOT CONNECTED */                                              ),
            .data_i     ( {idma_req_i.opt.last, idma_req_i.opt.dst_protocol == idma_pkg::AXI} ),
            .push_i     ( order_push                                                       ),
            .data_o     ( {head_super_last, head_is_axi}                                   ),
            .pop_i      ( order_pop                                                        )
        );

        // the oldest transfer is reported once its kind has completed it
        assign wr_rsp_valid = ~order_empty & (head_is_axi ? (axi_cnt_q != '0) : (oth_cnt_q != '0));
        assign wr_rsp_last  = head_super_last;
        assign order_pop    = wr_rsp_valid & rsp_ready;

        assign axi_cnt_d = axi_cnt_q + cnt_t'(axi_done) - cnt_t'(order_pop &  head_is_axi);
        assign oth_cnt_d = oth_cnt_q + cnt_t'(oth_done) - cnt_t'(order_pop & ~head_is_axi);

        `FF(axi_cnt_q, axi_cnt_d, '0, clk_i, rst_ni)
        `FF(oth_cnt_q, oth_cnt_d, '0, clk_i, rst_ni)

        //--------------------------------------
        // Write bursts and responses
        //--------------------------------------
        // a write burst leaves the legalizer
        assign burst_is_axi = w_req.w_dp_req.dst_protocol == idma_pkg::AXI;
        assign burst_push   = w_valid & w_ready;

        // the AW of every AXI write burst carries its slot as ID
        always_comb begin : proc_aw_id
            w_aw_req = w_req.aw_req;
            if (burst_is_axi) begin
                w_aw_req.axi.aw_chan.id = id_t'(tail_q);
            end
        end

        // protocol of each burst, in the order of the transport layer: tells whether the next
        // response is a B (AXI) or the response of another write port
        if (HasOtherWrites) begin : gen_proto_order
            fifo_v3 #(
                .FALL_THROUGH ( 1'b0          ),
                .DEPTH        ( MetaFifoDepth ),
                .dtype        ( logic         )
            ) i_proto_order (
                .clk_i      ( clk_i               ),
                .rst_ni     ( rst_ni              ),
                .flush_i    ( 1'b0                ),
                .testmode_i ( testmode_i          ),
                .full_o     ( proto_full          ),
                .empty_o    ( proto_empty         ),
                .usage_o    ( /* NOT CONNECTED */ ),
                .data_i     ( burst_is_axi        ),
                .push_i     ( burst_push          ),
                .data_o     ( rsp_is_axi          ),
                .pop_i      ( w_dp_rsp_valid      )
            );
        end else begin : gen_no_proto_order
            assign proto_full  = 1'b0;
            assign proto_empty = 1'b0;
            assign rsp_is_axi  = 1'b1;
        end

        // write responses: always taken (counted in axi_cnt_q and oth_cnt_q)
        assign wr_dp_rsp_ready = 1'b1;

        // the other write ports: the last-flag store above
        assign w_last_push = burst_push & ~burst_is_axi;
        assign w_last_pop  = w_dp_rsp_valid & ~rsp_is_axi;
        assign oth_done    = w_last_pop & w_last_burst;

        // AXI: the slots, taken at the tail, marked done by their B, retired at the head
        assign slot_alloc  = burst_push & burst_is_axi;
        assign b_valid     = w_dp_rsp_valid & rsp_is_axi;
        assign b_slot      = slot_t'(w_dp_rsp.id);
        assign slot_retire = busy_q[head_q] & done_q[head_q];
        assign axi_done    = slot_retire & last_q[head_q];

        assign tail_d = (tail_q == slot_t'(NumSlots - 1)) ? '0 : tail_q + slot_t'(1);
        assign head_d = (head_q == slot_t'(NumSlots - 1)) ? '0 : head_q + slot_t'(1);

        always_comb begin : proc_slots
            busy_d = busy_q;
            done_d = done_q;
            last_d = last_q;
            if (slot_retire) begin
                busy_d[head_q] = 1'b0;
            end
            if (b_valid) begin
                done_d[b_slot] = 1'b1;
            end
            if (slot_alloc) begin
                busy_d[tail_q] = 1'b1;
                done_d[tail_q] = 1'b0;
                last_d[tail_q] = w_req.last;
            end
        end

        `FF(busy_q, busy_d, '0, clk_i, rst_ni)
        `FF(done_q, done_d, '0, clk_i, rst_ni)
        `FF(last_q, last_d, '0, clk_i, rst_ni)
        `FFL(tail_q, tail_d, slot_alloc,  '0, clk_i, rst_ni)
        `FFL(head_q, head_d, slot_retire, '0, clk_i, rst_ni)

        // the legalizer only offers a write burst when its queues are ready: a free slot for an AXI
        // burst, room in the last-flag store for the others
        assign w_ready = w_dp_req_in_ready & aw_ready & ~proto_full &
                         (burst_is_axi ? ~busy_q[tail_q] : w_last_ready);

        assign busy_o.r_dp_busy   = tl_r_dp_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy | ~order_empty;
        assign busy_o.buffer_busy = tl_buffer_busy;

        //--------------------------------------
        // Assertions
        //--------------------------------------
        `IDMA_NONSYNTH_BLOCK(
        // every B names a slot waiting for its B
        b_id_names_pending_slot : assert property (@(posedge clk_i) disable iff (!rst_ni)
            b_valid |-> ((w_dp_rsp.id < NumSlots) && busy_q[b_slot] && !done_q[b_slot]))
            else $error("A write response with an ID that names no slot waiting for a B!");
        // every response answers a burst the protocol queue knows
        rsp_has_burst : assert property (@(posedge clk_i) disable iff (!rst_ni)
            w_dp_rsp_valid |-> ~proto_empty)
            else $error("A write response without a write burst in the protocol queue!");
        )

    end else begin : gen_no_route_writes
        assign leg_valid          = req_valid;
        assign req_ready_o        = leg_ready;
        assign w_ready            = w_dp_req_in_ready & aw_ready & w_last_ready;
        assign w_aw_req           = w_req.aw_req;
        assign w_last_push        = w_valid & w_ready;
        assign w_last_pop         = w_dp_rsp_valid & w_dp_rsp_ready;
        assign wr_dp_rsp_ready    = rsp_ready;
        assign wr_rsp_last        = w_super_last;
        assign wr_rsp_valid       = w_dp_rsp_valid & w_last_burst;
        assign busy_o.r_dp_busy   = tl_r_dp_busy;
        assign busy_o.w_dp_busy   = tl_w_dp_busy;
        assign busy_o.buffer_busy = tl_buffer_busy;
    end
% else:
    // not available: this backend has no AXI write port, or supports the route by ID of the reads
    assign w_aw_req    = w_req.aw_req;
    assign w_last_push = w_valid & w_ready;
    assign w_last_pop  = w_dp_rsp_valid & w_dp_rsp_ready;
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
            .aw_valid_i       ( w_valid                     ),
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
            .valid_i   ( w_valid && aw_ready        ),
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
            .valid_i    ( w_valid           ),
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
% if route_capable:
        route_reads_by_id : assert(!RouteReadsById || (HardwareLegalizer &&
            ErrorCap == idma_pkg::NO_ERROR_HANDLING && $clog2(NumAxInFlight) <= AxiIdWidth)) else
            $fatal(1, "RouteReadsById needs HardwareLegalizer, no error handling and $clog2(NumAxInFlight) <= AxiIdWidth!");
% else:
        route_reads_by_id : assert(!RouteReadsById) else
            $fatal(1, "RouteReadsById needs an AXI read and an OBI write port!");
% endif
% if wroute_capable:
        route_writes_by_id : assert(!RouteWritesById || (ErrorCap == idma_pkg::NO_ERROR_HANDLING
            && $clog2(NumAxInFlight) <= AxiIdWidth)) else
            $fatal(1, "RouteWritesById needs no error handling and $clog2(NumAxInFlight) <= AxiIdWidth!");
% else:
        route_writes_by_id : assert(!RouteWritesById) else
            $fatal(1, "RouteWritesById needs an AXI write port and no RouteReadsById support!");
% endif
    end
    )

endmodule
