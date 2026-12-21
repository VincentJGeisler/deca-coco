// 6847 display scan conversion, 256x192 logical pixels doubled to 512x384
// inside standard VGA-size 640x480 HDMI timing (25 MHz pixel clock).
module coco_vdg_video (
    input wire clk,
    input wire reset_n,
    input wire [15:0] sam,
    input wire [7:0] vdg,
    input wire native_video,
    output reg [15:0] video_address,
    input wire [7:0] video_data,
    output wire [3:0] console_row,
    output wire [4:0] console_column,
    input wire [7:0] console_data,
    output reg pixel_clock,
    output reg [23:0] rgb,
    output reg de, hs, vs
);
    reg [9:0] h_count, v_count;
    wire active = h_count < 640 && v_count < 480;
    wire body = h_count >= 64 && h_count < 576 && v_count >= 48 && v_count < 432;
    wire [7:0] x = (h_count - 10'd64) >> 1;
    wire [7:0] y = (v_count - 10'd48) >> 1;
    wire [3:0] glyph_row = y % 12;
    assign console_row = y / 12;
    assign console_column = x[7:3];

    wire graphics = native_video && vdg[7];
    wire [2:0] gm = vdg[6:4];
    wire color_set = native_video && vdg[3];
    wire [2:0] sam_mode = sam[2:0];
    reg [7:0] scan_row;
    reg [12:0] row_offset;
    reg [4:0] byte_column;

    // Normal SAM modes and the 32-byte SG8/SG12/SG24 variants. The VDG
    // independently selects 16- or 32-byte scanlines from its graphics pins.
    always @* begin
        case (sam_mode)
            0: scan_row = y / 12;
            1, 2: scan_row = y / 3;
            3, 4: scan_row = y >> 1;
            default: scan_row = y;
        endcase
        if (sam_mode == 1 || sam_mode == 3 || sam_mode == 5)
            row_offset = {1'b0, scan_row, 4'b0};
        else
            row_offset = {scan_row, 5'b0};
        if (graphics && (gm == 0 || gm == 1 || gm == 3 || gm == 5))
            byte_column = {1'b0, x[7:4]};
        else
            byte_column = x[7:3];
        video_address = {sam[9:3], 9'b0} + row_offset + byte_column;
    end

    // Registered RAM and font lookups. Delay sync, blanking and coordinates
    // by the same pipeline stages so RGB is sampled on the following rising edge.
    reg [7:0] x1, x2, cell2;
    reg [3:0] row1, row2;
    reg body1, body2, de1, de2, hs1, hs2, vs1, vs2;
    reg graphics1, graphics2, css1, css2, sg6_1, sg6_2;
    reg native1;
    reg [2:0] gm1, gm2;
    wire [7:0] cell1 = native1 ? video_data : console_data;
    wire [7:0] glyph;
    mc6847_ntsc char_rom (
        .CLK(clk), .ADDR({1'b0, cell1[5:0], row1}), .DATA(glyph)
    );

    always @(posedge clk) begin
        x1 <= x;
        x2 <= x1;
        row1 <= glyph_row;
        row2 <= row1;
        cell2 <= cell1;
        native1 <= native_video;
        body1 <= body;
        body2 <= body1;
        de1 <= active;
        de2 <= de1;
        hs1 <= !(h_count >= 656 && h_count < 752);
        hs2 <= hs1;
        vs1 <= !(v_count >= 490 && v_count < 492);
        vs2 <= vs1;
        graphics1 <= graphics;
        graphics2 <= graphics1;
        css1 <= color_set;
        css2 <= css1;
        gm1 <= gm;
        gm2 <= gm1;
        sg6_1 <= native_video && vdg[4];
        sg6_2 <= sg6_1;
    end

    function automatic [23:0] palette(input [2:0] color);
        case (color)
            0: palette = 24'h00C000;
            1: palette = 24'hE0DC20;
            2: palette = 24'h3030D8;
            3: palette = 24'hE02820;
            4: palette = 24'hE8E0C0;
            5: palette = 24'h20D8D8;
            6: palette = 24'hD838D0;
            7: palette = 24'hE89020;
        endcase
    endfunction

    reg [23:0] color_rgb;
    reg [2:0] dot_index;
    reg [1:0] color_index;
    reg [2:0] sg_index;
    reg [23:0] bright, dark;
    always @* begin
        bright = css2 ? palette(7) : palette(0);
        dark = css2 ? 24'h402000 : 24'h003000;
        color_rgb = 0;
        dot_index = 0;
        color_index = 0;
        sg_index = 0;
        if (body2) begin
            if (graphics2) begin
                if (!gm2[0]) begin // 2-bit color graphics
                    dot_index = gm2 == 0 ? {1'b0, x2[3:2]} : {1'b0, x2[2:1]};
                    color_index = (cell2 >> (6 - {dot_index[1:0], 1'b0}));
                    color_rgb = palette({css2, color_index});
                end else begin // 1-bit resolution graphics
                    dot_index = gm2 == 7 ? x2[2:0] : x2[3:1];
                    if (cell2[7-dot_index])
                        color_rgb = palette(css2 ? 3'd4 : 3'd0);
                end
            end else if (cell2[7]) begin
                if (sg6_2) begin
                    sg_index = 5 - ((row2 / 4) * 2 + x2[2]);
                    if (cell2[sg_index]) color_rgb = palette({css2, cell2[7:6]});
                end else begin
                    sg_index = 3 - {row2 >= 6, x2[2]};
                    if (cell2[sg_index]) color_rgb = palette(cell2[6:4]);
                end
            end else begin
                // Stock CoCo screen codes $40-$7F are dark glyphs on bright green/orange.
                color_rgb = (glyph[7-x2[2:0]] == cell2[6]) ? dark : bright;
            end
        end else if (de2 && graphics2) begin
            color_rgb = palette(css2 ? 3'd4 : 3'd0);
        end
    end

    // Launch data on the falling edge of the forwarded pixel clock.
    always @(posedge clk) begin
        if (!reset_n) begin
            pixel_clock <= 0;
            h_count <= 0;
            v_count <= 0;
            rgb <= 0;
            de <= 0;
            hs <= 1;
            vs <= 1;
        end else begin
            pixel_clock <= !pixel_clock;
            if (pixel_clock) begin
                rgb <= color_rgb;
                de <= de2;
                hs <= hs2;
                vs <= vs2;
                if (h_count == 799) begin
                    h_count <= 0;
                    v_count <= v_count == 524 ? 10'd0 : v_count + 1'b1;
                end else h_count <= h_count + 1'b1;
            end
        end
    end
endmodule
