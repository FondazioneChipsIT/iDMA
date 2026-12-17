// Copyright 2026 Fondazione Chips-IT.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

`include "common_cells/registers.svh"
`include "common_cells/assertions.svh"

/// In-order completion of the transfers of `idma_route_axi_obi`.
///
/// Each transfer takes a tag, in the order of the transfers; the tags form a ring. The bursts of a
/// transfer are issued on the tag at the tail, which stays open until the transfer's last burst.
/// A tag counts what its transfer still has outstanding: each burst issued and each write queued
/// adds one, each burst fully received and each write answered takes one away. The transfer at
/// the head is answered once its last burst is issued and its count is zero.
module idma_route_tags #(
    /// Transfers in flight
    parameter int unsigned NumTags  = 32'd8,
    /// Most bursts and writes one transfer can have outstanding at once
    parameter int unsigned MaxCount = 32'd16,
    /// Tag (do not override)
    parameter int unsigned TagWidth = cf_math_pkg::idx_width(NumTags),
    parameter type         tag_t    = logic [TagWidth-1:0]
)(
    /// Clock
    input  logic clk_i,
    /// Asynchronous reset, active low
    input  logic rst_ni,

    /// A burst is issued on `issue_tag_o`
    input  logic issue_i,
    /// It is the transfer's last burst
    input  logic issue_last_i,
    /// The transfer is the last one of the controlling unit
    input  logic issue_super_last_i,
    /// Tag of the bursts issued now
    output tag_t issue_tag_o,
    /// A burst can be issued: the transfer's tag is open or free
    output logic issue_ready_o,

    /// A write of a transfer is queued
    input  logic wr_push_i,
    input  tag_t wr_push_tag_i,
    /// A burst of a transfer is fully received
    input  logic burst_done_i,
    input  tag_t burst_done_tag_i,
    /// A write of a transfer is answered
    input  logic wr_done_i,
    input  tag_t wr_done_tag_i,

    /// Transfer done, in the order of the transfers
    output logic rsp_valid_o,
    /// Transfer done ready
    input  logic rsp_ready_i,
    /// The transfer done was the last one of the controlling unit
    output logic rsp_super_last_o,

    /// A transfer in flight
    output logic busy_o
);

    localparam int unsigned CntWidth = $clog2(MaxCount + 1) + 1;
    typedef logic [CntWidth-1:0] cnt_t;

    // the tags form a ring: the next tag after NumTags - 1 is 0
    function automatic tag_t next_tag(tag_t t);
        return (t == tag_t'(NumTags - 1)) ? '0 : t + tag_t'(1);
    endfunction

    tag_t                     head_q, head_d, tail_q, tail_d;
    logic                     open_q, open_d;
    logic       [NumTags-1:0] tag_busy_q,   tag_busy_d;
    logic       [NumTags-1:0] tag_issued_q, tag_issued_d;
    logic       [NumTags-1:0] tag_slast_q,  tag_slast_d;
    cnt_t       [NumTags-1:0] tag_cnt_q,    tag_cnt_d;

    // a new transfer needs its tag free; the next bursts of a transfer use the tag it has
    assign issue_tag_o   = tail_q;
    assign issue_ready_o = open_q | ~tag_busy_q[tail_q];

    always_comb begin : proc_tags
        head_d       = head_q;
        tail_d       = tail_q;
        open_d       = open_q;
        tag_busy_d   = tag_busy_q;
        tag_issued_d = tag_issued_q;
        tag_slast_d  = tag_slast_q;

        if (issue_i) begin
            tag_busy_d[tail_q] = 1'b1;
            if (issue_last_i) begin
                tag_issued_d[tail_q] = 1'b1;
                tag_slast_d [tail_q] = issue_super_last_i;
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
                + cnt_t'(issue_i      && (tail_q           == tag_t'(t)))
                + cnt_t'(wr_push_i    && (wr_push_tag_i    == tag_t'(t)))
                - cnt_t'(burst_done_i && (burst_done_tag_i == tag_t'(t)))
                - cnt_t'(wr_done_i    && (wr_done_tag_i    == tag_t'(t)));
        end
    end

    assign rsp_valid_o      = tag_busy_q[head_q] & tag_issued_q[head_q] & (tag_cnt_q[head_q] == '0);
    assign rsp_super_last_o = tag_slast_q[head_q];

    assign busy_o = |tag_busy_q;

    `FF(head_q,       head_d,       '0, clk_i, rst_ni)
    `FF(tail_q,       tail_d,       '0, clk_i, rst_ni)
    `FF(open_q,       open_d,       '0, clk_i, rst_ni)
    `FF(tag_busy_q,   tag_busy_d,   '0, clk_i, rst_ni)
    `FF(tag_issued_q, tag_issued_d, '0, clk_i, rst_ni)
    `FF(tag_slast_q,  tag_slast_d,  '0, clk_i, rst_ni)
    `FF(tag_cnt_q,    tag_cnt_d,    '0, clk_i, rst_ni)

    // counters never wrap
    for (genvar t = 0; t < NumTags; t++) begin : gen_cnt_assert
        `ASSERT(TagCntNoUnderflow, !(tag_cnt_q[t] == '0 && tag_cnt_d[t] == '1), clk_i, !rst_ni)
    end

endmodule
