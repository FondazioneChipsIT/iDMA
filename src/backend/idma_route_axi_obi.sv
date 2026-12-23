// Copyright 2026 Fondazione Chips-IT.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

`include "common_cells/registers.svh"
`include "common_cells/assertions.svh"

/// AXI read to OBI write (or to nowhere), with the read data routed by AXI ID.
///
/// Used by the backends with an AXI read port and an OBI write port when `RouteReadsById` is set,
/// for the transfers that read through AXI and write through OBI, and for those that read through
/// AXI and discard the data (INIT write). The interconnect may then return
/// the read bursts in any order and interleave their beats: the data no longer has to come back in
/// the order of the reads (see idma_verif doc/design_issues.md, I-002, option 6).
///
/// - **Slots.** Each read burst takes a free slot, and the slot number is its AXI ID. The slot
///   keeps where the burst's data goes: the destination word of the next beat, the rotation from
///   source to destination byte lanes, and the masks of the first and last beat.
/// - **Data.** Every R beat is looked up by its ID, rotated to the destination lanes and written
///   to OBI at once. The bytes of a beat that belong to the next destination word wait in the
///   slot's carry register and are written with the next beat; after the last beat they are written
///   alone. When source and destination alignments differ, the destination word at the boundary
///   between two bursts is therefore written twice, by each burst with its own byte enables.
/// - **Completion.** Each transfer takes a tag, in the order of the transfers. A tag counts the
///   read bursts of its transfer not yet received and its OBI writes not yet answered. A transfer
///   is answered once its last burst is issued and its count is zero, in the order of the tags.
/// - **Discard.** The beats of a burst marked `discard_i` are taken and written nowhere; its
///   transfer completes when all its bursts are received.
///
/// Structure: `idma_route_slots` (slot table), `idma_route_realign` (byte lanes of a beat),
/// `idma_route_tags` (transfers and completion), `idma_route_obi_write` (OBI write port), and
/// a `spill_register` each for AR and for R, so that no AXI output depends combinationally on an
/// AXI input. This module takes the R beats (one OBI write per cycle) and connects the parts.
///
/// Limits: AXI read errors are ignored, as without error handling; the AXI ID of the transfer is
/// replaced by the slot number on AR (and kept on the OBI `aid`); needs
/// `$clog2(NumSlots) <= AxiIdWidth`.
module idma_route_axi_obi #(
    /// Data width of AXI and OBI
    parameter int unsigned DataWidth   = 32'd32,
    /// Address width
    parameter int unsigned AddrWidth   = 32'd32,
    /// AXI ID width
    parameter int unsigned AxiIdWidth  = 32'd4,
    /// Read bursts in flight: one slot, and one AXI ID, each
    parameter int unsigned NumSlots    = 32'd8,
    /// Transfers in flight
    parameter int unsigned NumTags     = 32'd8,
    /// Words waiting for the OBI write port
    parameter int unsigned WrFifoDepth = 32'd4,
    /// OBI writes waiting for their response
    parameter int unsigned WrRspDepth  = 32'd4,
    /// Read meta channel type of the backend (`.axi.ar_chan` is the AR)
    parameter type read_meta_chan_t    = logic,
    /// AXI4+ATOP request and response type
    parameter type axi_req_t           = logic,
    parameter type axi_rsp_t           = logic,
    /// OBI request and response type
    parameter type obi_req_t           = logic,
    parameter type obi_rsp_t           = logic,
    /// Strobe width (do not override)
    parameter int unsigned StrbWidth   = DataWidth / 8,
    /// Offset width (do not override)
    parameter int unsigned OffsetWidth = $clog2(StrbWidth)
)(
    /// Clock
    input  logic                   clk_i,
    /// Asynchronous reset, active low
    input  logic                   rst_ni,
    /// Testmode in
    input  logic                   testmode_i,

    /// Read burst: AR with the address aligned to the bus
    input  read_meta_chan_t        ar_req_i,
    /// Read burst: offset of its first byte in the first beat
    input  logic [OffsetWidth-1:0] offset_i,
    /// Read burst: end of its last byte in the last beat ('0: the whole beat)
    input  logic [OffsetWidth-1:0] tailer_i,
    /// Read burst: destination address of its first byte
    input  logic [AddrWidth-1:0]   dst_addr_i,
    /// Read burst: last burst of the transfer
    input  logic                   last_i,
    /// Read burst: discard the data (no OBI write)
    input  logic                   discard_i,
    /// Read burst: the transfer is the last one of the controlling unit (midend)
    input  logic                   super_last_i,
    /// Read burst valid
    input  logic                   valid_i,
    /// Read burst ready; does not depend on `valid_i`
    output logic                   ready_o,

    /// Transfer done, in the order of the transfers
    output logic                   rsp_valid_o,
    /// Transfer done ready
    input  logic                   rsp_ready_i,
    /// The transfer done was the last one of the controlling unit
    output logic                   rsp_super_last_o,

    /// AXI4+ATOP read manager port
    output axi_req_t               axi_read_req_o,
    input  axi_rsp_t               axi_read_rsp_i,

    /// OBI write manager port
    output obi_req_t               obi_write_req_o,
    input  obi_rsp_t               obi_write_rsp_i,

    /// Something in flight
    output logic                   busy_o
);

    localparam int unsigned SlotWidth = cf_math_pkg::idx_width(NumSlots);
    localparam int unsigned TagWidth  = cf_math_pkg::idx_width(NumTags);
    localparam int unsigned WordWidth = AddrWidth - OffsetWidth;

    typedef logic [OffsetWidth-1:0]    offset_t;
    typedef logic [AddrWidth-1:0]      addr_t;
    typedef logic [WordWidth-1:0]      word_addr_t;
    typedef logic [StrbWidth-1:0]      strb_t;
    typedef logic [StrbWidth-1:0][7:0] beat_t;
    typedef logic [AxiIdWidth-1:0]     axi_id_t;
    typedef logic [SlotWidth-1:0]      slot_t;
    typedef logic [TagWidth-1:0]       tag_t;

    /// What a slot keeps of its burst
    typedef struct packed {
        offset_t delta;   // rotation from source to destination byte lanes
        offset_t offset;  // first valid byte of the first beat
        offset_t tailer;  // end of the last beat ('0: whole beat)
        tag_t    tag;     // transfer of the burst
        axi_id_t aid;     // AXI ID of the transfer, given to OBI
        logic    discard; // write nothing
    } slot_cfg_t;

    /// What the router uses of an R beat (AXI read errors are ignored)
    typedef struct packed {
        axi_id_t id;
        beat_t   data;
        logic    last;
    } r_beat_t;

    /// One OBI write
    typedef struct packed {
        word_addr_t addr;
        beat_t      data;
        strb_t      be;
        tag_t       tag;
        axi_id_t    aid;
    } wr_t;

    // read burst acceptance
    slot_t           free_slot;
    logic            no_free_slot;
    tag_t            issue_tag;
    logic            tag_ok, ar_free, req_hs;
    addr_t           first_word_addr;
    slot_cfg_t       new_cfg;
    read_meta_chan_t ar_in, ar_q;
    logic            ar_valid_q;

    // R beat
    r_beat_t    r_in, r_q;
    logic       r_valid_q, r_ready_in;
    slot_t      r_slot;
    slot_cfg_t  r_cfg;
    word_addr_t r_addr;
    logic       r_first, r_used;
    beat_t      r_carry, rot_data, w0_data, w1_data;
    strb_t      r_cmask, w0_be, w1_be;
    wr_t        w0, w1;
    logic       need_w0, need_w1;
    logic       half_q, half_d;
    logic       r_ready, beat_hs, beat_last;

    // OBI write
    wr_t  push_data;
    logic push, wr_full, wr_rsp_valid;
    tag_t wr_rsp_tag;

    // busy
    logic slots_busy, tags_busy, wr_busy;

    //--------------------------------------
    // Read bursts: slot, tag, AR
    //--------------------------------------
    // a new burst needs a free slot, its transfer's tag (see idma_route_tags) and room in AR
    assign ready_o = ~no_free_slot & tag_ok & ar_free;
    assign req_hs  = valid_i & ready_o;

    // destination of the first byte of the aligned first beat: its word and lane rotation
    assign first_word_addr = dst_addr_i - addr_t'(offset_i);

    assign new_cfg = '{
        delta:   first_word_addr[OffsetWidth-1:0],
        offset:  offset_i,
        tailer:  tailer_i,
        tag:     issue_tag,
        aid:     ar_req_i.axi.ar_chan.id,
        discard: discard_i
    };

    // the AR carries the slot as its ID
    always_comb begin : proc_ar
        ar_in                 = ar_req_i;
        ar_in.axi.ar_chan.id  = axi_id_t'(free_slot);
    end

    // AR register. Its ready_o depends on its state only, not on AR ready: this cuts the
    // combinational path that would otherwise run from AR ready, through the legalizer and the
    // AR fall-through register of the backend, back to AR valid and the AR payload. Its two
    // entries sustain one AR per cycle.
    spill_register #(
        .T ( read_meta_chan_t )
    ) i_ar_reg (
        .clk_i      ( clk_i                     ),
        .rst_ni     ( rst_ni                    ),
        .valid_i    ( req_hs                    ),
        .ready_o    ( ar_free                   ),
        .data_i     ( ar_in                     ),
        .valid_o    ( ar_valid_q                ),
        .ready_i    ( axi_read_rsp_i.ar_ready   ),
        .data_o     ( ar_q                      )
    );

    //--------------------------------------
    // R register
    //--------------------------------------
    // RREADY is the ready_o of this register, which depends on its state only. The beat logic
    // below decides whether to take a beat from its R valid, last and ID (and the slot that ID
    // selects); on the AXI port that would be a combinational path from R inputs to RREADY.
    // Its two entries sustain one beat per cycle.
    assign r_in = '{
        id:   axi_id_t'(axi_read_rsp_i.r.id),
        data: axi_read_rsp_i.r.data,
        last: axi_read_rsp_i.r.last
    };

    spill_register #(
        .T ( r_beat_t )
    ) i_r_reg (
        .clk_i      ( clk_i                     ),
        .rst_ni     ( rst_ni                    ),
        .valid_i    ( axi_read_rsp_i.r_valid    ),
        .ready_o    ( r_ready_in                ),
        .data_i     ( r_in                      ),
        .valid_o    ( r_valid_q                 ),
        .ready_i    ( r_ready                   ),
        .data_o     ( r_q                       )
    );

    //--------------------------------------
    // Slots
    //--------------------------------------
    assign r_slot = slot_t'(r_q.id);

    idma_route_slots #(
        .NumSlots ( NumSlots    ),
        .cfg_t    ( slot_cfg_t  ),
        .addr_t   ( word_addr_t ),
        .data_t   ( beat_t      ),
        .strb_t   ( strb_t      )
    ) i_slots (
        .clk_i        ( clk_i                                     ),
        .rst_ni       ( rst_ni                                    ),
        .alloc_i      ( req_hs                                    ),
        .alloc_cfg_i  ( new_cfg                                   ),
        .alloc_addr_i ( first_word_addr[AddrWidth-1:OffsetWidth]  ),
        .free_slot_o  ( free_slot                                 ),
        .full_o       ( no_free_slot                              ),
        .beat_slot_i  ( r_slot                                    ),
        .beat_cfg_o   ( r_cfg                                     ),
        .beat_addr_o  ( r_addr                                    ),
        .beat_first_o ( r_first                                   ),
        .beat_carry_o ( r_carry                                   ),
        .beat_cmask_o ( r_cmask                                   ),
        .beat_used_o  ( r_used                                    ),
        .beat_i       ( beat_hs                                   ),
        .beat_last_i  ( r_q.last                                  ),
        .beat_carry_i ( rot_data                                  ),
        .beat_cmask_i ( w1_be                                     ),
        .busy_o       ( slots_busy                                )
    );

    //--------------------------------------
    // R beats
    //--------------------------------------
    idma_route_realign #(
        .DataWidth ( DataWidth )
    ) i_realign (
        .data_i       ( r_q.data              ),
        .first_i      ( r_first               ),
        .last_i       ( r_q.last              ),
        .delta_i      ( r_cfg.delta           ),
        .offset_i     ( r_cfg.offset          ),
        .tailer_i     ( r_cfg.tailer          ),
        .carry_i      ( r_carry               ),
        .cmask_i      ( r_cmask               ),
        .w0_data_o    ( w0_data               ),
        .w0_strb_o    ( w0_be                 ),
        .w1_data_o    ( w1_data               ),
        .w1_strb_o    ( w1_be                 ),
        .carry_data_o ( rot_data              )
    );

    // w0: the current word, with the carry of the previous beat; w1: the next word, written
    // alone after the last beat
    assign w0 = '{
        addr: r_addr,
        data: w0_data,
        be:   w0_be,
        tag:  r_cfg.tag,
        aid:  r_cfg.aid
    };
    assign w1 = '{
        addr: r_addr + word_addr_t'(1),
        data: w1_data,
        be:   w1_be,
        tag:  r_cfg.tag,
        aid:  r_cfg.aid
    };

    assign need_w0 = (w0_be != '0) & ~half_q & ~r_cfg.discard;
    assign need_w1 = r_q.last & (w1_be != '0) & ~r_cfg.discard;

    // one write per cycle: a last beat that needs both words is taken in the second cycle
    // (the R register keeps the beat stable until it is taken); half_q marks w0 as written
    always_comb begin : proc_beat
        r_ready   = 1'b0;
        push      = 1'b0;
        push_data = w0;
        half_d    = half_q;
        if (r_valid_q) begin
            if (need_w0) begin
                push = ~wr_full;
                if (need_w1) begin
                    half_d = half_q | ~wr_full;
                end else begin
                    r_ready = ~wr_full;
                end
            end else if (need_w1) begin
                push      = ~wr_full;
                push_data = w1;
                r_ready   = ~wr_full;
            end else begin
                r_ready = 1'b1;
            end
        end
        if (r_ready) begin
            half_d = 1'b0;
        end
    end

    assign beat_hs   = r_valid_q & r_ready;
    assign beat_last = beat_hs & r_q.last;

    always_comb begin : proc_axi_read_req
        axi_read_req_o          = '0;
        axi_read_req_o.ar       = ar_q.axi.ar_chan;
        axi_read_req_o.ar_valid = ar_valid_q;
        axi_read_req_o.r_ready  = r_ready_in;
    end

    `FF(half_q, half_d, '0, clk_i, rst_ni)

    //--------------------------------------
    // OBI writes
    //--------------------------------------
    idma_route_obi_write #(
        .DataWidth ( DataWidth   ),
        .AddrWidth ( AddrWidth   ),
        .AidWidth  ( AxiIdWidth  ),
        .FifoDepth ( WrFifoDepth ),
        .RspDepth  ( WrRspDepth  ),
        .tag_t     ( tag_t       ),
        .obi_req_t ( obi_req_t   ),
        .obi_rsp_t ( obi_rsp_t   )
    ) i_obi_write (
        .clk_i           ( clk_i           ),
        .rst_ni          ( rst_ni          ),
        .testmode_i      ( testmode_i      ),
        .push_i          ( push            ),
        .full_o          ( wr_full         ),
        .push_addr_i     ( push_data.addr  ),
        .push_data_i     ( push_data.data  ),
        .push_be_i       ( push_data.be    ),
        .push_aid_i      ( push_data.aid   ),
        .push_tag_i      ( push_data.tag   ),
        .rsp_valid_o     ( wr_rsp_valid    ),
        .rsp_tag_o       ( wr_rsp_tag      ),
        .obi_write_req_o ( obi_write_req_o ),
        .obi_write_rsp_i ( obi_write_rsp_i ),
        .busy_o          ( wr_busy         )
    );

    //--------------------------------------
    // Transfers: tags and completion
    //--------------------------------------
    idma_route_tags #(
        .NumTags  ( NumTags                               ),
        .MaxCount ( NumSlots + WrFifoDepth + WrRspDepth   )
    ) i_tags (
        .clk_i              ( clk_i            ),
        .rst_ni             ( rst_ni           ),
        .issue_i            ( req_hs           ),
        .issue_last_i       ( last_i           ),
        .issue_super_last_i ( super_last_i     ),
        .issue_tag_o        ( issue_tag        ),
        .issue_ready_o      ( tag_ok           ),
        .wr_push_i          ( push             ),
        .wr_push_tag_i      ( push_data.tag    ),
        .burst_done_i       ( beat_last        ),
        .burst_done_tag_i   ( r_cfg.tag        ),
        .wr_done_i          ( wr_rsp_valid     ),
        .wr_done_tag_i      ( wr_rsp_tag       ),
        .rsp_valid_o        ( rsp_valid_o      ),
        .rsp_ready_i        ( rsp_ready_i      ),
        .rsp_super_last_o   ( rsp_super_last_o ),
        .busy_o             ( tags_busy        )
    );

    assign busy_o = slots_busy | tags_busy | ar_valid_q | wr_busy;

    //--------------------------------------
    // Assertions
    //--------------------------------------
    `ASSERT_INIT(SlotsFitAxiId, SlotWidth <= AxiIdWidth)
    `ASSERT_INIT(SlotsAtLeastTwo, NumSlots >= 2)
    // every R beat carries the ID of a burst in flight
    `ASSERT(RIdInFlight, r_valid_q |-> (r_slot < NumSlots) && r_used,
            clk_i, !rst_ni)

endmodule
