// ====================================================================
//
//  WD1793, WD1772, WD1773 replica (with write capability)
//
//  Copyright (C) 2007,2008 Viacheslav Slavinsky
//  Copyright (C) 2016 Sorgelig
//  Copyright (C) 2021,2023 Stan Hodge
//
//  Modifications for track size of 18 x 256 by Stan Hodge (SRH) 9/6/21
//  Modifications not to reset the track and sector registers by SRH 12/18/21
//
//  DECA adaptations:
//  - Renamed to coco_wd1793; raw 18x256 CoCo DSK profile by default (EDSK=0).
//  - Added sd_error reporting from host block transport (CRC / out-of-range).
//  - Bounds-check raw sector offsets against img_size and abort cleanly on eject.
//  - Optional RESET_TRACK parameter to reset head position on hard reset.
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 2 of the License, or (at your option)
//  any later version.
//
//  This program is distributed in the hope that it will be useful, but WITHOUT
//  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
//  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
//  more details.
//
//  You should have received a copy of the GNU General Public License along
//  with this program; if not, write to the Free Software Foundation, Inc.,
//  51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
//
//============================================================================

module coco_wd1793 #(
    parameter RWMODE = 1,
    parameter EDSK = 0,
    parameter RESET_TRACK = 1
) (
    input        clk_sys,     // sys clock
    input        ce,          // ce at FDC clock rate (~8.33 MHz)
    input        reset,       // synchronous reset (active high)
    input        io_en,
    input        rd,          // i/o read (sampled on ce)
    input        wr,          // i/o write (sampled on ce)
    input  [1:0] addr,        // i/o port addr
    input  [7:0] din,         // i/o data in
    output [7:0] dout,        // i/o data out
    output       drq,         // DMA request
    output       intrq,
    output       busy,

    input        wp,          // write protect

    input  [2:0] size_code,
    input        layout,      // 0 = Track-Side-Sector, 1 = Side-Track-Sector
    input        side,
    input        ready,

    // MiSTer SD block interface (RWMODE == 1)
    input        img_mounted,
    input        img_mounted_overide,
    input [63:0] img_size,
    output       prepare,
    output[31:0] sd_lba,
    output reg   sd_rd,
    output reg   sd_wr,
    input        sd_ack,
    input  [1:0] sd_error,    // 0=ok, 1=CRC/transport error, 2=out-of-range
    input  [8:0] sd_buff_addr,
    input  [7:0] sd_buff_dout,
    output [7:0] sd_buff_din,
    input        sd_buff_wr,

    // RAM access (RWMODE == 0)
    input        input_active,
    input [19:0] input_addr,
    input  [7:0] input_data,
    input        input_wr,
    output[19:0] buff_addr,
    output       buff_read,
    input  [7:0] buff_din
);

// Possible track configs:
// 0: 26 x 128 = 3.3KB
// 1: 16 x 256 = 4.0KB
// 2:  9 x 512 = 4.5KB
// 3:  5 x 1024 = 5.0KB
// 4: 10 x 512 = 5.0KB
// 5: 18 x 256 = 4.5KB (CoCo standard, SRH)

localparam A_COMMAND = 0;
localparam A_STATUS  = 0;
localparam A_TRACK   = 1;
localparam A_SECTOR  = 2;
localparam A_DATA    = 3;

typedef enum logic [4:0] {
    STATE_IDLE,
    STATE_SEARCH,
    STATE_SEARCH_1,
    STATE_WAIT_READ,
    STATE_WAIT_READ_1,
    STATE_WAIT_READ_2,
    STATE_READ,
    STATE_READ_1,
    STATE_READ_2,
    STATE_READ_3,
    STATE_WAIT_WRITE,
    STATE_WAIT_WRITE_1,
    STATE_WAIT_WRITE_2,
    STATE_WRITE,
    STATE_WRITE_1,
    STATE_WRITE_2,
    STATE_ABORT,
    STATE_WAIT,
    STATE_WAIT_2,
    STATE_ENDCOMMAND
} io_state_t;

reg   [7:0] sectors_per_track, edsk_spt = 0;
reg  [10:0] byte_addr;
reg  [19:0] buff_a;
reg   [1:0] wd_size_code;
reg   [1:0] blk_size;
reg   [1:0] blk_max;

reg         scan_active = 0;
reg  [19:0] scan_addr = 0;
reg         scan_wr = 0;

reg   [1:0] edsk_sizecode = 0;
reg         edsk_side = 0;
reg   [6:0] edsk_track = 0;
reg   [7:0] edsk_sector = 0;
reg  [19:0] edsk_offset = 0;
reg   [7:0] edsk_trackf = 0, edsk_sidef = 0;
reg  [10:0] edsk_addr = 0, edsk_start = 0;
reg  [10:0] edsk_size = 0;
reg   [7:0] spt_size = 0;
reg   [7:0] spt_addr = 0;

wire  [7:0] buff_dout;
reg   [1:0] sd_block = 0;
reg         format;
reg         buff_wr;

reg         var_size = 0;
reg  [19:0] disk_size = 0;
reg         layout_r = 1;

reg         s_crcerr;
reg         s_headloaded, s_seekerr, s_index;
reg         s_lostdata, s_wrfault;
reg         cmd_mode;
reg         s_wpe;

reg  [1:0]  s_drq_busy;
reg         s_intrq;

reg   [7:0] wdreg_track;
reg   [7:0] wdreg_sector;
reg   [7:0] wdreg_data;

reg   [7:0] read_addr[6];
reg   [7:0] q;
reg         buff_rd;
reg         step_direction;

reg   [7:0] disk_track;
reg  [10:0] data_length;
io_state_t  state = STATE_IDLE;

reg         watchdog_set;
reg  [15:0] wd_timer;

wire        rde = rd & io_en;
wire        wre = wr & io_en;
wire [10:0] sector_size = 11'd128 << wd_size_code;
wire [10:0] edsk_next = ((edsk_addr + 1'd1) >= edsk_size) ? 11'd0 : edsk_addr + 1'd1;
wire [19:0] hs  = (layout_r & side) ? (disk_size >> 1) : 20'd0;
wire  [7:0] dts = {disk_track[6:0], side} >> layout_r;
wire [20:0] raw_end = {1'b0, buff_a} + {10'd0, sector_size};
wire        s_readonly = (wp | !RWMODE);
wire        s_drq  = s_drq_busy[1];
wire        s_busy = s_drq_busy[0];
wire  [7:0] wdreg_status = cmd_mode == 0 ?
    {~ready, s_readonly & s_wpe, s_headloaded, s_seekerr | ~ready, s_crcerr, !disk_track, s_index, s_busy} :
    {~ready, s_readonly & s_wpe, s_wrfault,    s_seekerr | ~ready, s_crcerr, s_lostdata,  s_drq,   s_busy};
wire  [7:0] next_track  = (din[6] ? din[5] : step_direction) ? disk_track - 1'd1 : disk_track + 1'd1;
wire [10:0] next_length = data_length - 1'b1;
wire        watchdog_bark = (wd_timer == 0);

assign dout      = q;
assign drq       = s_drq;
assign busy      = s_busy;
assign intrq     = s_intrq;
assign sd_lba    = scan_active ? scan_addr[19:9] : buff_a[19:9] + sd_block;
assign prepare   = EDSK ? scan_active : img_mounted;
assign buff_addr = {buff_a[19:9], 9'd0} + byte_addr;
assign buff_read = ((addr == A_DATA) && buff_rd);

generate
    if (RWMODE) begin : g_rw_buffer
        wd1793_dpram sbuf (
            .clock(clk_sys),
            .address_a({sd_block, sd_buff_addr}),
            .data_a(sd_buff_dout),
            .wren_a(sd_buff_wr & sd_ack),
            .q_a(sd_buff_din),
            .address_b(scan_active ? {2'b00, scan_addr[8:0]} : byte_addr),
            .data_b(format ? 8'd0 : din),
            .wren_b(wre & buff_wr & (addr == A_DATA) & ~scan_active),
            .q_b(buff_dout)
        );
    end else begin : g_no_buffer
        assign buff_dout   = 8'h00;
        assign sd_buff_din = 8'h00;
    end
endgenerate

always @(posedge clk_sys) begin
    case ({var_size, size_code})
        0: buff_a <= hs + {{1'b0, dts, 4'b0000} + {dts, 3'b000} + {dts, 1'b0} + wdreg_sector - 1'd1, 7'd0};
        1: buff_a <= hs + {{dts, 4'b0000}                                      + wdreg_sector - 1'd1, 8'd0};
        2: buff_a <= hs + {{dts, 3'b000}  + dts                                + wdreg_sector - 1'd1, 9'd0};
        3: buff_a <= hs + {{dts, 2'b00}   + dts                                + wdreg_sector - 1'd1, 10'd0};
        4: buff_a <= hs + {{dts, 3'b000}  + {dts, 1'b0}                        + wdreg_sector - 1'd1, 9'd0};
        5: buff_a <= hs + {{dts, 4'b0000} + {dts, 1'b0}                        + wdreg_sector - 1'd1, 8'd0};
        default: buff_a <= edsk_offset;
    endcase
    case ({var_size, size_code})
        0: sectors_per_track <= 26;
        1: sectors_per_track <= 16;
        2: sectors_per_track <= 9;
        3: sectors_per_track <= 5;
        4: sectors_per_track <= 10;
        5: sectors_per_track <= 18;
        default: sectors_per_track <= edsk_spt;
    endcase
    case ({var_size, size_code})
        0: wd_size_code <= 0;
        1: wd_size_code <= 1;
        2: wd_size_code <= 2;
        3: wd_size_code <= 3;
        4: wd_size_code <= 2;
        5: wd_size_code <= 1;
        default: wd_size_code <= edsk_sizecode;
    endcase
end

always @* begin
    case (wd_size_code)
        0: blk_size = 0;
        1: blk_size = 0;
        2: blk_size = buff_a[8:0] ? 2'd1 : 2'd0;
        3: blk_size = buff_a[8:0] ? 2'd2 : 2'd1;
        default: blk_size = 0;
    endcase
end

always @* begin
    case (addr)
        A_STATUS: q = wdreg_status;
        A_TRACK:  q = wdreg_track;
        A_SECTOR: q = wdreg_sector;
        A_DATA:   q = (state == STATE_IDLE) ? wdreg_data : buff_rd ? (RWMODE ? buff_dout : buff_din) : read_addr[byte_addr[2:0]];
        default:  q = 8'h00;
    endcase
end

always @(posedge clk_sys) begin
    if (reset) begin
        wd_timer <= 16'd0;
    end else if (ce) begin
        if (watchdog_set) wd_timer <= 16'd4096;
        else if (wd_timer != 0) wd_timer <= wd_timer - 1'b1;
    end
end

always @(posedge clk_sys) begin
    reg [23:0] cnt;
    if (reset) begin
        cnt <= 24'd0;
        s_index <= 1'b0;
    end else if (ce) begin
        if (ready) begin
            if (cnt) cnt <= cnt - 1'b1;
            else cnt <= 24'd1718400;
        end else cnt <= 24'd0;
        s_index <= (cnt < 24'd1000);
    end
end

always @(posedge clk_sys) begin
    reg old_wr, old_rd;
    reg [1:0] cur_addr;
    reg       read_data;
    reg       write_data;
    reg       rw_type;
    integer   wait_time;
    reg [3:0] read_timer;
    reg [9:0] seektimer;
    reg [7:0] ra_sector;
    reg       multisector;
    reg       write;
    reg [5:0] ack;
    reg       sd_busy;
    reg       old_mounted;

    if (reset) begin
        old_wr <= 0;
        old_rd <= 0;
        cur_addr <= 0;
        read_data <= 0;
        write_data <= 0;
        rw_type <= 0;
        wait_time <= 0;
        read_timer <= 0;
        ra_sector <= 1;
        multisector <= 0;
        write <= 0;
        ack <= 0;
        sd_busy <= 0;
        old_mounted <= 0;
    end else begin
        if (RWMODE) begin
            old_mounted <= img_mounted;
            if (img_mounted_overide || (old_mounted && ~img_mounted)) begin
                disk_size <= img_size[19:0];
                layout_r  <= layout;
            end
        end else begin
            scan_active <= input_active;
            scan_addr   <= input_addr;
            scan_wr     <= input_wr;
            if (scan_active & ~input_active) begin
                disk_size <= input_addr + 1'd1;
                layout_r  <= layout;
            end
        end
    end

    if (reset) begin
        read_data <= 0;
        write_data <= 0;
        multisector <= 0;
        step_direction <= 0;
        if (RESET_TRACK) begin
            disk_track <= 0;
            wdreg_track <= 0;
            wdreg_sector <= 1;
        end
        wdreg_data <= 0;
        data_length <= 0;
        byte_addr <= 0;
        buff_rd <= 0;
        if (RWMODE) buff_wr <= 0;
        state <= STATE_IDLE;
        cmd_mode <= 0;
        s_wpe <= 1;
        {s_headloaded, s_seekerr, s_crcerr, s_intrq} <= 0;
        {s_wrfault, s_lostdata} <= 0;
        s_drq_busy <= 0;
        watchdog_set <= 0;
        seektimer <= 10'h3FF;
        {ack, sd_wr, sd_rd, sd_busy} <= 0;
        ra_sector <= 1;
        format <= 0;
        write <= 0;
        rw_type <= 0;
    end else if (ce) begin
        ack <= {ack[4:0], sd_ack};
        if (ack[5:4] == 2'b01) {sd_rd, sd_wr} <= 0;
        if (ack[5:4] == 2'b10) sd_busy <= 0;

        if (RWMODE && scan_active) begin
            if (scan_addr >= img_size[19:0]) scan_active <= 0;
        end

        old_wr <= wre;
        old_rd <= rde;

        if ((!old_rd && rde) || (!old_wr && wre)) cur_addr <= addr;

        if (old_rd && !rde && (cur_addr == A_STATUS)) s_intrq <= 0;
        if (old_rd && !rde && (cur_addr == A_DATA)) read_data <= 1;
        if (old_wr && !wre && (cur_addr == A_DATA)) write_data <= 1;

        if (!ready && (state != STATE_IDLE && state != STATE_ENDCOMMAND)) begin
            {ack, sd_wr, sd_rd, sd_busy} <= 0;
            if (state != STATE_WAIT) s_seekerr <= 1;
            state <= STATE_ENDCOMMAND;
        end else begin
            case (state)
                STATE_IDLE: ;

                STATE_SEARCH: begin
                    if (!ready) begin
                        s_seekerr <= 1;
                        state <= STATE_ENDCOMMAND;
                    end else begin
                        seektimer <= seektimer - 1'b1;
                        if (!seektimer) begin
                            byte_addr <= 0;
                            if (var_size) begin
                                if (~format) edsk_addr <= edsk_start;
                                if (EDSK) spt_addr <= (side ? (spt_size >> 1) : 8'd0) + disk_track;
                                state <= STATE_SEARCH_1;
                            end else begin
                                if (!wdreg_sector || (wdreg_sector > sectors_per_track) ||
                                    (disk_size == 0) || (raw_end > {1'b0, disk_size})) begin
                                    if (~format) s_seekerr <= 1;
                                    state <= STATE_ENDCOMMAND;
                                end else begin
                                    state <= rw_type ? STATE_WAIT_READ : STATE_READ;
                                end
                            end
                        end
                    end
                end

                STATE_SEARCH_1: begin
                    if (rw_type && (edsk_track == disk_track) &&
                                   (edsk_side == side) &&
                                   (format || (edsk_sector == wdreg_sector))) begin
                        state <= STATE_WAIT_READ;
                    end else if (~rw_type && (edsk_track == disk_track) &&
                                               (edsk_side == side)) begin
                        read_addr[0] <= edsk_trackf;
                        read_addr[1] <= edsk_sidef;
                        read_addr[2] <= edsk_sector;
                        read_addr[3] <= {6'd0, edsk_sizecode};
                        state <= STATE_READ;
                    end else if (edsk_next == edsk_start) begin
                        if (~format) s_seekerr <= 1;
                        state <= STATE_ENDCOMMAND;
                    end else begin
                        edsk_addr <= edsk_next;
                    end
                end

                STATE_WAIT_READ: begin
                    data_length <= sector_size;
                    byte_addr   <= buff_a[8:0];
                    blk_max     <= blk_size;
                    sd_block    <= 0;
                    state       <= RWMODE ? STATE_WAIT_READ_1 : (write ? STATE_WRITE : STATE_READ);
                end

                STATE_WAIT_READ_1: begin
                    sd_busy <= 1;
                    sd_rd   <= 1;
                    state   <= STATE_WAIT_READ_2;
                end

                STATE_WAIT_READ_2: begin
                    if (!sd_busy) begin
                        sd_block <= sd_block + 1'd1;
                        if (sd_error == 2'b01) begin
                            s_crcerr <= 1;
                            state <= STATE_ENDCOMMAND;
                        end else if (sd_error == 2'b10) begin
                            s_seekerr <= 1;
                            state <= STATE_ENDCOMMAND;
                        end else begin
                            state <= write ? STATE_WRITE : STATE_READ;
                            if (sd_block < blk_max) state <= STATE_WAIT_READ_1;
                        end
                    end
                end

                STATE_READ: begin
                    watchdog_set <= 1;
                    read_timer <= 15;
                    state <= STATE_READ_1;
                end

                STATE_READ_1: begin
                    read_timer <= read_timer - 1'b1;
                    if (!read_timer) begin
                        read_data <= 0;
                        watchdog_set <= 0;
                        s_lostdata <= 0;
                        s_drq_busy <= 2'b11;
                        state <= STATE_READ_2;
                    end
                end

                STATE_READ_2: begin
                    if (watchdog_bark || (read_data && s_drq)) begin
                        s_drq_busy <= 2'b01;
                        s_lostdata <= watchdog_bark;
                        if (next_length == 0) begin
                            if (multisector) begin
                                wdreg_sector <= wdreg_sector + 1'b1;
                                state <= STATE_SEARCH;
                            end else begin
                                state <= STATE_ENDCOMMAND;
                            end
                        end else begin
                            byte_addr <= byte_addr + 1'd1;
                            data_length <= next_length;
                            state <= STATE_READ;
                        end
                    end
                end

                STATE_WAIT_WRITE: begin
                    if (!ready) begin
                        s_wrfault <= 1;
                        state <= STATE_ENDCOMMAND;
                    end else begin
                        sd_block <= 0;
                        state <= STATE_WAIT_WRITE_1;
                    end
                end

                STATE_WAIT_WRITE_1: begin
                    sd_busy <= 1;
                    sd_wr   <= 1;
                    state   <= STATE_WAIT_WRITE_2;
                end

                STATE_WAIT_WRITE_2: begin
                    if (!sd_busy) begin
                        sd_block <= sd_block + 1'd1;
                        if (sd_block < blk_max) state <= STATE_WAIT_WRITE_1;
                        else begin
                            if (format && var_size && !edsk_next) begin
                                state <= STATE_ENDCOMMAND;
                            end else if (multisector) begin
                                edsk_addr <= edsk_next;
                                wdreg_sector <= wdreg_sector + 1'b1;
                                state <= STATE_SEARCH;
                            end else begin
                                state <= STATE_ENDCOMMAND;
                            end
                        end
                    end
                end

                STATE_WRITE: begin
                    watchdog_set <= 1;
                    read_timer <= 15;
                    state <= STATE_WRITE_1;
                end

                STATE_WRITE_1: begin
                    read_timer <= read_timer - 1'b1;
                    if (!read_timer) begin
                        write_data <= 0;
                        watchdog_set <= 0;
                        s_lostdata <= 0;
                        s_drq_busy <= 2'b11;
                        state <= STATE_WRITE_2;
                    end
                end

                STATE_WRITE_2: begin
                    if (watchdog_bark || (write_data && s_drq)) begin
                        s_drq_busy <= 2'b01;
                        s_lostdata <= watchdog_bark;
                        if (!next_length) state <= STATE_WAIT_WRITE;
                        else begin
                            byte_addr <= byte_addr + 1'd1;
                            data_length <= next_length;
                            state <= STATE_WRITE;
                        end
                    end
                end

                STATE_ABORT: begin
                    data_length <= 0;
                    {s_wrfault, s_seekerr, s_crcerr, s_lostdata} <= 0;
                    state <= STATE_ENDCOMMAND;
                end

                STATE_WAIT: begin
                    wait_time <= 4000;
                    state <= STATE_WAIT_2;
                end

                STATE_WAIT_2: begin
                    if (wait_time) wait_time <= wait_time - 1;
                    else state <= STATE_ENDCOMMAND;
                end

                STATE_ENDCOMMAND: begin
                    format  <= 0;
                    buff_rd <= 0;
                    if (RWMODE) buff_wr <= 0;
                    state <= STATE_IDLE;
                    s_drq_busy <= 2'b00;
                    seektimer <= 10'h3FF;
                    s_intrq <= 1;
                end

                default: state <= STATE_IDLE;
            endcase
        end

        if (!old_wr && wre) begin
            case (addr)
                A_COMMAND: begin
                    s_intrq <= 0;
                    if ((state == STATE_IDLE) || (din[7:4] == 4'hD)) begin
                        cmd_mode <= din[7];
                        s_wpe    <= ~din[7];
                        case (din[7:4])
                            4'h0: begin
                                s_headloaded <= din[3];
                                wdreg_track <= 0;
                                disk_track <= 0;
                                s_drq_busy <= 2'b01;
                                state <= STATE_WAIT;
                            end
                            4'h1: begin
                                disk_track <= wdreg_data;
                                s_headloaded <= din[3];
                                wdreg_track <= wdreg_data;
                                s_drq_busy <= 2'b01;
                                state <= STATE_WAIT;
                            end
                            4'h2, 4'h3, 4'h4, 4'h5, 4'h6, 4'h7: begin
                                if (din[6]) step_direction <= din[5];
                                disk_track <= next_track;
                                if (din[4]) wdreg_track <= next_track;
                                s_headloaded <= din[3];
                                s_drq_busy <= 2'b01;
                                state <= STATE_WAIT;
                            end
                            4'h8, 4'h9, 4'hA, 4'hB: begin
                                s_drq_busy <= 2'b01;
                                {s_wrfault, s_seekerr, s_crcerr, s_lostdata} <= 0;
                                {write, buff_rd} <= din[5] ? 2'b10 : 2'b01;
                                if (RWMODE) buff_wr <= din[5];
                                if (din[6]) wdreg_sector <= 1;
                                format      <= din[6];
                                multisector <= din[4];
                                rw_type     <= 1;
                                write_data  <= 0;
                                read_data   <= 0;
                                edsk_start  <= 0;
                                edsk_addr   <= 0;
                                state       <= STATE_SEARCH;
                                s_wpe       <= din[5];
                                if (s_readonly && din[5]) begin
                                    s_wrfault <= 1;
                                    state <= STATE_WAIT;
                                end
                            end
                            4'hC: begin
                                s_drq_busy <= 2'b01;
                                {s_wrfault, s_seekerr, s_crcerr, s_lostdata} <= 0;
                                {write, buff_rd} <= 0;
                                if (RWMODE) buff_wr <= 0;
                                format      <= 0;
                                multisector <= 0;
                                rw_type     <= 0;
                                read_data   <= 0;
                                edsk_start  <= edsk_next;
                                data_length <= 6;
                                read_addr[0] <= disk_track;
                                read_addr[1] <= {7'b0, side};
                                read_addr[2] <= ra_sector;
                                read_addr[3] <= {6'd0, wd_size_code};
                                read_addr[4] <= 0;
                                read_addr[5] <= 0;
                                if (ra_sector >= sectors_per_track) ra_sector <= 1;
                                else ra_sector <= ra_sector + 1'd1;
                                state <= STATE_SEARCH;
                            end
                            4'hD: begin
                                cmd_mode <= 0;
                                if (state != STATE_IDLE) state <= STATE_ABORT;
                                else {s_wrfault, s_seekerr, s_crcerr, s_lostdata, s_drq_busy} <= 0;
                            end
                            4'hF: begin
                                s_wpe <= din[5];
                                {s_wrfault, s_seekerr, s_crcerr, s_lostdata} <= 0;
                                s_drq_busy <= 2'b01;
                                if (s_readonly) s_wrfault <= 1;
                                state <= STATE_WAIT;
                            end
                            4'hE: begin
                                {s_wrfault, s_crcerr, s_lostdata} <= 0;
                                s_seekerr  <= 1;
                                s_drq_busy <= 2'b01;
                                state <= STATE_WAIT;
                            end
                            default: ;
                        endcase
                    end
                end
                A_TRACK:  if (!s_busy) wdreg_track <= din;
                A_SECTOR: if (!s_busy) {ra_sector, wdreg_sector} <= {din, din};
                A_DATA:   wdreg_data <= din;
                default: ;
            endcase
        end
    end
end

generate
    if (EDSK) begin : g_edsk
        wire [7:0] scan_data = RWMODE ? buff_dout : input_data;
        reg [53:0] edsk[1992];
        reg  [7:0] spt[166];

        reg  [7:0] spt_addr;
        always @(posedge clk_sys) begin
            {edsk_track, edsk_side, edsk_trackf, edsk_sidef, edsk_sector, edsk_sizecode, edsk_offset} <= edsk[edsk_addr];
            edsk_spt <= spt[spt_addr];
        end

        reg  [7:0] tpos;
        reg  [7:0] tsize;
        reg  [7:0] tsizes[166];
        always @(posedge clk_sys) tsize <= tsizes[tpos];

        wire[127:0] edsk_sig = "EXTENDED CPC DSK";
        wire[127:0] sig_pos  = edsk_sig >> (8'd120 - (scan_addr[7:0] << 3));

        always @(posedge clk_sys) begin
            reg old_active, old_scan_wr;
            reg [13:0] hdr_pos, bcnt;
            reg  [7:0] idStatus;
            reg  [6:0] track;
            reg        eside;
            reg  [7:0] sector;
            reg  [1:0] sizecode;
            reg  [7:0] crc1;
            reg  [7:0] crc2;
            reg  [7:0] sectors;
            reg [15:0] track_size, track_pos;
            reg [19:0] offset, offset1;
            reg  [7:0] size_lo;
            reg [10:0] secpos;
            reg  [7:0] trackf, sidef;

            old_active <= scan_active;
            if (scan_active & ~old_active) begin
                edsk_size <= 0;
                spt_size  <= 0;
                track_pos <= 0;
                var_size  <= 1;
            end

            old_scan_wr <= scan_wr;
            if (scan_wr & ~old_scan_wr & scan_active) begin
                if ((scan_addr[19:0] < 16) & (sig_pos[7:0] != scan_data)) var_size <= 0;
                if (var_size) begin
                    if (scan_addr == 48) spt_size <= scan_data;
                    else if ((scan_addr == 49) & (scan_data == 2)) spt_size <= spt_size << 1;
                    else if (scan_addr == 52) begin
                        track_size <= {scan_data, 8'd0};
                        track_pos  <= 0;
                        tpos <= 1;
                    end else if ((scan_addr > 52) & (scan_addr < 218)) begin
                        tsizes[scan_addr - 52] <= scan_data;
                        spt[scan_addr - 52] <= 0;
                    end else if ((scan_addr >= 256) && track_size) begin
                        track_pos <= track_pos + 1'd1;
                        case (track_pos)
                            0: offset  <= scan_addr + 9'd256;
                            16: track  <= scan_data[6:0];
                            17: eside  <= scan_data[0];
                            21: sectors <= scan_data;
                            22: spt[(eside ? (spt_size >> 1) : 8'd0) + track] <= sectors;
                            default: begin
                                if ((track_pos >= 24) && sectors) begin
                                    case (track_pos[2:0])
                                        0: begin
                                            trackf  <= scan_data;
                                            secpos  <= edsk_size;
                                            offset1 <= offset;
                                        end
                                        1: sidef   <= scan_data;
                                        2: sector  <= scan_data;
                                        3: sizecode <= scan_data[1:0];
                                        6: size_lo <= scan_data;
                                        7: begin
                                            if ({scan_data, size_lo}) begin
                                                edsk[secpos] <= {track, eside, trackf, sidef, sector, sizecode, offset1};
                                                edsk_size <= edsk_size + 1'd1;
                                                offset <= offset + {scan_data, size_lo};
                                            end
                                            sectors <= sectors - 1'd1;
                                        end
                                        default: ;
                                    endcase
                                end
                            end
                        endcase
                        if (track_pos >= (track_size - 1'd1)) begin
                            track_size <= {tsize, 8'd0};
                            track_pos  <= 0;
                            tpos <= tpos + 1'd1;
                        end
                    end
                end
            end
        end
    end else begin : g_no_edsk
        always @(posedge clk_sys) begin
            edsk_spt <= 8'd0;
        end
    end
endgenerate

endmodule

module wd1793_dpram #(
    parameter DATAWIDTH = 8,
    parameter ADDRWIDTH = 11
) (
    input                      clock,
    input      [ADDRWIDTH-1:0] address_a,
    input      [DATAWIDTH-1:0] data_a,
    input                      wren_a,
    output reg [DATAWIDTH-1:0] q_a,
    input      [ADDRWIDTH-1:0] address_b,
    input      [DATAWIDTH-1:0] data_b,
    input                      wren_b,
    output reg [DATAWIDTH-1:0] q_b
);

logic [DATAWIDTH-1:0] ram[0:(1<<ADDRWIDTH)-1];

always @(posedge clock) begin
    if (wren_a) begin
        ram[address_a] <= data_a;
        q_a <= data_a;
    end else begin
        q_a <= ram[address_a];
    end
end

always @(posedge clock) begin
    if (wren_b) begin
        ram[address_b] <= data_b;
        q_b <= data_b;
    end else begin
        q_b <= ram[address_b];
    end
end

endmodule
