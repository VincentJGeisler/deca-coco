// Copyright (c) 2008 Gary Becker (gary_l_becker@yahoo.com)
//
// All rights reserved
//
// Redistribution and use in source and synthezised forms, with or without
// modification, are permitted provided that the following conditions are met:
//
// Redistributions of source code must retain the above copyright notice,
// this list of conditions and the following disclaimer.
//
// Redistributions in synthesized form must reproduce the above copyright
// notice, this list of conditions and the following disclaimer in the
// documentation and/or other materials provided with the distribution.
//
// Neither the name of the author nor the names of other contributors may
// be used to endorse or promote products derived from this software without
// specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
// THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE
// LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
// INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
// CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
// ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
// POSSIBILITY OF SUCH DAMAGE.
//

// CoCo 8x10 keyboard matrix driven by a PS/2 set-2 keyboard and serial ASCII events.
// Matrix layout matches CoCo3_MiSTer COCOKEY (KEY[0..72], active high = pressed).
module coco_keyboard #(
    parameter integer CLK_HZ = 50_000_000,
    parameter integer SERIAL_HOLD_MS = 60,
    parameter integer SERIAL_GAP_MS = 25
) (
    input  wire        clk,
    input  wire        reset_n,
    input  wire        ps2_clk,
    input  wire        ps2_data,
    input  wire        ser_valid,
    input  wire [7:0]  ser_char,
    output wire        ser_ready,
    output reg  [72:0] keys,
    output reg         shift,
    output reg         shift_override,
    output reg         kbd_reset
);
    // ------------------------------------------------------------------------
    // PS/2 set-2 frame receiver (11 bits: start, 8 data LSB-first, parity, stop)
    // ------------------------------------------------------------------------
    reg [2:0] ps2_clk_sync = 3'b111;
    reg [2:0] ps2_dat_sync = 3'b111;
    reg [3:0] bit_cnt = 4'd0;
    reg [10:0] frame = 11'd0;
    reg receiving = 1'b0;
    reg ext_pending = 1'b0;
    reg brk_pending = 1'b0;
    reg [7:0] scan_code = 8'h00;
    reg scan_strobe = 1'b0;
    reg scan_ext = 1'b0;
    reg scan_make = 1'b0;

    wire clk_fall = (ps2_clk_sync[2:1] == 2'b10);
    wire parity_ok = (^frame[7:0]) ^ frame[8];

    always @(posedge clk) begin
        if (!reset_n) begin
            ps2_clk_sync <= 3'b111;
            ps2_dat_sync <= 3'b111;
            bit_cnt <= 4'd0;
            frame <= 11'd0;
            receiving <= 1'b0;
            ext_pending <= 1'b0;
            brk_pending <= 1'b0;
            scan_strobe <= 1'b0;
        end else begin
            ps2_clk_sync <= {ps2_clk_sync[1:0], ps2_clk};
            ps2_dat_sync <= {ps2_dat_sync[1:0], ps2_data};
            scan_strobe <= 1'b0;
            if (clk_fall) begin
                if (!receiving) begin
                    if (!ps2_dat_sync[2]) begin
                        receiving <= 1'b1;
                        bit_cnt <= 4'd0;
                        frame <= 11'd0;
                    end
                end else if (bit_cnt < 4'd10) begin
                    frame[bit_cnt] <= ps2_dat_sync[2];
                    bit_cnt <= bit_cnt + 1'b1;
                end else begin
                    receiving <= 1'b0;
                    if (frame[0] == 1'b0 && ps2_dat_sync[2] == 1'b1 && parity_ok) begin
                        if (frame[7:0] == 8'hE0)
                            ext_pending <= 1'b1;
                        else if (frame[7:0] == 8'hF0)
                            brk_pending <= 1'b1;
                        else begin
                            scan_code <= frame[7:0];
                            scan_ext <= ext_pending;
                            scan_make <= !brk_pending;
                            scan_strobe <= 1'b1;
                            ext_pending <= 1'b0;
                            brk_pending <= 1'b0;
                        end
                    end else begin
                        ext_pending <= 1'b0;
                        brk_pending <= 1'b0;
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // Serial ASCII -> CoCo matrix translation with hold/gap debounce timing
    // ------------------------------------------------------------------------
    localparam integer HOLD_CYCLES = (CLK_HZ / 1000) * SERIAL_HOLD_MS;
    localparam integer GAP_CYCLES = (CLK_HZ / 1000) * SERIAL_GAP_MS;
    localparam integer TIMER_W = $clog2((HOLD_CYCLES > GAP_CYCLES ? HOLD_CYCLES : GAP_CYCLES) + 1);

    reg [6:0] ser_idx = 7'd0;
    reg ser_shift = 1'b0;
    reg ser_ctrl = 1'b0;
    reg ser_active = 1'b0;
    reg [TIMER_W-1:0] ser_timer = 0;

    function automatic [8:0] ascii_to_key(input [7:0] ch);
        reg sh;
        reg ct;
        reg [6:0] idx;
        begin
            sh = 1'b0;
            ct = 1'b0;
            idx = 7'd0;
            case (ch)
                8'h08, 8'h7F: idx = 7'd29; // Backspace / left arrow
                8'h09: idx = 7'd49;        // Tab / home
                8'h0D, 8'h0A: idx = 7'd48; // Enter
                8'h1B: idx = 7'd50;        // Escape
                8'h20: idx = 7'd31;        // Space
                8'h21: begin idx = 7'd33; sh = 1'b1; end // !
                8'h22: begin idx = 7'd34; sh = 1'b1; end // "
                8'h23: begin idx = 7'd35; sh = 1'b1; end // #
                8'h24: begin idx = 7'd36; sh = 1'b1; end // $
                8'h25: begin idx = 7'd37; sh = 1'b1; end // %
                8'h26: begin idx = 7'd38; sh = 1'b1; end // &
                8'h27: idx = 7'd39;        // '
                8'h28: begin idx = 7'd40; sh = 1'b1; end // (
                8'h29: begin idx = 7'd41; sh = 1'b1; end // )
                8'h2A: begin idx = 7'd42; sh = 1'b1; end // *
                8'h2B: begin idx = 7'd43; sh = 1'b1; end // +
                8'h2C: idx = 7'd44;        // ,
                8'h2D: idx = 7'd45;        // -
                8'h2E: idx = 7'd46;        // .
                8'h2F: idx = 7'd47;        // /
                8'h30: idx = 7'd32;        // 0
                8'h31: idx = 7'd33;
                8'h32: idx = 7'd34;
                8'h33: idx = 7'd35;
                8'h34: idx = 7'd36;
                8'h35: idx = 7'd37;
                8'h36: idx = 7'd38;
                8'h37: idx = 7'd39;
                8'h38: idx = 7'd40;
                8'h39: idx = 7'd41;
                8'h3A: begin idx = 7'd42; sh = 1'b1; end // :
                8'h3B: idx = 7'd43;        // ;
                8'h3C: begin idx = 7'd44; sh = 1'b1; end // <
                8'h3D: idx = 7'd45;        // =
                8'h3E: begin idx = 7'd46; sh = 1'b1; end // >
                8'h3F: begin idx = 7'd47; sh = 1'b1; end // ?
                8'h40: idx = 7'd0;         // @
                8'h5B: begin idx = 7'd40; ct = 1'b1; end // [ = Ctrl+8
                8'h5C: begin idx = 7'd47; ct = 1'b1; end // \ = Ctrl+/
                8'h5D: begin idx = 7'd41; ct = 1'b1; end // ] = Ctrl+9
                8'h5E: begin idx = 7'd38; sh = 1'b1; end // ^ = Shift+6 (or Ctrl+7)
                8'h5F: begin idx = 7'd45; ct = 1'b1; end // _ = Ctrl+-
                8'h60: begin idx = 7'd35; ct = 1'b1; end // ` = Ctrl+3 (~)
                8'h7B: begin idx = 7'd44; sh = 1'b1; ct = 1'b1; end
                8'h7C: begin idx = 7'd33; sh = 1'b1; ct = 1'b1; end
                8'h7D: begin idx = 7'd46; sh = 1'b1; ct = 1'b1; end
                8'h7E: begin idx = 7'd35; ct = 1'b1; end
                8'h80: idx = 7'd27;        // Serial escape: Up
                8'h81: idx = 7'd28;        // Serial escape: Down
                8'h82: idx = 7'd30;        // Serial escape: Right
                default: begin
                    if (ch >= 8'h41 && ch <= 8'h5A) begin
                        idx = {2'b00, ch[4:0]} + 7'd0;
                        sh = 1'b1;
                    end else if (ch >= 8'h61 && ch <= 8'h7A) begin
                        idx = {2'b00, ch[4:0]};
                    end else if (ch >= 8'h01 && ch <= 8'h1A) begin
                        idx = {2'b00, ch[4:0]};
                        ct = 1'b1;
                    end
                end
            endcase
            ascii_to_key = {ct, sh, idx};
        end
    endfunction

    wire [8:0] ser_decoded = ascii_to_key(ser_char);
    wire ser_busy = ser_active || (ser_timer != 0);
    assign ser_ready = reset_n && !ser_busy;

    // ------------------------------------------------------------------------
    // Combined matrix state
    // ------------------------------------------------------------------------
    reg [72:0] ps2_keys = 73'd0;
    reg ps2_lshift = 1'b0;
    reg ps2_rshift = 1'b0;
    reg ps2_lalt = 1'b0;
    reg ps2_ctrl = 1'b0;
    reg ps2_shift_override = 1'b0;
    reg ps2_force_shift = 1'b0;

    wire any_shift = ps2_lshift | ps2_rshift | ps2_force_shift;

    always @(posedge clk) begin
        if (!reset_n) begin
            ps2_keys <= 73'd0;
            ps2_lshift <= 1'b0;
            ps2_rshift <= 1'b0;
            ps2_lalt <= 1'b0;
            ps2_ctrl <= 1'b0;
            ps2_shift_override <= 1'b0;
            ps2_force_shift <= 1'b0;
            ser_active <= 1'b0;
            ser_timer <= 0;
            ser_idx <= 7'd0;
            ser_shift <= 1'b0;
            ser_ctrl <= 1'b0;
        end else begin
            if (ser_valid && !ser_busy) begin
                ser_idx <= ser_decoded[6:0];
                ser_shift <= ser_decoded[7];
                ser_ctrl <= ser_decoded[8];
                ser_active <= 1'b1;
                ser_timer <= HOLD_CYCLES[TIMER_W-1:0];
            end else if (ser_timer != 0) begin
                ser_timer <= ser_timer - 1'b1;
                if (ser_timer == 1 && ser_active) begin
                    ser_active <= 1'b0;
                    ser_timer <= GAP_CYCLES[TIMER_W-1:0];
                end
            end

            if (scan_strobe) begin
                case (scan_code)
                    8'h12: ps2_lshift <= scan_make;
                    8'h59: ps2_rshift <= scan_make;
                    8'h11: ps2_lalt <= scan_make;
                    8'h14: ps2_ctrl <= scan_make;
                    default: begin
                        if (scan_ext) begin
                            case (scan_code)
                                8'h6B: ps2_keys[29] <= scan_make; // Left
                                8'h72: ps2_keys[28] <= scan_make; // Down
                                8'h74: ps2_keys[30] <= scan_make; // Right
                                8'h75: ps2_keys[27] <= scan_make; // Up
                                8'h6C: ps2_keys[49] <= scan_make; // Home / Tab
                                8'h71: ps2_keys[66] <= scan_make; // Del
                                8'h70: ps2_keys[65] <= scan_make; // Ins
                                default: ;
                            endcase
                        end else begin
                            case (scan_code)
                                8'h05: ps2_keys[53] <= scan_make; // F1
                                8'h06: ps2_keys[54] <= scan_make; // F2
                                8'h04: ps2_keys[56] <= scan_make; // F3
                                8'h0C: ps2_keys[57] <= scan_make; // F4
                                8'h03: ps2_keys[58] <= scan_make; // F5
                                8'h0B: ps2_keys[59] <= scan_make; // F6
                                8'h83: ps2_keys[60] <= scan_make; // F7
                                8'h0A: ps2_keys[61] <= scan_make; // F8
                                8'h01: ps2_keys[62] <= scan_make; // F9
                                8'h09: ps2_keys[63] <= scan_make; // F10
                                8'h0D: ps2_keys[49] <= scan_make; // Tab
                                8'h76: ps2_keys[50] <= scan_make; // Esc
                                8'h5A: ps2_keys[48] <= scan_make; // Enter
                                8'h66: ps2_keys[29] <= scan_make; // Backspace
                                8'h29: ps2_keys[31] <= scan_make; // Space
                                8'h16: ps2_keys[33] <= scan_make; // 1 / !
                                8'h1E: begin                      // 2 / @
                                    ps2_keys[34] <= scan_make && !any_shift;
                                    ps2_keys[0]  <= scan_make && any_shift;
                                end
                                8'h26: begin                     // 3 / # (~ = Ctrl+3)
                                    ps2_keys[35] <= scan_make && !ps2_ctrl;
                                    if (ps2_ctrl) ps2_keys[52] <= scan_make;
                                end
                                8'h25: ps2_keys[36] <= scan_make; // 4 / $
                                8'h2E: ps2_keys[37] <= scan_make; // 5 / %
                                8'h36: begin                     // 6 / &
                                    ps2_keys[38] <= scan_make;
                                end
                                8'h3D: begin                     // 7 / '
                                    ps2_keys[39] <= scan_make && !any_shift;
                                    if (scan_make && any_shift) ps2_force_shift <= 1'b1;
                                    else if (!scan_make) ps2_force_shift <= 1'b0;
                                end
                                8'h3E: begin                     // 8 / ( / * / [
                                    if (!scan_make) begin
                                        ps2_keys[40] <= 1'b0;
                                        ps2_keys[42] <= 1'b0;
                                    end else if (ps2_ctrl) begin
                                        ps2_keys[40] <= 1'b1;
                                    end else if (any_shift) begin
                                        ps2_keys[42] <= 1'b1;
                                    end else begin
                                        ps2_keys[40] <= 1'b1;
                                    end
                                end
                                8'h46: begin                     // 9 / )
                                    ps2_keys[41] <= scan_make && !any_shift;
                                    ps2_keys[40] <= scan_make && any_shift;
                                end
                                8'h45: begin                     // 0 / )
                                    ps2_keys[32] <= scan_make && !any_shift;
                                    ps2_keys[41] <= scan_make && any_shift;
                                end
                                8'h4E: begin                     // - / _ (=Ctrl+-)
                                    ps2_keys[45] <= scan_make;
                                    if (ps2_ctrl && scan_make) ps2_shift_override <= 1'b1;
                                    else if (!scan_make) ps2_shift_override <= 1'b0;
                                end
                                8'h55: begin                     // = / +
                                    ps2_keys[45] <= scan_make && !any_shift;
                                    ps2_keys[43] <= scan_make && any_shift;
                                end
                                8'h4C: begin                     // ; / :
                                    ps2_keys[43] <= scan_make && !any_shift;
                                    ps2_keys[42] <= scan_make && any_shift;
                                end
                                8'h41: begin                     // , / <
                                    ps2_keys[44] <= scan_make;
                                    if (ps2_ctrl && scan_make) ps2_shift_override <= 1'b1;
                                    else if (!scan_make) ps2_shift_override <= 1'b0;
                                end
                                8'h49: begin                     // . / >
                                    ps2_keys[46] <= scan_make;
                                    if (ps2_ctrl && scan_make) ps2_shift_override <= 1'b1;
                                    else if (!scan_make) ps2_shift_override <= 1'b0;
                                end
                                8'h4A: begin                     // / / ?
                                    ps2_keys[47] <= scan_make;
                                    if (ps2_ctrl && scan_make) ps2_shift_override <= 1'b1;
                                    else if (!scan_make) ps2_shift_override <= 1'b0;
                                end
                                8'h52: begin                     // ' / "
                                    ps2_keys[39] <= scan_make && !any_shift;
                                    ps2_keys[34] <= scan_make && any_shift;
                                    if (scan_make && !any_shift) ps2_force_shift <= 1'b1;
                                    else if (!scan_make) ps2_force_shift <= 1'b0;
                                end
                                8'h54: begin                     // [ / { (=Ctrl+8 / Ctrl+,)
                                    if (!scan_make) begin
                                        ps2_keys[40] <= 1'b0;
                                        ps2_keys[44] <= 1'b0;
                                    end else if (any_shift) begin
                                        ps2_keys[44] <= 1'b1;
                                        ps2_ctrl <= 1'b1;
                                        ps2_shift_override <= 1'b1;
                                    end else begin
                                        ps2_keys[40] <= 1'b1;
                                        ps2_ctrl <= 1'b1;
                                    end
                                end
                                8'h5B: begin                     // ] / } (=Ctrl+9 / Ctrl+.)
                                    if (!scan_make) begin
                                        ps2_keys[41] <= 1'b0;
                                        ps2_keys[46] <= 1'b0;
                                    end else if (any_shift) begin
                                        ps2_keys[46] <= 1'b1;
                                        ps2_ctrl <= 1'b1;
                                        ps2_shift_override <= 1'b1;
                                    end else begin
                                        ps2_keys[41] <= 1'b1;
                                        ps2_ctrl <= 1'b1;
                                    end
                                end
                                8'h5D: begin                     // \ / | (=Ctrl+/ / Ctrl+1)
                                    if (!scan_make) begin
                                        ps2_keys[47] <= 1'b0;
                                        ps2_keys[33] <= 1'b0;
                                    end else if (any_shift) begin
                                        ps2_keys[33] <= 1'b1;
                                        ps2_ctrl <= 1'b1;
                                        ps2_shift_override <= 1'b1;
                                    end else begin
                                        ps2_keys[47] <= 1'b1;
                                        ps2_ctrl <= 1'b1;
                                    end
                                end
                                default: begin
                                    if (scan_code >= 8'h1C && scan_code <= 8'h4D) begin
                                        case (scan_code)
                                            8'h1C: ps2_keys[1]  <= scan_make; // A
                                            8'h32: ps2_keys[2]  <= scan_make; // B
                                            8'h21: ps2_keys[3]  <= scan_make; // C
                                            8'h23: ps2_keys[4]  <= scan_make; // D
                                            8'h24: ps2_keys[5]  <= scan_make; // E
                                            8'h2B: ps2_keys[6]  <= scan_make; // F
                                            8'h34: ps2_keys[7]  <= scan_make; // G
                                            8'h33: ps2_keys[8]  <= scan_make; // H
                                            8'h43: ps2_keys[9]  <= scan_make; // I
                                            8'h3B: ps2_keys[10] <= scan_make; // J
                                            8'h42: ps2_keys[11] <= scan_make; // K
                                            8'h4B: ps2_keys[12] <= scan_make; // L
                                            8'h3A: ps2_keys[13] <= scan_make; // M
                                            8'h31: ps2_keys[14] <= scan_make; // N
                                            8'h44: ps2_keys[15] <= scan_make; // O
                                            8'h4D: ps2_keys[16] <= scan_make; // P
                                            8'h15: ps2_keys[17] <= scan_make; // Q
                                            8'h2D: ps2_keys[18] <= scan_make; // R
                                            8'h1B: ps2_keys[19] <= scan_make; // S
                                            8'h2C: ps2_keys[20] <= scan_make; // T
                                            8'h3C: ps2_keys[21] <= scan_make; // U
                                            8'h2A: ps2_keys[22] <= scan_make; // V
                                            8'h1D: ps2_keys[23] <= scan_make; // W
                                            8'h22: ps2_keys[24] <= scan_make; // X
                                            8'h35: ps2_keys[25] <= scan_make; // Y
                                            8'h1A: ps2_keys[26] <= scan_make; // Z
                                            default: ;
                                        endcase
                                    end
                                end
                            endcase
                        end
                    end
                endcase
            end
        end
    end

    always @* begin
        keys = ps2_keys;
        shift = any_shift & ~ps2_shift_override;
        shift_override = ps2_shift_override;
        kbd_reset = ps2_lalt && ps2_ctrl && ps2_keys[66];

        if (ser_active) begin
            keys[ser_idx] = 1'b1;
            if (ser_shift)
                shift = 1'b1;
            if (ser_ctrl)
                keys[52] = 1'b1;
            if (ser_shift || ser_ctrl)
                shift_override = 1'b1;
        end
    end
endmodule
