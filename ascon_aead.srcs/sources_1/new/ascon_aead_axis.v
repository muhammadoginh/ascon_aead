`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: ascon_aead_axis
//
// AXI4-Stream wrapper for a single ascon_aead core, for AXI-DMA (simple mode).
// One input stream (s_axis, from DMA MM2S) carries a request packet; one output
// stream (m_axis, to DMA S2MM) returns the result. 32-bit words; each 128-bit
// value is 4 words, most-significant word first (same order as the AXI-Lite map).
//
// Request packet (32-bit words):
//   W0  HEADER = { pt_last_len[27:23], ad_last_len[22:18],
//                  n_pt[17:10], n_ad[9:2], has_ad[1], mode[0] }
//        n_ad / n_pt   : number of 128-bit AD / message blocks
//        *_last_len    : valid bytes in the last block (1..16)
//        mode          : 0 encrypt, 1 decrypt
//   W1..W4   KEY   (127:96 ... 31:0)
//   W5..W8   NONCE
//   AD   : n_ad  blocks x 4 words
//   PT/CT: n_pt  blocks x 4 words
//
// Response packet (32-bit words):
//   OUT  : n_pt blocks x 4 words (full 16 B; caller truncates the last block)
//   TAG  : 4 words
//   STAT : 1 word = { 31'b0, tag_fail }    (m_axis_tlast on this word)
//
// Dependencies: ascon_aead
//////////////////////////////////////////////////////////////////////////////////

module ascon_aead_axis (
        input  wire        aclk,
        input  wire        aresetn,

        input  wire [31:0] s_axis_tdata,
        input  wire        s_axis_tvalid,
        output wire        s_axis_tready,
        input  wire        s_axis_tlast,     // not required; packet length is self-describing

        output wire [31:0] m_axis_tdata,
        output wire        m_axis_tvalid,
        input  wire        m_axis_tready,
        output wire        m_axis_tlast
    );

    // ---- states ----
    localparam [3:0]
        S_HDR     = 4'd0,
        S_KEY     = 4'd1,
        S_NONCE   = 4'd2,
        S_START   = 4'd3,
        S_AD_RX   = 4'd4,
        S_AD_WAIT = 4'd5,
        S_PT_RX   = 4'd6,
        S_PT_WAIT = 4'd7,
        S_PT_OUT  = 4'd8,
        S_TAG     = 4'd9,
        S_STAT    = 4'd10;

    reg [3:0]   state;
    reg [1:0]   word_cnt;      // 0..3 within a 128-bit value
    reg [1:0]   emit_cnt;      // 0..3 within an output 128-bit value
    reg [7:0]   blk_cnt;       // current AD/PT block index

    reg [127:0] key_reg, nonce_reg, din;
    reg         mode_reg, has_ad_reg, batch_last_reg;
    reg [7:0]   n_ad_reg, n_pt_reg;
    reg [4:0]   ad_last_len_reg, pt_last_len_reg;

    reg [127:0] out_buf;
    reg         out_have;
    reg [127:0] tag_buf;
    reg         tag_have;
    reg         tag_fail_buf;
    reg         busy;          // high from start until this op's tag is captured

    // ---- core wires ----
    wire         core_ad_ready, core_pt_ready;
    wire         core_out_valid, core_out_last;
    wire [127:0] core_out_data;
    wire [4:0]   core_out_len;
    wire         core_tag_valid, core_tag_fail;
    wire [127:0] core_tag;

    wire start_pulse = (state == S_START);

    wire        is_last_ad = (blk_cnt == n_ad_reg - 8'd1);
    wire        is_last_pt = (blk_cnt == n_pt_reg - 8'd1);
    wire [4:0]  ad_len_w   = is_last_ad ? ad_last_len_reg : 5'd16;
    wire [4:0]  pt_len_w   = is_last_pt ? pt_last_len_reg : 5'd16;

    wire        ad_valid_w = (state == S_AD_WAIT);
    wire        pt_valid_w = (state == S_PT_WAIT);

    ascon_aead u_core (
        .clk       (aclk),
        .rst       (~aresetn),
        .key       (key_reg),
        .nonce     (nonce_reg),
        .mode      (mode_reg),
        .start     (start_pulse),
        .has_ad    (has_ad_reg),
        .ad_valid  (ad_valid_w),
        .ad_data   (din),
        .ad_last   (is_last_ad),
        .ad_len    (ad_len_w),
        .ad_ready  (core_ad_ready),
        .pt_valid  (pt_valid_w),
        .pt_data   (din),
        .pt_last   (is_last_pt),
        .pt_len    (pt_len_w),
        .pt_ready  (core_pt_ready),
        .out_valid (core_out_valid),
        .out_data  (core_out_data),
        .out_last  (core_out_last),
        .out_len   (core_out_len),
        .out_ready (1'b1),
        .tag_valid (core_tag_valid),
        .tag       (core_tag),
        .tag_fail  (core_tag_fail)
    );

    // ---- stream handshakes ----
    assign s_axis_tready = (state == S_HDR)   || (state == S_KEY) ||
                           (state == S_NONCE) || (state == S_AD_RX) ||
                           (state == S_PT_RX);

    assign m_axis_tvalid = (state == S_PT_OUT && out_have) ||
                           (state == S_TAG   && tag_have) ||
                           (state == S_STAT);
    // TLAST only on the last packet of a batch, so many requests can be sent in
    // one AXI-DMA transfer (single-packet use sets batch_last=1).
    assign m_axis_tlast  = (state == S_STAT) && batch_last_reg;

    reg [31:0] mdata;
    always @(*) begin
        case (state)
            S_TAG:  mdata = tag_buf[127 - emit_cnt*32 -: 32];
            S_STAT: mdata = {31'b0, tag_fail_buf};
            default: mdata = out_buf[127 - emit_cnt*32 -: 32];  // S_PT_OUT
        endcase
    end
    assign m_axis_tdata = mdata;

    wire rx_fire = s_axis_tvalid & s_axis_tready;
    wire tx_fire = m_axis_tvalid & m_axis_tready;

    // ---- capture core output / tag (one block at a time) ----
    always @(posedge aclk) begin
        if (!aresetn) begin
            out_have <= 1'b0;
            tag_have <= 1'b0;
            busy     <= 1'b0;
        end else if (start_pulse) begin
            // new operation: arm capture, discard any stale valid held by the core
            busy     <= 1'b1;
            out_have <= 1'b0;
            tag_have <= 1'b0;
        end else begin
            if (busy && core_out_valid && !out_have) begin
                out_buf  <= core_out_data;
                out_have <= 1'b1;
            end else if (state == S_PT_OUT && tx_fire && emit_cnt == 2'd3) begin
                out_have <= 1'b0;
            end

            if (busy && core_tag_valid && !tag_have) begin
                tag_buf      <= core_tag;
                tag_fail_buf <= core_tag_fail;
                tag_have     <= 1'b1;
                busy         <= 1'b0;      // this op's tag captured; ignore the held value
            end else if (state == S_STAT && tx_fire) begin
                tag_have <= 1'b0;
            end
        end
    end

    // ---- main FSM ----
    always @(posedge aclk) begin
        if (!aresetn) begin
            state    <= S_HDR;
            word_cnt <= 2'd0;
            emit_cnt <= 2'd0;
            blk_cnt  <= 8'd0;
        end else begin
            case (state)
                S_HDR: if (rx_fire) begin
                    mode_reg        <= s_axis_tdata[0];
                    has_ad_reg      <= s_axis_tdata[1];
                    n_ad_reg        <= s_axis_tdata[9:2];
                    n_pt_reg        <= s_axis_tdata[17:10];
                    ad_last_len_reg <= s_axis_tdata[22:18];
                    pt_last_len_reg <= s_axis_tdata[27:23];
                    batch_last_reg  <= s_axis_tdata[28];   // 1 = last packet in the DMA transfer
                    word_cnt        <= 2'd0;
                    state           <= S_KEY;
                end

                S_KEY: if (rx_fire) begin
                    key_reg  <= {key_reg[95:0], s_axis_tdata};
                    word_cnt <= word_cnt + 2'd1;
                    if (word_cnt == 2'd3) begin
                        word_cnt <= 2'd0;
                        state    <= S_NONCE;
                    end
                end

                S_NONCE: if (rx_fire) begin
                    nonce_reg <= {nonce_reg[95:0], s_axis_tdata};
                    word_cnt  <= word_cnt + 2'd1;
                    if (word_cnt == 2'd3) begin
                        word_cnt <= 2'd0;
                        state    <= S_START;
                    end
                end

                S_START: begin
                    blk_cnt <= 8'd0;
                    if (has_ad_reg && n_ad_reg != 8'd0) state <= S_AD_RX;
                    else                                state <= S_PT_RX;
                end

                S_AD_RX: if (rx_fire) begin
                    din      <= {din[95:0], s_axis_tdata};
                    word_cnt <= word_cnt + 2'd1;
                    if (word_cnt == 2'd3) begin
                        word_cnt <= 2'd0;
                        state    <= S_AD_WAIT;
                    end
                end

                S_AD_WAIT: if (core_ad_ready) begin
                    if (is_last_ad) begin
                        blk_cnt <= 8'd0;
                        state   <= S_PT_RX;
                    end else begin
                        blk_cnt <= blk_cnt + 8'd1;
                        state   <= S_AD_RX;
                    end
                end

                S_PT_RX: if (rx_fire) begin
                    din      <= {din[95:0], s_axis_tdata};
                    word_cnt <= word_cnt + 2'd1;
                    if (word_cnt == 2'd3) begin
                        word_cnt <= 2'd0;
                        state    <= S_PT_WAIT;
                    end
                end

                S_PT_WAIT: if (core_pt_ready) begin
                    state    <= S_PT_OUT;
                    emit_cnt <= 2'd0;
                end

                S_PT_OUT: if (tx_fire) begin
                    emit_cnt <= emit_cnt + 2'd1;
                    if (emit_cnt == 2'd3) begin
                        if (is_last_pt) begin
                            state    <= S_TAG;
                            emit_cnt <= 2'd0;
                        end else begin
                            blk_cnt  <= blk_cnt + 8'd1;
                            state    <= S_PT_RX;
                        end
                    end
                end

                S_TAG: if (tx_fire) begin
                    emit_cnt <= emit_cnt + 2'd1;
                    if (emit_cnt == 2'd3) begin
                        emit_cnt <= 2'd0;
                        state    <= S_STAT;
                    end
                end

                S_STAT: if (tx_fire) begin
                    state <= S_HDR;
                end

                default: state <= S_HDR;
            endcase
        end
    end

endmodule
