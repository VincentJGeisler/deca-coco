// Native CoCo 1/2 (SAM/MC6847) and CoCo 3 (GIME) video scan converter.
// During each 640x480 HDMI horizontal blanking interval, the upcoming CoCo
// scanline is fetched from system RAM port B and decoded into a ping-pong
// 128x32-bit palette-index line buffer (one M9K block). Active display reads
// the line buffer at 25 MHz and applies the GIME or MC6847 color table.
module coco_native_video #(
    parameter FONT_MIF = "../roms/coco3_font.mif"
) (
    input  wire        clk,
    input  wire        reset_n,
    output reg  [16:0] vid_addr,
    input  wire [7:0]  vid_data,
    input  wire        coco1_mode,
    input  wire        grmode,
    input  wire [3:0]  hres,
    input  wire [1:0]  cres,
    input  wire [2:0]  lpr,
    input  wire [5:0]  border_color,
    input  wire [95:0] palette_flat,
    input  wire [16:0] screen_start,
    input  wire [3:0]  vert_fine_scrl,
    input  wire        hven,
    input  wire [6:0]  hor_offset,
    input  wire [6:0]  sam_offset,
    input  wire [2:0]  sam_mode,
    input  wire        gime_blink,
    input  wire [7:0]  vdg_pins,
    output reg         coco_hsync_n,
    output reg         coco_vsync_n,
    output reg         pixel_clock,
    output reg  [23:0] rgb,
    output reg         de,
    output reg         hs,
    output reg         vs
);
    // ------------------------------------------------------------------------
    // Guest CoCo sync timing: ~15.7 kHz HSYNC and ~59.7 Hz VSYNC from 50 MHz.
    // ------------------------------------------------------------------------
    reg [11:0] coco_hcnt = 12'd0;
    reg [8:0]  coco_vcnt = 9'd0;
    always @(posedge clk) begin
        if (!reset_n) begin
            coco_hcnt <= 12'd0;
            coco_vcnt <= 9'd0;
            coco_hsync_n <= 1'b1;
            coco_vsync_n <= 1'b1;
        end else begin
            if (coco_hcnt == 12'd3184) begin
                coco_hcnt <= 12'd0;
                coco_vcnt <= (coco_vcnt == 9'd262) ? 9'd0 : coco_vcnt + 1'b1;
            end else begin
                coco_hcnt <= coco_hcnt + 1'b1;
            end
            coco_hsync_n <= (coco_hcnt < 12'd64) ? 1'b0 : 1'b1;
            coco_vsync_n <= (coco_vcnt < 9'd3) ? 1'b0 : 1'b1;
        end
    end

    // ------------------------------------------------------------------------
    // HDMI 640x480@60Hz timing (25 MHz pixel clock = 50 MHz / 2)
    // ------------------------------------------------------------------------
    reg [9:0] h_count = 10'd0;
    reg [9:0] v_count = 10'd0;
    reg pix_phase = 1'b0;

    wire in_vwin_next = coco1_mode ? (v_count >= 10'd47 && v_count < 10'd431) :
                                           (v_count >= 10'd39 && v_count < 10'd439);
    wire [8:0] next_coco_y = in_vwin_next ? ((v_count + 10'd1 - (coco1_mode ? 10'd48 : 10'd40)) >> 1) : 9'd0;

    reg [9:0] bank_x_start [0:1];
    reg [9:0] bank_width   [0:1];
    reg       bank_scale2  [0:1];
    reg       bank_coco1   [0:1];
    wire disp_bank = v_count[0];
    wire fetch_bank = ~v_count[0];

    // ------------------------------------------------------------------------
    // HBlank scanline fetch FSM
    // ------------------------------------------------------------------------
    localparam [3:0] F_IDLE     = 4'd0,
                     F_GFX_PRIME = 4'd1, F_GFX_CAP = 4'd2,
                     F_TXT1_A   = 4'd3, F_TXT1_CAP = 4'd4, F_TXT1_WR = 4'd5,
                     F_TXT2_A   = 4'd6, F_TXT2_B = 4'd7, F_TXT2_C = 4'd8, F_TXT2_D = 4'd9,
                     F_TXT1_RAM = 4'd10, F_TXT1_FONT = 4'd11;

    reg [3:0] fstate = F_IDLE;
    reg [7:0] byte_idx = 8'd0;
    reg [7:0] total_bytes = 8'd32;
    reg [16:0] line_base = 17'd0;
    reg [3:0] line_vlpr = 4'd0;
    reg line_coco1 = 1'b0;
    reg line_grmode = 1'b0;
    reg line_css = 1'b0;
    reg line_sg6 = 1'b0;
    reg [2:0] line_gm = 3'd0;
    reg [1:0] line_cres = 2'd0;
    reg line_4x = 1'b0;      // CoCo 1/2 16-byte modes stretch each byte 4x horizontally
    reg [31:0] pack_shift = 32'd0;
    reg [3:0] pack_count = 4'd0;
    reg [6:0] lb_waddr = 7'd0;
    reg lb_wren = 1'b0;
    reg [31:0] lb_wdata = 32'd0;

    reg [7:0] char_code = 8'd0;
    reg [7:0] attr_reg = 8'h07;
    reg [10:0] c3_font_addr = 11'd0;
    reg [7:0] c3_font_data;
    reg [7:0] mc_font_data;

    wire [7:0] c3_glyph = (attr_reg[7] && gime_blink) ? 8'h00 :
                          (attr_reg[6] && line_vlpr == 4'd7) ? 8'h7E : c3_font_data;

    wire [2:0] vdg_gm = vdg_pins[6:4];
    wire vdg_ag = vdg_pins[7];
    wire vdg_css = vdg_pins[3];
    wire vdg_sg6 = vdg_pins[4];

    function automatic [3:0] vdg_text_color(input css, input on);
        vdg_text_color = on ? (css ? 4'd8 : 4'd0) : (css ? 4'd1 : 4'd9);
    endfunction

    function automatic [31:0] expand_gfx8(input [7:0] b, input [1:0] cr);
        integer k;
        reg [31:0] tmp;
        begin
            tmp = 32'd0;
            for (k = 0; k < 8; k = k + 1) begin
                case (cr)
                    2'd0: tmp[k*4 +: 4] = {3'b000, b[7-k]};
                    2'd1: if (k < 4) tmp[k*4 +: 4] = {2'b00, b[7-k*2 -: 2]};
                    2'd2: if (k < 2) tmp[k*4 +: 4] = b[7-k*4 -: 4];
                    default: if (k < 1) tmp[k*4 +: 4] = b[3:0];
                endcase
            end
            expand_gfx8 = tmp;
        end
    endfunction

    function automatic [3:0] gime_px_per_byte(input [1:0] cr);
        case (cr)
            2'd0: gime_px_per_byte = 4'd8;
            2'd1: gime_px_per_byte = 4'd4;
            2'd2: gime_px_per_byte = 4'd2;
            default: gime_px_per_byte = 4'd1;
        endcase
    endfunction

    function automatic [7:0] gime_hres_bytes(input [3:0] hr);
        case (hr)
            4'h0: gime_hres_bytes = 8'd16;
            4'h1: gime_hres_bytes = 8'd20;
            4'h2: gime_hres_bytes = 8'd32;
            4'h3: gime_hres_bytes = 8'd40;
            4'h4: gime_hres_bytes = 8'd64;
            4'h5: gime_hres_bytes = 8'd80;
            4'h6: gime_hres_bytes = 8'd128;
            default: gime_hres_bytes = 8'd160;
        endcase
    endfunction

    function automatic [10:0] gime_hres_width(input [3:0] hr);
        case (hr)
            4'h0: gime_hres_width = 11'd128;
            4'h1: gime_hres_width = 11'd160;
            4'h2: gime_hres_width = 11'd256;
            4'h3: gime_hres_width = 11'd320;
            4'h4: gime_hres_width = 11'd512;
            4'h5: gime_hres_width = 11'd640;
            default: gime_hres_width = 11'd640;
        endcase
    endfunction

    function automatic [4:0] gime_lpr_lines(input [2:0] lp);
        case (lp)
            3'b000, 3'b001: gime_lpr_lines = 5'd1;
            3'b010: gime_lpr_lines = 5'd2;
            3'b011: gime_lpr_lines = 5'd8;
            3'b100: gime_lpr_lines = 5'd9;
            3'b101: gime_lpr_lines = 5'd10;
            3'b110: gime_lpr_lines = 5'd11;
            default: gime_lpr_lines = 5'd16;
        endcase
    endfunction

    reg [8:0] c1_row;
    reg [12:0] c1_row_off;
    always @* begin
        if (sam_mode == 3'd0)
            c1_row = next_coco_y / 9'd12;
        else if (sam_mode == 3'd1 || sam_mode == 3'd2)
            c1_row = next_coco_y / 9'd3;
        else if (sam_mode == 3'd3 || sam_mode == 3'd4)
            c1_row = {1'b0, next_coco_y[8:1]};
        else
            c1_row = next_coco_y;

        if (sam_mode == 3'd1 || sam_mode == 3'd3 || sam_mode == 3'd5)
            c1_row_off = {c1_row[8:0], 4'b0000};
        else
            c1_row_off = {c1_row[7:0], 5'b00000};
    end

    wire [4:0] lpr_lines = gime_lpr_lines(lpr);
    wire [8:0] gime_scrolled_y = next_coco_y + {5'b0, vert_fine_scrl};
    reg [8:0] gime_row;
    reg [3:0] gime_vlpr;
    // Compute constant divisors in parallel instead of synthesizing a variable divider.
    // These registers settle during the active line, before the blanking fetch.
    always @(posedge clk) begin
        case (lpr)
            3'd0, 3'd1: begin gime_row <= gime_scrolled_y; gime_vlpr <= 0; end
            3'd2: begin gime_row <= gime_scrolled_y >> 1; gime_vlpr <= gime_scrolled_y & 1; end
            3'd3: begin gime_row <= gime_scrolled_y >> 3; gime_vlpr <= gime_scrolled_y & 7; end
            3'd4: begin gime_row <= gime_scrolled_y / 9; gime_vlpr <= gime_scrolled_y % 9; end
            3'd5: begin gime_row <= gime_scrolled_y / 10; gime_vlpr <= gime_scrolled_y % 10; end
            3'd6: begin gime_row <= gime_scrolled_y / 11; gime_vlpr <= gime_scrolled_y % 11; end
            3'd7: begin gime_row <= gime_scrolled_y >> 4; gime_vlpr <= gime_scrolled_y & 15; end
        endcase
    end
    wire [7:0] gime_gfx_bytes = gime_hres_bytes(hres);
    wire [10:0] gime_gfx_width = gime_hres_width(hres);
    wire [7:0] gime_txt_chars = (hres[2:0] == 3'd0) ? 8'd32 :
                                (hres[2:0] == 3'd1) ? 8'd40 :
                                (hres[2:0] == 3'd2) ? 8'd64 : 8'd80;
    wire [7:0] gime_txt_bytes = hres[1] ? {gime_txt_chars[6:0], 1'b0} : gime_txt_chars;
    wire [15:0] gime_stride = grmode ? (hven ? 16'd256 : {8'd0, gime_gfx_bytes}) :
                                       (hven ? 16'd256 : {8'd0, gime_txt_bytes});

    wire c1_16byte = vdg_ag && !vdg_gm[0] && (sam_mode == 3'd1 || sam_mode == 3'd3 || sam_mode == 3'd5);

    wire [7:0] vdg_byte = (fstate == F_TXT1_WR) ? char_code : vid_data;

    // Combinational MC6847 byte -> 8 palette indices
    reg [31:0] vdg_pixels;
    reg [3:0] sg_idx;
    integer b;
    always @* begin
        vdg_pixels = 32'd0;
        sg_idx = 4'd0;
        for (b = 0; b < 8; b = b + 1) begin
            if (!line_grmode) begin
                if (!vdg_byte[7]) begin
                    vdg_pixels[b*4 +: 4] = vdg_text_color(line_css, mc_font_data[7-b] == vdg_byte[6]);
                end else if (line_sg6) begin
                    sg_idx = 4'd5 - (({2'b00, line_vlpr[3:2]} * 2) + {3'b0, b[2]});
                    vdg_pixels[b*4 +: 4] = vdg_byte[sg_idx[2:0]] ? {1'b0, line_css, vdg_byte[7:6]} : 4'd15;
                end else begin
                    sg_idx = 4'd3 - {2'b00, (line_vlpr >= 4'd6), b[2]};
                    vdg_pixels[b*4 +: 4] = vdg_byte[sg_idx[2:0]] ? {1'b0, vdg_byte[6:4]} : 4'd15;
                end
            end else if (!line_gm[0]) begin
                vdg_pixels[b*4 +: 4] = {1'b0, line_css, vdg_byte[7 - {b[2:1], 1'b0} -: 2]};
            end else begin
                vdg_pixels[b*4 +: 4] = vdg_byte[7 - b] ? (line_css ? 4'd5 : 4'd0) : 4'd15;
            end
        end
    end

    wire [31:0] gfx_expanded = expand_gfx8(vid_data, line_cres);
    wire [3:0] gfx_ppb = gime_px_per_byte(line_cres);

    always @(posedge clk) begin
        if (!reset_n) begin
            fstate <= F_IDLE;
            lb_wren <= 1'b0;
            lb_waddr <= 7'd0;
            lb_wdata <= 32'd0;
            vid_addr <= 17'd0;
            c3_font_addr <= 11'd0;
            pack_count <= 4'd0;
            pack_shift <= 32'd0;
        end else begin
            lb_wren <= 1'b0;

            case (fstate)
                F_IDLE: begin
                    if (h_count == 10'd640 && !pix_phase) begin
                        pack_count <= 4'd0;
                        pack_shift <= 32'd0;
                        lb_waddr <= 7'h7F; // First registered write increments to column zero.
                        byte_idx <= 8'd0;
                        line_coco1 <= coco1_mode;
                        line_grmode <= grmode;
                        line_css <= vdg_css;
                        line_gm <= vdg_gm;
                        line_sg6 <= vdg_sg6;
                        line_cres <= cres;
                        line_4x <= 1'b0;

                        if (in_vwin_next) begin
                            if (coco1_mode) begin
                                line_base <= {screen_start[16], sam_offset, screen_start[8:0]} + {4'b0, c1_row_off};
                                vid_addr <= {screen_start[16], sam_offset, screen_start[8:0]} + {4'b0, c1_row_off};
                                line_vlpr <= next_coco_y % 9'd12;
                                bank_scale2[fetch_bank] <= 1'b1;
                                bank_coco1[fetch_bank] <= 1'b1;
                                if (c1_16byte) begin
                                    total_bytes <= 8'd16;
                                    line_4x <= 1'b1;
                                    bank_x_start[fetch_bank] <= vdg_gm[0] ? 10'd192 : 10'd256;
                                    bank_width[fetch_bank] <= vdg_gm[0] ? 10'd256 : 10'd128;
                                end else begin
                                    total_bytes <= 8'd32;
                                    bank_x_start[fetch_bank] <= 10'd64;
                                    bank_width[fetch_bank] <= 10'd512;
                                end
                                fstate <= (!vdg_ag && !vdg_sg6) ? F_TXT1_A : F_GFX_PRIME;
                            end else if (!grmode) begin
                                line_base <= screen_start + gime_row * gime_stride + {10'd0, hor_offset};
                                vid_addr <= screen_start + gime_row * gime_stride + {10'd0, hor_offset};
                                line_vlpr <= gime_vlpr;
                                total_bytes <= gime_txt_chars;
                                bank_coco1[fetch_bank] <= 1'b0;
                                if (gime_txt_chars == 8'd80) begin
                                    bank_x_start[fetch_bank] <= 10'd0;
                                    bank_width[fetch_bank] <= 10'd640;
                                    bank_scale2[fetch_bank] <= 1'b0;
                                end else if (gime_txt_chars == 8'd64) begin
                                    bank_x_start[fetch_bank] <= 10'd64;
                                    bank_width[fetch_bank] <= 10'd512;
                                    bank_scale2[fetch_bank] <= 1'b1;
                                end else if (gime_txt_chars == 8'd40) begin
                                    bank_x_start[fetch_bank] <= 10'd0;
                                    bank_width[fetch_bank] <= 10'd640;
                                    bank_scale2[fetch_bank] <= 1'b1;
                                end else begin
                                    bank_x_start[fetch_bank] <= 10'd64;
                                    bank_width[fetch_bank] <= 10'd512;
                                    bank_scale2[fetch_bank] <= 1'b1;
                                end
                                fstate <= hres[1] ? F_TXT2_A : F_TXT1_A;
                            end else begin
                                line_base <= screen_start + gime_row * gime_stride + {10'd0, hor_offset};
                                vid_addr <= screen_start + gime_row * gime_stride + {10'd0, hor_offset};
                                line_vlpr <= 4'd0;
                                total_bytes <= gime_gfx_bytes;
                                bank_coco1[fetch_bank] <= 1'b0;
                                if (gime_gfx_width <= 11'd160) begin
                                    bank_x_start[fetch_bank] <= 10'd64;
                                    bank_width[fetch_bank] <= {gime_gfx_width[8:0], 1'b0};
                                    bank_scale2[fetch_bank] <= 1'b1;
                                end else if (gime_gfx_width <= 11'd320) begin
                                    bank_x_start[fetch_bank] <= 10'd0;
                                    bank_width[fetch_bank] <= 10'd640;
                                    bank_scale2[fetch_bank] <= 1'b1;
                                end else begin
                                    bank_x_start[fetch_bank] <= 10'd0;
                                    bank_width[fetch_bank] <= 10'd640;
                                    bank_scale2[fetch_bank] <= 1'b0;
                                end
                                fstate <= F_GFX_PRIME;
                            end
                        end
                    end
                end

                // Graphics / SG6 / SG4: 1 byte per clock after a 1-clock prime.
                F_GFX_PRIME: begin
                    vid_addr <= line_base + 17'd1;
                    byte_idx <= 8'd1;
                    fstate <= F_GFX_CAP;
                end
                F_GFX_CAP: begin
                    // vid_data holds byte (byte_idx - 1).
                    if (line_coco1) begin
                        if (line_4x) begin
                            // Stretch 4 logical pixels (low half of byte) across 2 words = 16 HDMI px
                            if (!byte_idx[0]) begin
                                lb_wdata <= {
                                    vdg_pixels[15:12], vdg_pixels[15:12],
                                    vdg_pixels[11:8],  vdg_pixels[11:8],
                                    vdg_pixels[7:4],   vdg_pixels[7:4],
                                    vdg_pixels[3:0],   vdg_pixels[3:0]
                                };
                                lb_wren <= 1'b1;
                                lb_waddr <= lb_waddr + 1'b1;
                            end
                        end else begin
                            lb_wdata <= vdg_pixels;
                            lb_wren <= 1'b1;
                            lb_waddr <= lb_waddr + 1'b1;
                        end
                    end else begin
                        case (line_cres)
                            2'd0: begin
                                lb_wdata <= gfx_expanded;
                                lb_wren <= 1'b1;
                                lb_waddr <= lb_waddr + 1'b1;
                            end
                            2'd1: begin
                                if (pack_count == 4'd4) begin
                                    lb_wdata <= {gfx_expanded[15:0], pack_shift[15:0]};
                                    lb_wren <= 1'b1;
                                    lb_waddr <= lb_waddr + 1'b1;
                                    pack_count <= 4'd0;
                                end else begin
                                    pack_shift[15:0] <= gfx_expanded[15:0];
                                    pack_count <= 4'd4;
                                end
                            end
                            2'd2: begin
                                if (pack_count == 4'd6) begin
                                    lb_wdata <= {gfx_expanded[7:0], pack_shift[23:0]};
                                    lb_wren <= 1'b1;
                                    lb_waddr <= lb_waddr + 1'b1;
                                    pack_count <= 4'd0;
                                end else begin
                                    pack_shift <= {pack_shift[15:0], gfx_expanded[7:0]};
                                    pack_count <= pack_count + 4'd2;
                                end
                            end
                            default: begin
                                if (pack_count == 4'd7) begin
                                    lb_wdata <= {gfx_expanded[3:0], pack_shift[27:0]};
                                    lb_wren <= 1'b1;
                                    lb_waddr <= lb_waddr + 1'b1;
                                    pack_count <= 4'd0;
                                end else begin
                                    pack_shift <= {pack_shift[19:0], gfx_expanded[3:0]};
                                    pack_count <= pack_count + 4'd1;
                                end
                            end
                        endcase
                    end

                    if (byte_idx >= total_bytes) begin
                        fstate <= F_IDLE;
                    end else begin
                        vid_addr <= line_base + {9'd0, byte_idx} + 17'd1;
                        byte_idx <= byte_idx + 1'b1;
                    end
                end

                // 1-byte text (CoCo 3 32/40-col no attributes, or CoCo 1/2 alphanumeric)
                F_TXT1_A: begin
                    vid_addr <= line_base + {9'd0, byte_idx};
                    fstate <= F_TXT1_RAM;
                end
                F_TXT1_RAM: begin
                    // RAM port B latches the requested address on this edge.
                    fstate <= F_TXT1_CAP;
                end
                F_TXT1_CAP: begin
                    // vid_data = character code
                    char_code <= vid_data;
                    c3_font_addr <= {vid_data[6:0], line_vlpr};
                    fstate <= F_TXT1_FONT;
                end
                F_TXT1_FONT: begin
                    // Both character ROMs are synchronous; wait for this glyph.
                    fstate <= F_TXT1_WR;
                end
                F_TXT1_WR: begin
                    if (line_coco1) begin
                        lb_wdata <= vdg_pixels;
                    end else begin
                        lb_wdata <= {
                            c3_font_data[7] ? 4'h1 : 4'h0,
                            c3_font_data[6] ? 4'h1 : 4'h0,
                            c3_font_data[5] ? 4'h1 : 4'h0,
                            c3_font_data[4] ? 4'h1 : 4'h0,
                            c3_font_data[3] ? 4'h1 : 4'h0,
                            c3_font_data[2] ? 4'h1 : 4'h0,
                            c3_font_data[1] ? 4'h1 : 4'h0,
                            c3_font_data[0] ? 4'h1 : 4'h0
                        };
                    end
                    lb_wren <= 1'b1;
                    lb_waddr <= lb_waddr + 1'b1;
                    if (byte_idx + 1'b1 >= total_bytes) begin
                        fstate <= F_IDLE;
                    end else begin
                        byte_idx <= byte_idx + 1'b1;
                        fstate <= F_TXT1_A;
                    end
                end

                // 2-byte GIME text (char + attribute): prime 2 clocks, then 2 clocks/char.
                F_TXT2_A: begin
                    vid_addr <= line_base + 17'd1; // attr 0
                    fstate <= F_TXT2_B;
                end
                F_TXT2_B: begin
                    // vid_data = char 0
                    c3_font_addr <= {vid_data[6:0], line_vlpr};
                    vid_addr <= line_base + 17'd2; // char 1
                    byte_idx <= 8'd0;
                    fstate <= F_TXT2_C;
                end
                F_TXT2_C: begin
                    // vid_data = attr N
                    attr_reg <= vid_data;
                    vid_addr <= line_base + {9'd0, byte_idx} + 17'd3; // attr N+1
                    fstate <= F_TXT2_D;
                end
                F_TXT2_D: begin
                    // c3_font_data = glyph N, attr_reg = attr N, vid_data = char N+1
                    lb_wdata <= {
                        c3_glyph[7] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[6] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[5] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[4] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[3] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[2] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[1] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]},
                        c3_glyph[0] ? {1'b1, attr_reg[5:3]} : {1'b0, attr_reg[2:0]}
                    };
                    lb_wren <= 1'b1;
                    lb_waddr <= lb_waddr + 1'b1;
                    if (byte_idx + 1'b1 >= total_bytes) begin
                        fstate <= F_IDLE;
                    end else begin
                        c3_font_addr <= {vid_data[6:0], line_vlpr};
                        vid_addr <= line_base + {9'd0, byte_idx} + 17'd4; // char N+2
                        byte_idx <= byte_idx + 1'b1;
                        fstate <= F_TXT2_C;
                    end
                end

                default: fstate <= F_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------------
    // Dual-port ping-pong line buffer (128 x 32 bits = 1 M9K)
    // ------------------------------------------------------------------------
    (* ramstyle = "M9K" *) reg [31:0] line_buf [0:127];
    wire [9:0] disp_h = h_count - bank_x_start[disp_bank];
    wire [9:0] disp_coco_x = bank_scale2[disp_bank] ? {1'b0, disp_h[9:1]} : disp_h;
    wire in_disp_win = (h_count >= bank_x_start[disp_bank]) &&
                       (h_count < bank_x_start[disp_bank] + bank_width[disp_bank]) &&
                       (bank_coco1[disp_bank] ? (v_count >= 10'd48 && v_count < 10'd432) :
                                                (v_count >= 10'd40 && v_count < 10'd440));
    wire [6:0] lb_raddr = {disp_bank, disp_coco_x[8:3]};

    reg [31:0] lb_q;
    reg [2:0] nib_d1;
    reg de_d1, hs_d1, vs_d1, coco1_d1, inwin_d1;
    always @(posedge clk) begin
        lb_q <= line_buf[lb_raddr];
        if (lb_wren)
            line_buf[{fetch_bank, lb_waddr[5:0]}] <= lb_wdata;

        nib_d1 <= disp_coco_x[2:0];
        inwin_d1 <= in_disp_win;
        coco1_d1 <= bank_coco1[disp_bank];
        de_d1 <= (h_count < 10'd640 && v_count < 10'd480);
        hs_d1 <= !(h_count >= 10'd656 && h_count < 10'd752);
        vs_d1 <= !(v_count >= 10'd490 && v_count < 10'd492);
    end

    function automatic [23:0] gime_rgb(input [5:0] p);
        gime_rgb = {{4{p[5]}}, {4{p[2]}},
                    {4{p[4]}}, {4{p[1]}},
                    {4{p[3]}}, {4{p[0]}}};
    endfunction

    function automatic [23:0] mc6847_rgb(input [3:0] c);
        case (c)
            4'd0: mc6847_rgb = 24'h00C000;
            4'd1: mc6847_rgb = 24'h402000;
            4'd2: mc6847_rgb = 24'hE0DC20;
            4'd3: mc6847_rgb = 24'h3030D8;
            4'd4: mc6847_rgb = 24'hE02820;
            4'd5: mc6847_rgb = 24'hE8E0C0;
            4'd6: mc6847_rgb = 24'h20D8D8;
            4'd7: mc6847_rgb = 24'hD838D0;
            4'd8: mc6847_rgb = 24'hE89020;
            4'd9: mc6847_rgb = 24'h003000;
            default: mc6847_rgb = 24'h000000;
        endcase
    endfunction

    wire [3:0] out_idx = lb_q[{nib_d1, 2'b00} +: 4];
    wire [5:0] pal_val = palette_flat[out_idx*6 +: 6];
    wire [23:0] pixel_rgb = !inwin_d1 ? (coco1_d1 ? 24'h000000 : gime_rgb(border_color)) :
                            (coco1_d1 ? mc6847_rgb(out_idx) : gime_rgb(pal_val));

    always @(posedge clk) begin
        if (!reset_n) begin
            pixel_clock <= 1'b0;
            h_count <= 10'd0;
            v_count <= 10'd0;
            rgb <= 24'd0;
            de <= 1'b0;
            hs <= 1'b1;
            vs <= 1'b1;
        end else begin
            pixel_clock <= !pixel_clock;
            if (pixel_clock) begin
                rgb <= pixel_rgb;
                de <= de_d1;
                hs <= hs_d1;
                vs <= vs_d1;
                if (h_count == 10'd799) begin
                    h_count <= 10'd0;
                    v_count <= (v_count == 10'd524) ? 10'd0 : v_count + 1'b1;
                end else begin
                    h_count <= h_count + 1'b1;
                end
            end
        end
    end

    mc6847_ntsc char_rom (
        .CLK(clk),
        .ADDR({1'b0, char_code[5:0], line_vlpr}),
        .DATA(mc_font_data)
    );

    altsyncram #(
        .operation_mode("ROM"), .width_a(8), .widthad_a(12),
        .numwords_a(4096), .outdata_reg_a("UNREGISTERED"),
        .ram_block_type("M9K"), .intended_device_family("MAX 10"),
        .init_file(FONT_MIF)
    ) coco3_font_rom (
        .clock0(clk), .address_a({1'b0, c3_font_addr}),
        .data_a(8'h00), .wren_a(1'b0), .q_a(c3_font_data)
    );
endmodule
