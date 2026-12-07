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
    localparam int unsigned CntWidth  = $clog2(NumSlots + WrFifoDepth + WrRspDepth + 1) + 1;
    localparam int unsigned WordWidth = AddrWidth - OffsetWidth;

    typedef logic [OffsetWidth-1:0]    offset_t;
    typedef logic [AddrWidth-1:0]      addr_t;
    typedef logic [WordWidth-1:0]      word_addr_t;
    typedef logic [StrbWidth-1:0]      strb_t;
    typedef logic [StrbWidth-1:0][7:0] beat_t;
    typedef logic [AxiIdWidth-1:0]     axi_id_t;
    typedef logic [SlotWidth-1:0]      slot_t;
    typedef logic [TagWidth-1:0]       tag_t;
    typedef logic [CntWidth-1:0]       cnt_t;

    /// What a slot keeps of its burst
    typedef struct packed {
        offset_t delta;   // rotation from source to destination byte lanes
        offset_t offset;  // first valid byte of the first beat
        offset_t tailer;  // end of the last beat ('0: whole beat)
        tag_t    tag;     // transfer of the burst
        axi_id_t aid;     // AXI ID of the transfer, given to OBI
        logic    discard; // write nothing
    } slot_cfg_t;

    /// One OBI write
    typedef struct packed {
        word_addr_t addr;
        beat_t      data;
        strb_t      be;
        tag_t       tag;
        axi_id_t    aid;
    } wr_t;

    function automatic tag_t next_tag(tag_t t);
        return (t == tag_t'(NumTags - 1)) ? '0 : t + tag_t'(1);
    endfunction

    // slots
    logic       [NumSlots-1:0] slot_used_q,  slot_used_d;
    slot_cfg_t  [NumSlots-1:0] slot_cfg_q,   slot_cfg_d;
    word_addr_t [NumSlots-1:0] slot_addr_q,  slot_addr_d;
    logic       [NumSlots-1:0] slot_first_q, slot_first_d;
    beat_t      [NumSlots-1:0] slot_carry_q, slot_carry_d;
    strb_t      [NumSlots-1:0] slot_cmask_q, slot_cmask_d;

    // tags
    tag_t                     head_q, head_d, tail_q, tail_d;
    logic                     open_q, open_d;
    logic       [NumTags-1:0] tag_busy_q,   tag_busy_d;
    logic       [NumTags-1:0] tag_issued_q, tag_issued_d;
    logic       [NumTags-1:0] tag_slast_q,  tag_slast_d;
    cnt_t       [NumTags-1:0] tag_cnt_q,    tag_cnt_d;

    // AR register
    read_meta_chan_t ar_q, ar_d;
    logic            ar_valid_q, ar_valid_d;

    // read burst acceptance
    slot_t free_slot;
    logic  no_free_slot;
    logic  tag_ok, ar_free, req_hs;
    addr_t first_word_addr;

    // R beat
    slot_t     r_slot;
    slot_cfg_t r_cfg;
    strb_t     first_mask, last_mask, src_mask;
    logic [2*DataWidth-1:0] rot_data_tmp;
    logic [2*StrbWidth-1:0] rot_mask_tmp;
    beat_t     rot_data;
    strb_t     rot_mask, low_lanes, w0_mask, w1_mask;
    wr_t       w0, w1;
    logic      need_w0, need_w1;
    logic      half_q, half_d;
    logic      r_ready, beat_hs, beat_last;

    // OBI write
    wr_t  push_data, wr_head;
    logic push, wr_full, wr_empty, wr_pop;
    tag_t rsp_tag;
    logic wrsp_full, wrsp_empty;

    //--------------------------------------
    // Read bursts: slot, tag, AR
    //--------------------------------------
    lzc #(
        .WIDTH ( NumSlots ),
        .MODE  ( 1'b0     )
    ) i_free_slot (
        .in_i    ( ~slot_used_q ),
        .cnt_o   ( free_slot    ),
        .empty_o ( no_free_slot )
    );

    // a new transfer needs its tag free; the next bursts of a transfer use the tag it has
    assign tag_ok  = open_q | ~tag_busy_q[tail_q];
    assign ar_free = ~ar_valid_q | axi_read_rsp_i.ar_ready;
    assign ready_o = ~no_free_slot & tag_ok & ar_free;
    assign req_hs  = valid_i & ready_o;

    // destination of the first byte of the aligned first beat: its word and lane rotation
    assign first_word_addr = dst_addr_i - addr_t'(offset_i);

    always_comb begin : proc_ar
        ar_d       = ar_q;
        ar_valid_d = ar_valid_q & ~axi_read_rsp_i.ar_ready;
        if (req_hs) begin
            ar_d                   = ar_req_i;
            ar_d.axi.ar_chan.id    = axi_id_t'(free_slot);
            ar_valid_d             = 1'b1;
        end
    end

    //--------------------------------------
    // R beats
    //--------------------------------------
    assign r_slot = slot_t'(axi_read_rsp_i.r.id);
    assign r_cfg  = slot_cfg_q[r_slot];

    // valid source bytes of the beat
    assign first_mask = '1 << r_cfg.offset;
    assign last_mask  = '1 >> (StrbWidth - r_cfg.tailer);

    always_comb begin : proc_src_mask
        src_mask = '1;
        if (slot_first_q[r_slot]) begin
            src_mask = src_mask & first_mask;
        end
        if (axi_read_rsp_i.r.last && (r_cfg.tailer != '0)) begin
            src_mask = src_mask & last_mask;
        end
    end

    // rotate to the destination lanes: source lane p goes to lane (p + delta) mod StrbWidth;
    // lanes at or above delta belong to the current destination word, the others to the next
    assign rot_data_tmp = {axi_read_rsp_i.r.data, axi_read_rsp_i.r.data} << (r_cfg.delta * 8);
    assign rot_data     = rot_data_tmp[2*DataWidth-1:DataWidth];
    assign rot_mask_tmp = {src_mask, src_mask} << r_cfg.delta;
    assign rot_mask     = rot_mask_tmp[2*StrbWidth-1:StrbWidth];
    assign low_lanes    = '1 << r_cfg.delta;
    assign w0_mask      = rot_mask &  low_lanes;
    assign w1_mask      = rot_mask & ~low_lanes;

    // w0: the current word, with the carry of the previous beat; w1: the next word, written
    // alone after the last beat
    always_comb begin : proc_words
        w0 = '{
            addr: slot_addr_q[r_slot],
            data: '0,
            be:   slot_cmask_q[r_slot] | w0_mask,
            tag:  r_cfg.tag,
            aid:  r_cfg.aid
        };
        w1 = '{
            addr: slot_addr_q[r_slot] + word_addr_t'(1),
            data: '0,
            be:   w1_mask,
            tag:  r_cfg.tag,
            aid:  r_cfg.aid
        };
        for (int unsigned i = 0; i < StrbWidth; i++) begin
            if (slot_cmask_q[r_slot][i]) begin
                w0.data[i] = slot_carry_q[r_slot][i];
            end else if (w0_mask[i]) begin
                w0.data[i] = rot_data[i];
            end
            if (w1_mask[i]) begin
                w1.data[i] = rot_data[i];
            end
        end
    end

    assign need_w0 = (w0.be != '0) & ~half_q & ~r_cfg.discard;
    assign need_w1 = axi_read_rsp_i.r.last & (w1_mask != '0) & ~r_cfg.discard;

    // one write per cycle: a last beat that needs both words is taken in the second cycle
    // (AXI keeps the beat stable until it is taken); half_q marks w0 as written
    always_comb begin : proc_beat
        r_ready   = 1'b0;
        push      = 1'b0;
        push_data = w0;
        half_d    = half_q;
        if (axi_read_rsp_i.r_valid) begin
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

    assign beat_hs   = axi_read_rsp_i.r_valid & r_ready;
    assign beat_last = beat_hs & axi_read_rsp_i.r.last;

    always_comb begin : proc_axi_read_req
        axi_read_req_o          = '0;
        axi_read_req_o.ar       = ar_q.axi.ar_chan;
        axi_read_req_o.ar_valid = ar_valid_q;
        axi_read_req_o.r_ready  = r_ready;
    end

    //--------------------------------------
    // Slot state
    //--------------------------------------
    always_comb begin : proc_slots
        slot_used_d  = slot_used_q;
        slot_cfg_d   = slot_cfg_q;
        slot_addr_d  = slot_addr_q;
        slot_first_d = slot_first_q;
        slot_carry_d = slot_carry_q;
        slot_cmask_d = slot_cmask_q;

        if (beat_hs) begin
            slot_addr_d [r_slot] = slot_addr_q[r_slot] + word_addr_t'(1);
            slot_first_d[r_slot] = 1'b0;
            slot_carry_d[r_slot] = rot_data;
            slot_cmask_d[r_slot] = w1_mask;
            if (axi_read_rsp_i.r.last) begin
                slot_used_d[r_slot] = 1'b0;
            end
        end

        // the free slot is never the one of the beat
        if (req_hs) begin
            slot_used_d [free_slot] = 1'b1;
            slot_cfg_d  [free_slot] = '{
                delta:   first_word_addr[OffsetWidth-1:0],
                offset:  offset_i,
                tailer:  tailer_i,
                tag:     tail_q,
                aid:     ar_req_i.axi.ar_chan.id,
                discard: discard_i
            };
            slot_addr_d [free_slot] = first_word_addr[AddrWidth-1:OffsetWidth];
            slot_first_d[free_slot] = 1'b1;
            slot_cmask_d[free_slot] = '0;
        end
    end

    //--------------------------------------
    // OBI writes
    //--------------------------------------
    fifo_v3 #(
        .FALL_THROUGH ( 1'b0        ),
        .DEPTH        ( WrFifoDepth ),
        .dtype        ( wr_t        )
    ) i_wr_fifo (
        .clk_i      ( clk_i      ),
        .rst_ni     ( rst_ni     ),
        .flush_i    ( 1'b0       ),
        .testmode_i ( testmode_i ),
        .full_o     ( wr_full    ),
        .empty_o    ( wr_empty   ),
        .usage_o    ( /* NOT CONNECTED */ ),
        .data_i     ( push_data  ),
        .push_i     ( push       ),
        .data_o     ( wr_head    ),
        .pop_i      ( wr_pop     )
    );

    always_comb begin : proc_obi_write_req
        obi_write_req_o         = '0;
        obi_write_req_o.req     = ~wr_empty & ~wrsp_full;
        obi_write_req_o.a.addr  = {wr_head.addr, {OffsetWidth{1'b0}}};
        obi_write_req_o.a.we    = 1'b1;
        obi_write_req_o.a.be    = wr_head.be;
        obi_write_req_o.a.wdata = wr_head.data;
        obi_write_req_o.a.aid   = wr_head.aid;
        obi_write_req_o.rready  = 1'b1;
    end

    assign wr_pop = obi_write_req_o.req & obi_write_rsp_i.gnt;

    // tag of every write granted, until its response
    fifo_v3 #(
        .FALL_THROUGH ( 1'b1       ),
        .DEPTH        ( WrRspDepth ),
        .dtype        ( tag_t      )
    ) i_wr_rsp_fifo (
        .clk_i      ( clk_i                   ),
        .rst_ni     ( rst_ni                  ),
        .flush_i    ( 1'b0                    ),
        .testmode_i ( testmode_i              ),
        .full_o     ( wrsp_full               ),
        .empty_o    ( wrsp_empty              ),
        .usage_o    ( /* NOT CONNECTED */     ),
        .data_i     ( wr_head.tag             ),
        .push_i     ( wr_pop                  ),
        .data_o     ( rsp_tag                 ),
        .pop_i      ( obi_write_rsp_i.rvalid  )
    );

    //--------------------------------------
    // Transfers: tags and completion
    //--------------------------------------
    always_comb begin : proc_tags
        head_d       = head_q;
        tail_d       = tail_q;
        open_d       = open_q;
        tag_busy_d   = tag_busy_q;
        tag_issued_d = tag_issued_q;
        tag_slast_d  = tag_slast_q;

        if (req_hs) begin
            tag_busy_d[tail_q] = 1'b1;
            if (last_i) begin
                tag_issued_d[tail_q] = 1'b1;
                tag_slast_d [tail_q] = super_last_i;
                tail_d               = next_tag(tail_q);
                open_d               = 1'b0;
            end else begin
                open_d = 1'b1;
            end
        end

        // the tag answered is never the one a burst is issued on: that one is still open or free
        if (rsp_valid_o & rsp_ready_i) begin
            tag_busy_d  [head_q] = 1'b0;
            tag_issued_d[head_q] = 1'b0;
            head_d               = next_tag(head_q);
        end

        // count: bursts issued and not fully received, writes queued and not answered
        for (int unsigned t = 0; t < NumTags; t++) begin
            tag_cnt_d[t] = tag_cnt_q[t]
                + cnt_t'(req_hs                 && (tail_q        == tag_t'(t)))
                + cnt_t'(push                   && (push_data.tag == tag_t'(t)))
                - cnt_t'(beat_last              && (r_cfg.tag     == tag_t'(t)))
                - cnt_t'(obi_write_rsp_i.rvalid && (rsp_tag       == tag_t'(t)));
        end
    end

    assign rsp_valid_o      = tag_busy_q[head_q] & tag_issued_q[head_q] & (tag_cnt_q[head_q] == '0);
    assign rsp_super_last_o = tag_slast_q[head_q];

    assign busy_o = (|slot_used_q) | (|tag_busy_q) | ar_valid_q | ~wr_empty | ~wrsp_empty;

    //--------------------------------------
    // State
    //--------------------------------------
    `FF(slot_used_q,  slot_used_d,  '0, clk_i, rst_ni)
    `FF(slot_cfg_q,   slot_cfg_d,   '0, clk_i, rst_ni)
    `FF(slot_addr_q,  slot_addr_d,  '0, clk_i, rst_ni)
    `FF(slot_first_q, slot_first_d, '0, clk_i, rst_ni)
    `FF(slot_carry_q, slot_carry_d, '0, clk_i, rst_ni)
    `FF(slot_cmask_q, slot_cmask_d, '0, clk_i, rst_ni)
    `FF(head_q,       head_d,       '0, clk_i, rst_ni)
    `FF(tail_q,       tail_d,       '0, clk_i, rst_ni)
    `FF(open_q,       open_d,       '0, clk_i, rst_ni)
    `FF(tag_busy_q,   tag_busy_d,   '0, clk_i, rst_ni)
    `FF(tag_issued_q, tag_issued_d, '0, clk_i, rst_ni)
    `FF(tag_slast_q,  tag_slast_d,  '0, clk_i, rst_ni)
    `FF(tag_cnt_q,    tag_cnt_d,    '0, clk_i, rst_ni)
    `FF(ar_q,         ar_d,         '0, clk_i, rst_ni)
    `FF(ar_valid_q,   ar_valid_d,   '0, clk_i, rst_ni)
    `FF(half_q,       half_d,       '0, clk_i, rst_ni)

    //--------------------------------------
    // Assertions
    //--------------------------------------
    `ASSERT_INIT(SlotsFitAxiId, SlotWidth <= AxiIdWidth)
    `ASSERT_INIT(SlotsAtLeastTwo, NumSlots >= 2)
    // every R beat carries the ID of a burst in flight
    `ASSERT(RIdInFlight, axi_read_rsp_i.r_valid |-> (r_slot < NumSlots) && slot_used_q[r_slot],
            clk_i, !rst_ni)
    // every OBI response answers a granted write
    `ASSERT(ObiRspExpected, obi_write_rsp_i.rvalid |-> ~wrsp_empty | wr_pop, clk_i, !rst_ni)
    // counters never wrap
    for (genvar t = 0; t < NumTags; t++) begin : gen_cnt_assert
        `ASSERT(TagCntNoUnderflow, !(tag_cnt_q[t] == '0 && tag_cnt_d[t] == '1), clk_i, !rst_ni)
    end

endmodule
