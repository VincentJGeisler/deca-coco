////////////////////////////////////////////////////////////////////////////////
// DECA CoCo floppy disk controller ($FF40 control + $FF48-$FF4B WD1793)
//
// Interface adapted from CoCo3_MiSTer rtl/fdc.sv:
//   Copyright (c) 2008 Gary Becker
//   Copyright (c) 2021 Stan Hodge
//   Redistribution and use in source and synthesized forms, with or without
//   modification, are permitted provided that the following conditions are met:
//   - Redistributions of source code must retain the above copyright notice,
//     this list of conditions and the following disclaimer.
//   - Redistributions in synthesized form must reproduce the above copyright
//     notice, this list of conditions and the following disclaimer in the
//     documentation and/or other materials provided with the distribution.
//   - Neither the name of the author nor the names of other contributors may
//     be used to endorse or promote products derived from this software without
//     specific prior written permission.
//   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
//   AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
//   IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
//   ARE DISCLAIMED. IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE FOR
//   ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
//   DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
//   SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
//   CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
//   LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
//   OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH
//   DAMAGE.
//
// Single-drive synchronous wrapper for DECA:
// - All logic runs on posedge clk; rd/wr requests cross into the FDC ce domain.
// - Preserves the MiSTer img_mounted / img_readonly / img_size and sd_* block
//   interface so the controller can also be driven by an SD-card backend.
// - Eject (img_mounted with img_size == 0) clears ready and forces write-protect.
////////////////////////////////////////////////////////////////////////////////

module coco_fdc #(
    parameter integer CLOCK_HZ = 50_000_000,
    parameter integer FDC_DIV = 6
) (
    input  wire        clk,
    input  wire        reset_n,

    // CPU register interface ($FF40-$FF4F; $FF40 and $FF48-$FF4B decoded)
    input  wire        cs,
    input  wire [3:0]  addr,
    input  wire        rd,
    input  wire        wr,
    input  wire [7:0]  din,
    output wire [7:0]  dout,
    output wire        dout_valid,
    output wire        halt,       // active-high HALT request; wire ~halt to CPU /HALT
    output wire        nmi,        // active-high NMI; wire ~nmi to CPU /NMI

    // MiSTer-compatible image mount interface
    input  wire        img_mounted,
    input  wire        img_readonly,
    input  wire [63:0] img_size,

    // MiSTer SD block interface
    output wire [31:0] sd_lba,
    output wire [5:0]  sd_blk_cnt,
    output wire        sd_rd,
    output wire        sd_wr,
    input  wire        sd_ack,
    input  wire [1:0]  sd_error,
    input  wire [8:0]  sd_buff_addr,
    input  wire [7:0]  sd_buff_dout,
    output wire [7:0]  sd_buff_din,
    input  wire        sd_buff_wr,

    // Status
    output wire        drive_ready,
    output wire        drive_wp,
    output wire        motor_on,
    output wire        intrq,
    output wire        drq
);

    localparam [3:0] DIV_LAST = 4'(FDC_DIV - 1);
    reg [3:0] div;
    wire ce = (div == DIV_LAST);

    always @(posedge clk) begin
        if (!reset_n)
            div <= 4'd0;
        else if (ce)
            div <= 4'd0;
        else
            div <= div + 1'b1;
    end

    // $FF40 control register
    reg [2:0] drive_sel;
    reg       side_sel;
    reg       motor;
    reg       wrt_prec;
    reg       density;
    reg       halt_en;

    wire intrq_int;
    wire drq_int;
    wire busy_int;

    // CPU request capture into the ce domain
    reg       rd_d, wr_d;
    reg [3:0] active_addr;
    reg       rd_pending, wr_pending;
    reg       rd_busy, wr_busy;
    reg       rde, wre;
    reg [1:0] addr_l;
    reg [7:0] data_l;

    wire rd_edge = rd && (!rd_d || (addr != active_addr));
    wire wr_edge = wr && !wr_d;

    always @(posedge clk) begin
        if (!reset_n) begin
            rd_d <= 1'b0;
            wr_d <= 1'b0;
            active_addr <= 4'd0;
            rd_pending <= 1'b0;
            wr_pending <= 1'b0;
            rd_busy <= 1'b0;
            wr_busy <= 1'b0;
            rde <= 1'b0;
            wre <= 1'b0;
            addr_l <= 2'd0;
            data_l <= 8'd0;
            drive_sel <= 3'd0;
            side_sel <= 1'b0;
            motor <= 1'b0;
            wrt_prec <= 1'b0;
            density <= 1'b0;
            halt_en <= 1'b0;
        end else begin
            rd_d <= rd;
            wr_d <= wr;

            if (wr_edge && cs) begin
                if (addr == 4'h0) begin
                    drive_sel <= din[2:0];
                    motor <= din[3];
                    wrt_prec <= din[4];
                    density <= din[5];
                    side_sel <= din[6];
                    halt_en <= din[7];
                end else if (addr[3] && !wr_pending && !wr_busy) begin
                    addr_l <= addr[1:0];
                    data_l <= din;
                    wr_pending <= 1'b1;
                end
            end

            if (rd_edge && cs && addr[3] && !rd_pending && !rd_busy) begin
                addr_l <= addr[1:0];
                active_addr <= addr;
                rd_pending <= 1'b1;
            end

            if (ce) begin
                if (rd_busy) begin
                    rd_busy <= 1'b0;
                    rde <= 1'b0;
                    rd_pending <= 1'b0;
                end else if (rd_pending) begin
                    rd_busy <= 1'b1;
                    rde <= 1'b1;
                end

                if (wr_busy) begin
                    wr_busy <= 1'b0;
                    wre <= 1'b0;
                    wr_pending <= 1'b0;
                end else if (wr_pending) begin
                    wr_busy <= 1'b1;
                    wre <= 1'b1;
                end
            end

            if (intrq_int)
                halt_en <= 1'b0;
        end
    end

    // Single drive (drive 0) selected by bit 0 or 000; bits 1/2 select absent drives.
    wire drive0_selected = !drive_sel[1] && !drive_sel[2];

    reg        mounted_ready;
    reg        mounted_wp;
    reg [19:0] mounted_size;

    always @(posedge clk) begin
        if (!reset_n) begin
            mounted_ready <= 1'b0;
            mounted_wp <= 1'b1;
            mounted_size <= 20'd0;
        end else if (img_mounted) begin
            mounted_ready <= (img_size != 64'd0);
            mounted_wp <= img_readonly || (img_size == 64'd0);
            mounted_size <= img_size[19:0];
        end
    end

    assign drive_ready = mounted_ready && drive0_selected;
    assign drive_wp = mounted_wp;
    assign motor_on = motor;

    wire [7:0] ff40_read = {halt_en, side_sel, density, wrt_prec, motor, drive_sel};
    wire [7:0] wd_dout;
    wire ff40_rd = cs && !addr[3];
    wire wd_rd = cs && addr[3];

    assign dout = ff40_rd ? ff40_read : (wd_rd ? wd_dout : 8'h00);
    assign dout_valid = cs && rd;
    assign halt = halt_en && !drq_int;
    assign nmi = density && intrq_int;
    assign intrq = intrq_int;
    assign drq = drq_int;

    assign sd_blk_cnt = 6'd0;

    coco_wd1793 #(
        .RWMODE(1),
        .EDSK(0),
        .RESET_TRACK(1)
    ) u_wd1793 (
        .clk_sys(clk),
        .ce(ce),
        .reset(!reset_n),
        .io_en(1'b1),
        .rd(rde),
        .wr(wre),
        .addr(addr_l),
        .din(data_l),
        .dout(wd_dout),
        .drq(drq_int),
        .intrq(intrq_int),
        .busy(busy_int),

        .wp(mounted_wp),
        .size_code(3'd5),
        .layout(1'b1),
        .side(1'b0),
        .ready(drive_ready),

        .img_mounted(1'b0),
        .img_mounted_overide(1'b1),
        .img_size({44'd0, mounted_size}),
        .prepare(),
        .sd_lba(sd_lba),
        .sd_rd(sd_rd),
        .sd_wr(sd_wr),
        .sd_ack(sd_ack),
        .sd_error(sd_error),
        .sd_buff_addr(sd_buff_addr),
        .sd_buff_dout(sd_buff_dout),
        .sd_buff_din(sd_buff_din),
        .sd_buff_wr(sd_buff_wr),

        .input_active(1'b0),
        .input_addr(20'd0),
        .input_data(8'h00),
        .input_wr(1'b0),
        .buff_addr(),
        .buff_read(),
        .buff_din(8'h00)
    );

endmodule
