// Copyright 2026 Fondazione Chips-IT.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

`include "common_cells/assertions.svh"

/// OBI write port of `idma_route_axi_obi`.
///
/// Whole-word writes are queued, sent on OBI in order and answered in order. Each write carries
/// the tag of its transfer: the tag of every write granted is kept until its response, and is
/// given back with it.
module idma_route_obi_write #(
    /// Data width
    parameter int unsigned DataWidth   = 32'd32,
    /// Address width
    parameter int unsigned AddrWidth   = 32'd32,
    /// Width of the OBI `aid`
    parameter int unsigned AidWidth    = 32'd4,
    /// Words waiting for the OBI write port
    parameter int unsigned FifoDepth   = 32'd4,
    /// OBI writes waiting for their response
    parameter int unsigned RspDepth    = 32'd4,
    /// Tag of the writes
    parameter type         tag_t       = logic,
    /// OBI request and response type
    parameter type         obi_req_t   = logic,
    parameter type         obi_rsp_t   = logic,
    /// Strobe width (do not override)
    parameter int unsigned StrbWidth   = DataWidth / 8,
    /// Offset width (do not override)
    parameter int unsigned OffsetWidth = $clog2(StrbWidth),
    /// Word address width (do not override)
    parameter int unsigned WordWidth   = AddrWidth - OffsetWidth
)(
    /// Clock
    input  logic                      clk_i,
    /// Asynchronous reset, active low
    input  logic                      rst_ni,
    /// Testmode in
    input  logic                      testmode_i,

    /// Queue a write (only when not `full_o`)
    input  logic                      push_i,
    /// The queue is full
    output logic                      full_o,
    /// Word address, data, byte enables, OBI `aid` and tag of the write
    input  logic [WordWidth-1:0]      push_addr_i,
    input  logic [StrbWidth-1:0][7:0] push_data_i,
    input  logic [StrbWidth-1:0]      push_be_i,
    input  logic [AidWidth-1:0]       push_aid_i,
    input  tag_t                      push_tag_i,

    /// A write is answered, with its tag
    output logic                      rsp_valid_o,
    output tag_t                      rsp_tag_o,

    /// OBI write manager port
    output obi_req_t                  obi_write_req_o,
    input  obi_rsp_t                  obi_write_rsp_i,

    /// A write queued or not answered
    output logic                      busy_o
);

    /// One OBI write
    typedef struct packed {
        logic [WordWidth-1:0]      addr;
        logic [StrbWidth-1:0][7:0] data;
        logic [StrbWidth-1:0]      be;
        tag_t                      tag;
        logic [AidWidth-1:0]       aid;
    } wr_t;

    wr_t  wr_push, wr_head;
    logic wr_empty, wr_pop;
    logic wrsp_full, wrsp_empty;

    assign wr_push = '{
        addr: push_addr_i,
        data: push_data_i,
        be:   push_be_i,
        tag:  push_tag_i,
        aid:  push_aid_i
    };

    fifo_v3 #(
        .FALL_THROUGH ( 1'b0      ),
        .DEPTH        ( FifoDepth ),
        .dtype        ( wr_t      )
    ) i_wr_fifo (
        .clk_i      ( clk_i      ),
        .rst_ni     ( rst_ni     ),
        .flush_i    ( 1'b0       ),
        .testmode_i ( testmode_i ),
        .full_o     ( full_o     ),
        .empty_o    ( wr_empty   ),
        .usage_o    ( /* NOT CONNECTED */ ),
        .data_i     ( wr_push    ),
        .push_i     ( push_i     ),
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
        .FALL_THROUGH ( 1'b1     ),
        .DEPTH        ( RspDepth ),
        .dtype        ( tag_t    )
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
        .data_o     ( rsp_tag_o               ),
        .pop_i      ( obi_write_rsp_i.rvalid  )
    );

    assign rsp_valid_o = obi_write_rsp_i.rvalid;
    assign busy_o      = ~wr_empty | ~wrsp_empty;

    // every OBI response answers a granted write
    `ASSERT(ObiRspExpected, obi_write_rsp_i.rvalid |-> ~wrsp_empty | wr_pop, clk_i, !rst_ni)

endmodule
