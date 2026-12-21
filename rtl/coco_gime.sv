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

// CoCo 3 GIME (TCC1014) + CoCo 1/2 SAM registers and physical memory mapping.
// Semantics follow CoCo3_MiSTer coco3fpga.sv, adapted to 128 KiB physical RAM.
module coco_gime (
    input  wire        clk,
    input  wire        reset_n,
    input  wire        bus_commit,
    input  wire [15:0] addr,
    input  wire        rw,
    input  wire [7:0]  data_in,
    output reg  [7:0]  reg_data_out,
    output wire        reg_sel,
    output wire [16:0] ram_addr,
    output wire        ram_sel,
    output wire        rom32_sel,
    output wire        rom16_sel,
    output wire [14:0] rom32_addr,
    output wire        ext_rom_sel,
    output wire        coco2_ext_sel,
    output wire        coco2_bas_sel,
    output wire        disk_rom_sel,
    output wire        coco1_mode,
    output wire        grmode,
    output wire [3:0]  hres,
    output wire [1:0]  cres,
    output wire [2:0]  lpr,
    output wire [5:0]  border_color,
    output wire [95:0] palette_flat,
    output wire [16:0] screen_start,
    output wire [3:0]  vert_fine_scrl,
    output wire        hven,
    output wire [6:0]  hor_offset,
    output wire [6:0]  sam_offset,
    output wire [2:0]  sam_mode,
    output wire        gime_blink,
    input  wire        hsync1_pol,
    input  wire        vsync1_pol,
    input  wire        key_any,
    input  wire        cart_int_n,
    input  wire        hsync_n,
    input  wire        vsync_n,
    input  wire        clk_894k_en,
    output wire        cpu_irq_n,
    output wire        cpu_firq_n,
    output wire        cpu_fast,
    input  wire        pia_irq_n,
    input  wire        pia_firq_n
);
    reg [1:0] rom_cfg;
    reg ram_map;
    reg vec_pag_ram;
    reg gime_firq_en, gime_irq_en, mmu_en, coco1;
    reg timer_ins, mmu_tr;
    reg [5:0] mmu [0:15];
    reg [5:0] sam_ext;
    reg [2:0] v_mode;
    reg [6:0] f_offset;
    reg [3:0] tmr_msb;
    reg [7:0] tmr_lsb;
    reg grmode_r, hlpr;
    reg [1:0] lpf;
    reg [3:0] hres_r;
    reg [1:0] cres_r;
    reg [2:0] lpr_r;
    reg [5:0] palette [0:16];
    reg [3:0] vert_fin_scrl;
    reg [5:0] scrn_start_hsb;
    reg [7:0] scrn_start_msb, scrn_start_lsb;
    reg hven_r;
    reg [6:0] hor_offset_r;
    reg rate_fast;

    assign coco1_mode = coco1;
    assign grmode = grmode_r;
    assign hres = hres_r;
    assign cres = cres_r;
    assign lpr = lpr_r;
    assign border_color = palette[16];
    genvar p;
    generate
        for (p = 0; p < 16; p = p + 1) begin : g_pal
            assign palette_flat[p*6 +: 6] = palette[p];
        end
    endgenerate
    assign screen_start = {scrn_start_msb[5:0], scrn_start_lsb, 3'b000};
    assign vert_fine_scrl = vert_fin_scrl;
    assign hven = hven_r;
    assign hor_offset = hor_offset_r;
    assign sam_offset = f_offset;
    assign sam_mode = v_mode;
    assign cpu_fast = rate_fast;

    wire write_cycle = bus_commit && !rw;
    wire read_cycle  = bus_commit && rw;

    // ------------------------------------------------------------------------
    // Physical address and ROM/RAM window decode
    // ------------------------------------------------------------------------
    wire [2:0] slot = addr[15:13];
    wire [3:0] mmu_idx = {mmu_tr, slot};
    wire [5:0] mmu_page = mmu_en ? mmu[mmu_idx] : {3'b111, slot};
    wire in_rom_window = (mmu_page[5:2] == 4'b1111) || !mmu_en;
    wire io_page = (addr[15:8] == 8'hFF);
    wire vec_page = (addr[15:4] == 12'hFFF);
    wire fe_page = (addr[15:8] == 8'hFE);

    // Internal ROM when configured 32K, or upper 16K in 16K+16K mode; vectors always internal ROM.
    wire upper_16k = (slot >= 3'd6);
    wire int_rom_cfg = (rom_cfg[1] == 1'b1) || (!upper_16k && !ram_map);
    wire rom_window_active = addr[15] && in_rom_window && !ram_map && !fe_page && !io_page;

    assign rom32_sel = vec_page || (rom_window_active && int_rom_cfg && rom_cfg[1]);
    assign rom16_sel = rom_window_active && !rom_cfg[1] && !upper_16k;
    assign ext_rom_sel = rom_window_active && !int_rom_cfg;
    assign disk_rom_sel = ext_rom_sel && (slot == 3'd6);

    // CoCo 1/2 profile helpers (used when COCO3 ROM is not fitted).
    assign coco2_ext_sel = !io_page && !vec_page && (slot == 3'd4) && !ram_map && (!mmu_en || mmu_page[5:2] == 4'b1111);
    assign coco2_bas_sel = !io_page && (vec_page || ((slot == 3'd5) && !ram_map && (!mmu_en || mmu_page[5:2] == 4'b1111)));

    assign ram_sel = !io_page && !vec_page && !rom32_sel && !rom16_sel && !ext_rom_sel;
    assign ram_addr = {mmu_page[3:0], addr[12:0]};

    assign rom32_addr = addr[14:0];

    // ------------------------------------------------------------------------
    // GIME register readback
    // ------------------------------------------------------------------------
    wire key_int_n = ~key_any;
    reg timer3_irq_int, hsync3_irq_int, vsync3_irq_int, key3_irq_int, cart3_irq_int;
    reg timer3_firq_int, hsync3_firq_int, vsync3_firq_int, key3_firq_int, cart3_firq_int;
    reg timer_int_n, hsync3_irq_stat_n, vsync3_irq_stat_n, key3_irq_stat_n, cart3_irq_stat_n;
    reg hsync3_firq_stat_n, vsync3_firq_stat_n, key3_firq_stat_n, cart3_firq_stat_n;

    assign reg_sel = (addr[15:4] == 12'hFF9) ||
                     (addr[15:4] == 12'hFFA) ||
                     (addr[15:4] == 12'hFFB) ||
                     (addr[15:5] == 11'h7FE) ||
                     (addr == 16'hFF90) || (addr == 16'hFF91) ||
                     (addr == 16'hFFD9);

    always @* begin
        reg_data_out = 8'hAA;
        if (addr[15:4] == 12'hFFA)
            reg_data_out = {2'b00, mmu[addr[3:0]]};
        else if (addr[15:4] == 12'hFFB)
            reg_data_out = {2'b00, palette[addr[3:0]]};
        else begin
            case (addr)
                16'hFF90: reg_data_out = {coco1, mmu_en, gime_irq_en, gime_firq_en, vec_pag_ram, 1'b0, rom_cfg};
                16'hFF91: reg_data_out = {2'b00, timer_ins, 4'b0000, mmu_tr};
                16'hFF92: reg_data_out = {2'b00, !timer_int_n, !hsync3_irq_stat_n, !vsync3_irq_stat_n, 1'b0, !key3_irq_stat_n, !cart3_irq_stat_n};
                16'hFF93: reg_data_out = {2'b00, !timer_int_n, !hsync3_firq_stat_n, !vsync3_firq_stat_n, 1'b0, !key3_firq_stat_n, !cart3_firq_stat_n};
                16'hFF94: reg_data_out = {4'h0, tmr_msb};
                16'hFF95: reg_data_out = tmr_lsb;
                16'hFF98: reg_data_out = {grmode_r, hres_r[3], 3'b000, lpr_r};
                16'hFF99: reg_data_out = {hlpr, lpf, hres_r[2:0], cres_r};
                16'hFF9A: reg_data_out = {2'b00, palette[16]};
                16'hFF9B: reg_data_out = {sam_ext[2], scrn_start_hsb[4], sam_ext[1:0], scrn_start_hsb[3:0]};
                16'hFF9C: reg_data_out = {4'h0, vert_fin_scrl};
                16'hFF9D: reg_data_out = scrn_start_msb;
                16'hFF9E: reg_data_out = scrn_start_lsb;
                16'hFF9F: reg_data_out = {hven_r, hor_offset_r};
                16'hFFD9: reg_data_out = {5'h00, 2'b10, rate_fast};
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------------------
    // GIME timer and interrupt latches
    // ------------------------------------------------------------------------
    reg [1:0] tmr_enable;
    wire tmr_reset_n = tmr_enable[1];
    reg [12:0] timer;
    reg timer_load;
    reg blink_r;
    assign gime_blink = blink_r;

    wire tmr_clk = !timer_ins ? hsync_n : clk_894k_en;
    reg tmr_clk_d;
    always @(posedge clk) begin
        if (!reset_n)
            tmr_clk_d <= 1'b0;
        else
            tmr_clk_d <= tmr_clk;
    end

    always @(posedge clk) begin
        if (!reset_n)
            tmr_enable <= 2'b00;
        else if (bus_commit)
            tmr_enable <= (write_cycle && addr == 16'hFF94) ? 2'b01 : {tmr_enable[0], tmr_enable[0]};
    end

    always @(posedge clk or negedge tmr_reset_n) begin
        if (!tmr_reset_n) begin
            timer_int_n <= 1'b1;
            blink_r <= 1'b0;
            timer <= 13'h1FFF;
            timer_load <= 1'b1;
        end else begin
            if (timer_load) begin
                timer <= {1'b0, tmr_msb, tmr_lsb};
                timer_load <= 1'b0;
            end
            if (!tmr_clk && tmr_clk_d) begin
                case (timer)
                    13'h0000: begin
                        if ({tmr_msb, tmr_lsb} == 12'h000) begin
                            timer_int_n <= 1'b0;
                            timer <= 13'h0000;
                            blink_r <= 1'b0;
                        end else begin
                            timer_int_n <= 1'b1;
                            timer <= {1'b0, tmr_msb, tmr_lsb};
                            blink_r <= !blink_r;
                        end
                    end
                    13'h0001: begin
                        timer_int_n <= 1'b0;
                        timer <= 13'h0000;
                    end
                    default: begin
                        if (timer[12])
                            timer <= {1'b0, tmr_msb, tmr_lsb};
                        else
                            timer <= timer - 1'b1;
                    end
                endcase
            end
        end
    end

    reg [2:0] rst_ff92_n_sft = 3'b111;
    reg [2:0] rst_ff93_n_sft = 3'b111;
    wire rst_ff92_n = rst_ff92_n_sft[2];
    wire rst_ff93_n = rst_ff93_n_sft[2];
    wire [7:0] ff93_val = {2'b00, !timer_int_n, !hsync3_firq_stat_n, !vsync3_firq_stat_n, 1'b0, !key3_firq_stat_n, !cart3_firq_stat_n};

    always @(posedge clk) begin
        if (!reset_n) begin
            rst_ff92_n_sft <= 3'b111;
            rst_ff93_n_sft <= 3'b111;
        end else begin
            rst_ff92_n_sft <= {rst_ff92_n_sft[1:0], ~(read_cycle && addr == 16'hFF92)};
            rst_ff93_n_sft <= {rst_ff93_n_sft[1:0], ~(read_cycle && addr == 16'hFF93 && ff93_val != 8'h00)};
        end
    end

    wire hsync_gime_n = hsync_n ^ hsync1_pol;
    wire vsync_gime_n = vsync_n ^ vsync1_pol;

    reg hsync3_irq_n, vsync3_irq_n, key3_irq_n, cart3_irq_n, timer3_irq_n;
    reg hsync3_firq_n, vsync3_firq_n, key3_firq_n, cart3_firq_n, timer3_firq_n;
    reg hsync_d, vsync_d, cart_d, key_d, timer_d;
    reg [1:0] hsync3_irq_buf = 2'b11, vsync3_irq_buf = 2'b11, key3_irq_buf = 2'b11, cart3_irq_buf = 2'b11, timer3_irq_buf = 2'b11;
    reg [1:0] hsync3_firq_buf = 2'b11, vsync3_firq_buf = 2'b11, key3_firq_buf = 2'b11, cart3_firq_buf = 2'b11, timer3_firq_buf = 2'b11;

    always @(posedge clk) begin
        if (!reset_n) begin
            hsync_d <= 1'b1; vsync_d <= 1'b1; cart_d <= 1'b1; key_d <= 1'b1; timer_d <= 1'b1;
            hsync3_irq_buf <= 2'b11; vsync3_irq_buf <= 2'b11; key3_irq_buf <= 2'b11; cart3_irq_buf <= 2'b11; timer3_irq_buf <= 2'b11;
            hsync3_firq_buf <= 2'b11; vsync3_firq_buf <= 2'b11; key3_firq_buf <= 2'b11; cart3_firq_buf <= 2'b11; timer3_firq_buf <= 2'b11;
            hsync3_irq_n <= 1'b1; vsync3_irq_n <= 1'b1; key3_irq_n <= 1'b1; cart3_irq_n <= 1'b1; timer3_irq_n <= 1'b1;
            hsync3_firq_n <= 1'b1; vsync3_firq_n <= 1'b1; key3_firq_n <= 1'b1; cart3_firq_n <= 1'b1; timer3_firq_n <= 1'b1;
        end else begin
            hsync_d <= hsync_gime_n;
            vsync_d <= vsync_gime_n;
            cart_d <= cart_int_n;
            key_d <= key_int_n;
            timer_d <= timer_int_n;
            if (bus_commit) begin
                hsync3_irq_buf <= {hsync3_irq_buf[0], hsync3_irq_stat_n};
                vsync3_irq_buf <= {vsync3_irq_buf[0], vsync3_irq_stat_n};
                key3_irq_buf <= {key3_irq_buf[0], key3_irq_stat_n};
                cart3_irq_buf <= {cart3_irq_buf[0], cart3_irq_stat_n};
                timer3_irq_buf <= {timer3_irq_buf[0], timer_int_n};
                hsync3_irq_n <= hsync3_irq_buf[1] | !hsync3_irq_int;
                vsync3_irq_n <= vsync3_irq_buf[1] | !vsync3_irq_int;
                key3_irq_n <= key3_irq_buf[1] | !key3_irq_int;
                cart3_irq_n <= cart3_irq_buf[1] | !cart3_irq_int;
                timer3_irq_n <= timer3_irq_buf[1] | !timer3_irq_int;

                hsync3_firq_buf <= {hsync3_firq_buf[0], hsync3_firq_stat_n};
                vsync3_firq_buf <= {vsync3_firq_buf[0], vsync3_firq_stat_n};
                key3_firq_buf <= {key3_firq_buf[0], key3_firq_stat_n};
                cart3_firq_buf <= {cart3_firq_buf[0], cart3_firq_stat_n};
                timer3_firq_buf <= {timer3_firq_buf[0], timer_int_n};
                hsync3_firq_n <= hsync3_firq_buf[1] | !hsync3_firq_int;
                vsync3_firq_n <= vsync3_firq_buf[1] | !vsync3_firq_int;
                key3_firq_n <= key3_firq_buf[1] | !key3_firq_int;
                cart3_firq_n <= cart3_firq_buf[1] | !cart3_firq_int;
                timer3_firq_n <= timer3_firq_buf[1] | !timer3_firq_int;
            end
        end
    end

    always @(posedge clk or negedge rst_ff92_n) begin
        if (!rst_ff92_n) begin
            hsync3_irq_stat_n <= 1'b1; vsync3_irq_stat_n <= 1'b1; key3_irq_stat_n <= 1'b1;
            cart3_irq_stat_n <= 1'b1;
        end else begin
            if (!hsync_gime_n && hsync_d) hsync3_irq_stat_n <= 1'b0;
            if (!vsync_gime_n && vsync_d) vsync3_irq_stat_n <= 1'b0;
            if (!key_int_n && key_d) key3_irq_stat_n <= 1'b0;
            if (!cart_int_n && cart_d) cart3_irq_stat_n <= 1'b0;

        end
    end

    always @(posedge clk or negedge rst_ff93_n) begin
        if (!rst_ff93_n) begin
            hsync3_firq_stat_n <= 1'b1; vsync3_firq_stat_n <= 1'b1; key3_firq_stat_n <= 1'b1;
            cart3_firq_stat_n <= 1'b1;
        end else begin
            if (!hsync_gime_n && hsync_d) hsync3_firq_stat_n <= 1'b0;
            if (!vsync_gime_n && vsync_d) vsync3_firq_stat_n <= 1'b0;
            if (!key_int_n && key_d) key3_firq_stat_n <= 1'b0;
            if (!cart_int_n && cart_d) cart3_firq_stat_n <= 1'b0;

        end
    end

    assign cpu_irq_n = pia_irq_n & (!gime_irq_en |
                       (timer3_irq_n & hsync3_irq_n & vsync3_irq_n & key3_irq_n & cart3_irq_n));
    assign cpu_firq_n = pia_firq_n & (!gime_firq_en |
                       (timer3_firq_n & hsync3_firq_n & vsync3_firq_n & key3_firq_n & cart3_firq_n));

    // ------------------------------------------------------------------------
    // Register writes
    // ------------------------------------------------------------------------
    integer i;
    always @(posedge clk) begin
        if (!reset_n) begin
            rom_cfg <= 2'b00;
            ram_map <= 1'b0;
            vec_pag_ram <= 1'b0;
            gime_firq_en <= 1'b0;
            gime_irq_en <= 1'b0;
            mmu_en <= 1'b0;
            coco1 <= 1'b0;
            timer_ins <= 1'b0;
            mmu_tr <= 1'b0;
            sam_ext <= 6'b000000;
            v_mode <= 3'b000;
            f_offset <= 7'b0000000;
            tmr_msb <= 4'h0;
            tmr_lsb <= 8'h00;
            timer3_irq_int <= 0; hsync3_irq_int <= 0; vsync3_irq_int <= 0; key3_irq_int <= 0; cart3_irq_int <= 0;
            timer3_firq_int <= 0; hsync3_firq_int <= 0; vsync3_firq_int <= 0; key3_firq_int <= 0; cart3_firq_int <= 0;
            grmode_r <= 1'b0;
            hlpr <= 1'b0;
            lpf <= 2'b00;
            hres_r <= 4'b0000;
            cres_r <= 2'b00;
            lpr_r <= 3'b000;
            vert_fin_scrl <= 4'h0;
            scrn_start_hsb <= 6'b000000;
            scrn_start_msb <= 8'h00;
            scrn_start_lsb <= 8'h00;
            hven_r <= 1'b0;
            hor_offset_r <= 7'h00;
            rate_fast <= 1'b0;
            for (i = 0; i < 16; i = i + 1) begin
                mmu[i] <= 6'h00;
                palette[i] <= 6'h00;
            end
            palette[16] <= 6'h00;
        end else if (write_cycle) begin
            if (addr[15:4] == 12'hFFA)
                mmu[addr[3:0]] <= data_in[5:0];
            else if (addr[15:4] == 12'hFFB)
                palette[addr[3:0]] <= data_in[5:0];
            else if (addr[15:5] == 11'h7FE) begin // $FFC0-$FFDF
                if (addr <= 16'hFFC5)
                    v_mode[addr[2:1]] <= addr[0];
                else if (addr <= 16'hFFD3)
                    f_offset[addr[4:1] - 4'd3] <= addr[0];
                else begin
                    case (addr)
                        16'hFFD8: rate_fast <= 1'b0;
                        16'hFFD9: rate_fast <= 1'b1;
                        16'hFFDE: ram_map <= 1'b0;
                        16'hFFDF: ram_map <= 1'b1;
                        default: ;
                    endcase
                end
            end else begin
                case (addr)
                    16'hFF90: begin
                        rom_cfg <= data_in[1:0];
                        vec_pag_ram <= data_in[3];
                        gime_firq_en <= data_in[4];
                        gime_irq_en <= data_in[5];
                        mmu_en <= data_in[6];
                        coco1 <= data_in[7];
                    end
                    16'hFF91: begin
                        timer_ins <= data_in[5];
                        mmu_tr <= data_in[0];
                    end
                    16'hFF92: begin
                        timer3_irq_int <= data_in[5];
                        hsync3_irq_int <= data_in[4];
                        vsync3_irq_int <= data_in[3];
                        key3_irq_int <= data_in[1];
                        cart3_irq_int <= data_in[0];
                    end
                    16'hFF93: begin
                        timer3_firq_int <= data_in[5];
                        hsync3_firq_int <= data_in[4];
                        vsync3_firq_int <= data_in[3];
                        key3_firq_int <= data_in[1];
                        cart3_firq_int <= data_in[0];
                    end
                    16'hFF94: tmr_msb <= data_in[3:0];
                    16'hFF95: tmr_lsb <= data_in;
                    16'hFF98: begin
                        grmode_r <= data_in[7];
                        hres_r[3] <= data_in[6];
                        lpr_r <= data_in[2:0];
                    end
                    16'hFF99: begin
                        hlpr <= data_in[7];
                        lpf <= data_in[6:5];
                        hres_r[2:0] <= data_in[4:2];
                        cres_r <= data_in[1:0];
                    end
                    16'hFF9A: palette[16] <= data_in[5:0];
                    16'hFF9B: begin
                        scrn_start_hsb <= {1'b0, data_in[6], data_in[3:0]};
                        sam_ext <= {1'b0, data_in[7], data_in[5:4]};
                    end
                    16'hFF9C: vert_fin_scrl <= data_in[3:0];
                    16'hFF9D: scrn_start_msb <= data_in;
                    16'hFF9E: scrn_start_lsb <= data_in;
                    16'hFF9F: begin
                        hven_r <= data_in[7];
                        hor_offset_r <= data_in[6:0];
                    end
                    default: ;
                endcase
            end
        end
    end
endmodule
