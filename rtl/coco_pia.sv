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

// CoCo PIA0 ($FF00-$FF03 / mirrors $FF04-$FF1F) and PIA1 ($FF20-$FF23 / mirrors $FF24-$FF2F).
// Register map, edge latches and interrupt behavior follow CoCo3_MiSTer coco3fpga.sv.
module coco_pia (
    input  wire        clk,
    input  wire        reset_n,
    input  wire        bus_commit,
    input  wire [15:0] addr,
    input  wire        rw,
    input  wire [7:0]  data_in,
    output reg  [7:0]  data_out,
    output wire        pia_sel,
    input  wire [72:0] keys,
    input  wire        shift,
    input  wire        shift_override,
    input  wire        joy_cmp,
    input  wire        hsync_n,
    input  wire        vsync_n,
    input  wire        cart_int_n,
    input  wire        cas_data,
    output wire        irq_n,
    output wire        firq_n,
    output reg         cas_motor,
    output wire [7:0]  vdg_pins,
    output reg         sound_en,
    output reg  [5:0]  dac,
    output reg         snd_bit,
    output reg         rs232_out,
    output wire        hsync_pol,
    output wire        vsync_pol
);
    reg [7:0] key_column;
    reg [1:0] sel;
    reg ddr1, ddr2, ddr3, ddr4;
    reg [7:0] dd_reg1, dd_reg2, dd_reg3, dd_reg4;
    reg [3:0] vdg_control;
    reg css;
    reg hsync1_irq_int, hsync1_pol;
    reg vsync1_irq_int, vsync1_pol;
    reg cart1_firq_int, cart1_pol;

    wire pia0_addr = (addr[15:5] == 11'h7F8);
    wire pia1_addr = (addr[15:5] == 11'h7F9);
    assign pia_sel = pia0_addr || pia1_addr;

    wire write_cycle = bus_commit && !rw;
    wire read_cycle  = bus_commit && rw;

    wire [7:0] keyboard_in;
    wire [7:0] data_reg1 = !ddr1 ? dd_reg1 : keyboard_in;
    wire [7:0] data_reg2 = !ddr2 ? dd_reg2 : key_column;
    wire [7:0] data_reg3 = !ddr3 ? dd_reg3 : {dac, rs232_out, cas_data};
    wire       bit3      = !dd_reg4[3] ? 1'b0 : css;
    wire [7:0] data_reg4 = !ddr4 ? dd_reg4 : {vdg_control, bit3, key_column[6], snd_bit, rs232_out};

    assign vdg_pins = {vdg_control, bit3, 3'b000};
    assign hsync_pol = hsync1_pol;
    assign vsync_pol = vsync1_pol;

    reg [1:0] hsync1_irq_buf = 2'b11;
    reg [1:0] vsync1_irq_buf = 2'b11;
    reg [1:0] cart1_firq_buf = 2'b11;

    always @* begin
        data_out = 8'hFF;
        if (pia0_addr) begin
            case (addr[1:0])
                2'd0: data_out = data_reg1;
                2'd1: data_out = {!hsync1_irq_buf[1], 3'b011, sel[0], ddr1, hsync1_pol, hsync1_irq_int};
                2'd2: data_out = data_reg2;
                2'd3: data_out = {!vsync1_irq_buf[1], 3'b011, sel[1], ddr2, vsync1_pol, vsync1_irq_int};
            endcase
        end else if (pia1_addr) begin
            case (addr[1:0])
                2'd0: data_out = data_reg3;
                2'd1: data_out = {4'b0011, cas_motor, ddr3, 2'b00};
                2'd2: data_out = data_reg4;
                2'd3: data_out = {!cart1_firq_buf[1], 3'b011, sound_en, ddr4, cart1_pol, cart1_firq_int};
            endcase
        end
    end

    // Keyboard matrix: PIA0 Port B drives columns (active low), Port A reads rows (active low).
    wire [7:0] kc = key_column;
    assign keyboard_in[0] = ~((~kc[0] & keys[0])  | (~kc[1] & keys[1])  | (~kc[2] & keys[2])  | (~kc[3] & keys[3]) |
                              (~kc[4] & keys[4])  | (~kc[5] & keys[5])  | (~kc[6] & keys[6])  | (~kc[7] & keys[7]));
    assign keyboard_in[1] = ~((~kc[0] & keys[8])  | (~kc[1] & keys[9])  | (~kc[2] & keys[10]) | (~kc[3] & keys[11]) |
                              (~kc[4] & keys[12]) | (~kc[5] & keys[13]) | (~kc[6] & keys[14]) | (~kc[7] & keys[15]));
    assign keyboard_in[2] = ~((~kc[0] & keys[16]) | (~kc[1] & keys[17]) | (~kc[2] & keys[18]) | (~kc[3] & keys[19]) |
                              (~kc[4] & keys[20]) | (~kc[5] & keys[21]) | (~kc[6] & keys[22]) | (~kc[7] & keys[23]));
    assign keyboard_in[3] = ~((~kc[0] & keys[24]) | (~kc[1] & keys[25]) | (~kc[2] & keys[26]) | (~kc[3] & keys[27]) |
                              (~kc[4] & keys[28]) | (~kc[5] & keys[29]) | (~kc[6] & keys[30]) | (~kc[7] & keys[31]));
    assign keyboard_in[4] = ~((~kc[0] & keys[32]) | (~kc[1] & keys[33]) | (~kc[2] & keys[34]) | (~kc[3] & keys[35]) |
                              (~kc[4] & keys[36]) | (~kc[5] & keys[37]) | (~kc[6] & keys[38]) | (~kc[7] & keys[39]));
    assign keyboard_in[5] = ~((~kc[0] & keys[40]) | (~kc[1] & keys[41]) | (~kc[2] & keys[42]) | (~kc[3] & keys[43]) |
                              (~kc[4] & keys[44]) | (~kc[5] & keys[45]) | (~kc[6] & keys[46]) | (~kc[7] & keys[47]));
    assign keyboard_in[6] = ~((~kc[0] & keys[48]) | (~kc[1] & keys[49]) | (~kc[2] & keys[50]) | (~kc[3] & keys[51]) |
                              (~kc[4] & keys[52]) | (~kc[5] & keys[53]) | (~kc[6] & keys[54]) |
                              (~kc[7] & keys[55] & ~shift_override) | (~kc[7] & shift));
    assign keyboard_in[7] = joy_cmp;

    // Interrupt edge detection and read-clear pipelines (3-clock delayed clear as in CoCo3_MiSTer).
    reg [2:0] rst_ff00_n_sft = 3'b111;
    reg [2:0] rst_ff02_n_sft = 3'b111;
    reg [2:0] rst_ff22_n_sft = 3'b111;
    wire rst_ff00_n = rst_ff00_n_sft[2];
    wire rst_ff02_n = rst_ff02_n_sft[2];
    wire rst_ff22_n = rst_ff22_n_sft[2];

    wire pia0_read_commit = read_cycle && pia0_addr;
    wire pia1_access_commit = bus_commit && pia1_addr;

    always @(posedge clk) begin
        if (!reset_n) begin
            rst_ff00_n_sft <= 3'b111;
            rst_ff02_n_sft <= 3'b111;
            rst_ff22_n_sft <= 3'b111;
        end else begin
            rst_ff00_n_sft <= {rst_ff00_n_sft[1:0], ~(pia0_read_commit && addr[1:0] == 2'd0)};
            rst_ff02_n_sft <= {rst_ff02_n_sft[1:0], ~(pia0_read_commit && addr[1:0] == 2'd2)};
            rst_ff22_n_sft <= {rst_ff22_n_sft[1:0], ~pia1_access_commit};
        end
    end

    reg       hsync1_irq_n = 1'b1;
    reg       hsync1_irq_stat_n = 1'b1;
    reg       hsync1_clk_n_d = 1'b1;
    wire      hsync1_clk_n = hsync_n ^ hsync1_pol;

    reg       vsync1_irq_n = 1'b1;
    reg       vsync1_irq_stat_n = 1'b1;
    reg       vsync1_clk_n_d = 1'b1;
    wire      vsync1_clk_n = vsync_n ^ vsync1_pol;

    reg [1:0] cart_pol_buf = 2'b00;
    reg       cart1_firq_n = 1'b1;
    reg       cart1_firq_stat_n = 1'b1;
    reg       cart1_clk_n_d = 1'b1;
    wire      cart1_clk_n = cart_int_n ^ cart1_pol;
    wire      cart1_buf_reset_n = reset_n & ~(cart_pol_buf[0] ^ cart1_pol) & ~(cart_pol_buf[1] ^ cart_pol_buf[0]);
    wire      cart1_firq_reset_n = cart1_buf_reset_n & rst_ff22_n;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            hsync1_irq_buf <= 2'b11;
            hsync1_irq_n <= 1'b1;
            hsync1_clk_n_d <= 1'b1;
        end else begin
            hsync1_clk_n_d <= hsync1_clk_n;
            if (bus_commit) begin
                hsync1_irq_buf <= {hsync1_irq_buf[0], hsync1_irq_stat_n};
                hsync1_irq_n <= hsync1_irq_buf[1] | ~hsync1_irq_int;
            end
        end
    end

    always @(posedge clk or negedge rst_ff00_n) begin
        if (!rst_ff00_n)
            hsync1_irq_stat_n <= 1'b1;
        else if (hsync1_clk_n_d && !hsync1_clk_n)
            hsync1_irq_stat_n <= 1'b0;
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            vsync1_irq_buf <= 2'b11;
            vsync1_irq_n <= 1'b1;
            vsync1_clk_n_d <= 1'b1;
        end else begin
            vsync1_clk_n_d <= vsync1_clk_n;
            if (bus_commit) begin
                vsync1_irq_buf <= {vsync1_irq_buf[0], vsync1_irq_stat_n};
                vsync1_irq_n <= vsync1_irq_buf[1] | ~vsync1_irq_int;
            end
        end
    end

    always @(posedge clk or negedge rst_ff02_n) begin
        if (!rst_ff02_n)
            vsync1_irq_stat_n <= 1'b1;
        else if (vsync1_clk_n_d && !vsync1_clk_n)
            vsync1_irq_stat_n <= 1'b0;
    end

    always @(posedge clk) begin
        if (!reset_n)
            cart_pol_buf <= 2'b00;
        else if (bus_commit)
            cart_pol_buf <= {cart_pol_buf[0], cart1_pol};
    end

    // Track the pin through polarity-reset intervals. Resetting this history to
    // one would manufacture a falling edge when an inactive pin is inverted.
    always @(posedge clk)
        cart1_clk_n_d <= cart1_clk_n;

    always @(posedge clk or negedge cart1_buf_reset_n) begin
        if (!cart1_buf_reset_n) begin
            cart1_firq_buf <= 2'b11;
            cart1_firq_n <= 1'b1;
        end else begin
            if (bus_commit) begin
                cart1_firq_buf <= {cart1_firq_buf[0], cart1_firq_stat_n};
                cart1_firq_n <= cart1_firq_buf[1] | ~cart1_firq_int;
            end
        end
    end

    always @(posedge clk or negedge cart1_firq_reset_n) begin
        if (!cart1_firq_reset_n)
            cart1_firq_stat_n <= 1'b1;
        else if (cart1_clk_n_d && !cart1_clk_n)
            cart1_firq_stat_n <= 1'b0;
    end

    assign irq_n  = hsync1_irq_n & vsync1_irq_n;
    assign firq_n = cart1_firq_n;

    always @(posedge clk) begin
        if (!reset_n) begin
            dd_reg1 <= 8'h00;
            hsync1_irq_int <= 1'b0;
            hsync1_pol <= 1'b0;
            ddr1 <= 1'b0;
            sel <= 2'b00;
            dd_reg2 <= 8'h00;
            key_column <= 8'h00;
            vsync1_irq_int <= 1'b0;
            vsync1_pol <= 1'b0;
            ddr2 <= 1'b0;
            dd_reg3 <= 8'h00;
            rs232_out <= 1'b0;
            dac <= 6'b000000;
            ddr3 <= 1'b0;
            cas_motor <= 1'b0;
            dd_reg4 <= 8'h00;
            vdg_control <= 4'b0000;
            css <= 1'b0;
            snd_bit <= 1'b0;
            cart1_firq_int <= 1'b0;
            cart1_pol <= 1'b0;
            ddr4 <= 1'b0;
            sound_en <= 1'b0;
        end else if (write_cycle) begin
            if (pia0_addr) begin
                case (addr[1:0])
                    2'd0: if (!ddr1) dd_reg1 <= data_in;
                    2'd1: begin
                        hsync1_irq_int <= data_in[0];
                        hsync1_pol <= data_in[1];
                        ddr1 <= data_in[2];
                        sel[0] <= data_in[3];
                    end
                    2'd2: if (!ddr2) dd_reg2 <= data_in; else key_column <= data_in;
                    2'd3: begin
                        vsync1_irq_int <= data_in[0];
                        vsync1_pol <= data_in[1];
                        ddr2 <= data_in[2];
                        sel[1] <= data_in[3];
                    end
                endcase
            end else if (pia1_addr) begin
                case (addr[1:0])
                    2'd0: if (!ddr3) dd_reg3 <= data_in; else begin
                        rs232_out <= data_in[1];
                        dac <= data_in[7:2];
                    end
                    2'd1: begin
                        ddr3 <= data_in[2];
                        cas_motor <= data_in[3];
                    end
                    2'd2: if (!ddr4) dd_reg4 <= data_in; else begin
                        vdg_control <= data_in[7:4];
                        css <= data_in[3];
                        snd_bit <= data_in[1];
                    end
                    2'd3: begin
                        cart1_firq_int <= data_in[0];
                        cart1_pol <= data_in[1];
                        ddr4 <= data_in[2];
                        sound_en <= data_in[3];
                    end
                endcase
            end
        end
    end
endmodule
