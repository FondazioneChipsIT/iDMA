// Copyright 2026 Fondazione Chips-IT.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

/// Byte realignment of one R beat for `idma_route_axi_obi` (combinational).
///
/// The valid source bytes of the beat (all, less those before `offset_i` on the first beat and
/// those from `tailer_i` on in the last) are rotated to the destination lanes: source lane p goes
/// to lane (p + `delta_i`) mod StrbWidth. Lanes at or above `delta_i` belong to the current
/// destination word, the others to the next one.
///
/// - **w0**, the current word: the carry of the previous beat, and the rotated bytes of the
///   current word.
/// - **w1**, the next word: the rotated bytes of the next word. The router writes it only after
///   the last beat; otherwise these bytes are the carry of the next beat (`carry_data_o`, with
///   mask `w1_strb_o`).
module idma_route_realign #(
    /// Data width
    parameter int unsigned DataWidth   = 32'd32,
    /// Strobe width (do not override)
    parameter int unsigned StrbWidth   = DataWidth / 8,
    /// Offset width (do not override)
    parameter int unsigned OffsetWidth = $clog2(StrbWidth)
)(
    /// The beat's data
    input  logic [StrbWidth-1:0][7:0] data_i,
    /// The beat is the burst's first
    input  logic                      first_i,
    /// The beat is the burst's last
    input  logic                      last_i,
    /// Rotation from source to destination byte lanes
    input  logic [OffsetWidth-1:0]    delta_i,
    /// First valid byte of the first beat
    input  logic [OffsetWidth-1:0]    offset_i,
    /// End of the last beat ('0: whole beat)
    input  logic [OffsetWidth-1:0]    tailer_i,
    /// Carry of the previous beat and its byte mask
    input  logic [StrbWidth-1:0][7:0] carry_i,
    input  logic [StrbWidth-1:0]      cmask_i,

    /// Current destination word: data and byte enables
    output logic [StrbWidth-1:0][7:0] w0_data_o,
    output logic [StrbWidth-1:0]      w0_strb_o,
    /// Next destination word: data and byte enables
    output logic [StrbWidth-1:0][7:0] w1_data_o,
    output logic [StrbWidth-1:0]      w1_strb_o,
    /// The rotated beat: the carry for the next beat (valid lanes: `w1_strb_o`)
    output logic [StrbWidth-1:0][7:0] carry_data_o
);

    typedef logic [StrbWidth-1:0]      strb_t;
    typedef logic [StrbWidth-1:0][7:0] beat_t;

    strb_t                  first_mask, last_mask, src_mask;
    logic [2*DataWidth-1:0] rot_data_tmp;
    logic [2*StrbWidth-1:0] rot_mask_tmp;
    beat_t                  rot_data;
    strb_t                  rot_mask, low_lanes, w0_mask, w1_mask;

    // valid source bytes of the beat
    assign first_mask = '1 << offset_i;
    assign last_mask  = '1 >> (StrbWidth - tailer_i);

    always_comb begin : proc_src_mask
        src_mask = '1;
        if (first_i) begin
            src_mask = src_mask & first_mask;
        end
        if (last_i && (tailer_i != '0)) begin
            src_mask = src_mask & last_mask;
        end
    end

    // rotate to the destination lanes; lanes at or above delta belong to the current
    // destination word, the others to the next
    assign rot_data_tmp = {data_i, data_i} << (delta_i * 8);
    assign rot_data     = rot_data_tmp[2*DataWidth-1:DataWidth];
    assign rot_mask_tmp = {src_mask, src_mask} << delta_i;
    assign rot_mask     = rot_mask_tmp[2*StrbWidth-1:StrbWidth];
    assign low_lanes    = '1 << delta_i;
    assign w0_mask      = rot_mask &  low_lanes;
    assign w1_mask      = rot_mask & ~low_lanes;

    always_comb begin : proc_words
        w0_data_o = '0;
        w1_data_o = '0;
        for (int unsigned i = 0; i < StrbWidth; i++) begin
            if (cmask_i[i]) begin
                w0_data_o[i] = carry_i[i];
            end else if (w0_mask[i]) begin
                w0_data_o[i] = rot_data[i];
            end
            if (w1_mask[i]) begin
                w1_data_o[i] = rot_data[i];
            end
        end
    end

    assign w0_strb_o    = cmask_i | w0_mask;
    assign w1_strb_o    = w1_mask;
    assign carry_data_o = rot_data;

endmodule
