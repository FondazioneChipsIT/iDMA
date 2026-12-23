// Copyright 2026 Fondazione Chips-IT.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

`include "common_cells/registers.svh"

/// Slot table of `idma_route_axi_obi`: one slot per read burst in flight.
///
/// - **Allocation.** A new burst takes the lowest free slot; the slot keeps the burst's
///   configuration (opaque here) and the destination word of its first beat.
/// - **Lookup.** The slot of the R beat at hand gives its configuration, the destination word of
///   the beat, whether it is the first beat, and the carry (bytes of the previous beat that belong
///   to this destination word, with their mask).
/// - **Update.** Each beat taken moves the slot to the next destination word and stores the new
///   carry; the last beat frees the slot. The slot allocated is never the one of the beat.
module idma_route_slots #(
    /// Read bursts in flight
    parameter int unsigned NumSlots  = 32'd8,
    /// What a slot keeps of its burst (not looked into)
    parameter type         cfg_t     = logic,
    /// Destination word address
    parameter type         addr_t    = logic,
    /// One beat of data
    parameter type         data_t    = logic,
    /// Byte mask of one beat
    parameter type         strb_t    = logic,
    /// Slot index (do not override)
    parameter int unsigned SlotWidth = cf_math_pkg::idx_width(NumSlots),
    parameter type         slot_t    = logic [SlotWidth-1:0]
)(
    /// Clock
    input  logic                clk_i,
    /// Asynchronous reset, active low
    input  logic                rst_ni,

    /// Allocate the free slot to a new burst
    input  logic                alloc_i,
    /// The new burst's configuration
    input  cfg_t                alloc_cfg_i,
    /// Destination word of the new burst's first beat
    input  addr_t               alloc_addr_i,
    /// The slot a new burst takes
    output slot_t               free_slot_o,
    /// No slot free
    output logic                full_o,

    /// Slot of the R beat at hand
    input  slot_t               beat_slot_i,
    /// Its configuration
    output cfg_t                beat_cfg_o,
    /// Destination word of the beat
    output addr_t               beat_addr_o,
    /// The beat is the burst's first
    output logic                beat_first_o,
    /// Carry of the previous beat and its byte mask
    output data_t               beat_carry_o,
    output strb_t               beat_cmask_o,
    /// The slot is in use
    output logic                beat_used_o,

    /// The beat is taken
    input  logic                beat_i,
    /// It is the burst's last: the slot is freed
    input  logic                beat_last_i,
    /// The carry it leaves for the next destination word, and its byte mask
    input  data_t               beat_carry_i,
    input  strb_t               beat_cmask_i,

    /// A slot in use
    output logic                busy_o
);

    logic  [NumSlots-1:0] slot_used_q,  slot_used_d;
    cfg_t  [NumSlots-1:0] slot_cfg_q,   slot_cfg_d;
    addr_t [NumSlots-1:0] slot_addr_q,  slot_addr_d;
    logic  [NumSlots-1:0] slot_first_q, slot_first_d;
    data_t [NumSlots-1:0] slot_carry_q, slot_carry_d;
    strb_t [NumSlots-1:0] slot_cmask_q, slot_cmask_d;

    lzc #(
        .WIDTH ( NumSlots ),
        .MODE  ( 1'b0     )
    ) i_free_slot (
        .in_i    ( ~slot_used_q ),
        .cnt_o   ( free_slot_o  ),
        .empty_o ( full_o       )
    );

    assign beat_cfg_o   = slot_cfg_q  [beat_slot_i];
    assign beat_addr_o  = slot_addr_q [beat_slot_i];
    assign beat_first_o = slot_first_q[beat_slot_i];
    assign beat_carry_o = slot_carry_q[beat_slot_i];
    assign beat_cmask_o = slot_cmask_q[beat_slot_i];
    assign beat_used_o  = slot_used_q [beat_slot_i];
    assign busy_o       = |slot_used_q;

    always_comb begin : proc_slots
        slot_used_d  = slot_used_q;
        slot_cfg_d   = slot_cfg_q;
        slot_addr_d  = slot_addr_q;
        slot_first_d = slot_first_q;
        slot_carry_d = slot_carry_q;
        slot_cmask_d = slot_cmask_q;

        if (beat_i) begin
            slot_addr_d [beat_slot_i] = slot_addr_q[beat_slot_i] + addr_t'(1);
            slot_first_d[beat_slot_i] = 1'b0;
            slot_carry_d[beat_slot_i] = beat_carry_i;
            slot_cmask_d[beat_slot_i] = beat_cmask_i;
            if (beat_last_i) begin
                slot_used_d[beat_slot_i] = 1'b0;
            end
        end

        // the free slot is never the one of the beat
        if (alloc_i) begin
            slot_used_d [free_slot_o] = 1'b1;
            slot_cfg_d  [free_slot_o] = alloc_cfg_i;
            slot_addr_d [free_slot_o] = alloc_addr_i;
            slot_first_d[free_slot_o] = 1'b1;
            slot_cmask_d[free_slot_o] = '0;
        end
    end

    `FF(slot_used_q,  slot_used_d,  '0, clk_i, rst_ni)
    `FF(slot_cfg_q,   slot_cfg_d,   '0, clk_i, rst_ni)
    `FF(slot_addr_q,  slot_addr_d,  '0, clk_i, rst_ni)
    `FF(slot_first_q, slot_first_d, '0, clk_i, rst_ni)
    `FF(slot_carry_q, slot_carry_d, '0, clk_i, rst_ni)
    `FF(slot_cmask_q, slot_cmask_d, '0, clk_i, rst_ni)

endmodule
