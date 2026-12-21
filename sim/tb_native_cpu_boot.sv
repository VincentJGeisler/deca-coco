`timescale 1ns/1ps

module tb_native_cpu_boot;
    reg clk = 1'b0;
    always #10 clk = ~clk;

    reg reset_n = 1'b0;
    reg ps2_clk = 1'b1;
    reg ps2_dat = 1'b1;
    wire cas_motor;
    wire [15:0] dbg_cpu_addr;
    wire [7:0] dbg_cpu_data;
    wire dbg_booted;

    wire [16:0] vid_addr;
    wire [7:0] vid_data;
    wire coco1_mode, grmode, gime_blink, coco_hsync_n, coco_vsync_n;
    wire [3:0] hres;
    wire [1:0] cres;
    wire [2:0] lpr, sam_mode;
    wire [5:0] border_color;
    wire [95:0] palette_flat;
    wire [16:0] screen_start;
    wire [3:0] vert_fine_scrl;
    wire hven;
    wire [6:0] hor_offset, sam_offset;
    wire [7:0] vdg_pins;
    wire pixel_clock;
    wire [23:0] rgb;
    wire de, hs, vs;

    coco_native #(
        .CPU_DIV_SLOW(4),
        .CPU_DIV_FAST(4),
        .COCO3_MIF("roms/coco3.mif")
    ) dut (
        .clk(clk), .reset_n(reset_n), .coco2_select(1'b0),
        .ps2_clk(ps2_clk), .ps2_data(ps2_dat),
        .vid_addr(vid_addr), .vid_data(vid_data),
        .coco1_mode(coco1_mode), .grmode(grmode), .hres(hres), .cres(cres), .lpr(lpr),
        .border_color(border_color), .palette_flat(palette_flat),
        .screen_start(screen_start), .vert_fine_scrl(vert_fine_scrl),
        .hven(hven), .hor_offset(hor_offset),
        .sam_offset(sam_offset), .sam_mode(sam_mode), .gime_blink(gime_blink),
        .vdg_pins(vdg_pins),
        .coco_hsync_n(coco_hsync_n), .coco_vsync_n(coco_vsync_n),
        .cas_motor(cas_motor), .cas_data(1'b0),
        .fdc_enable(1'b0), .fdc_img_mounted(1'b0), .fdc_img_readonly(1'b1),
        .fdc_img_size(64'd0), .fdc_sd_ack(1'b0), .fdc_sd_error(2'b0),
        .fdc_sd_buff_addr(9'd0), .fdc_sd_buff_dout(8'h00), .fdc_sd_buff_wr(1'b0),
        .dbg_cpu_addr(dbg_cpu_addr), .dbg_cpu_data(dbg_cpu_data), .dbg_booted(dbg_booted)
    );


    reg [20:0] raster = 0;
    always @(posedge clk) raster <= raster == 839999 ? 0 : raster + 1'b1;
    assign coco_hsync_n = (raster % 1600) >= 192;
    assign coco_vsync_n = raster >= 3200;
    assign vid_addr = {screen_start[16], sam_offset, screen_start[8:0]};
    reg [7:0] shadow [0:131071];
    always @(posedge clk) if (dut.ram_we) shadow[dut.ram_addr] <= dut.bus_wdata;
    integer r,c;
    string row, all_text;
    reg [7:0] ch;
    reg [16:0] base;
    initial begin
        repeat(200) @(posedge clk); reset_n <= 1;
        #30000000;
        base = {screen_start[16],sam_offset,screen_start[8:0]};
        all_text = "";
        for(r=0;r<16;r=r+1) begin
            row="";
            for(c=0;c<32;c=c+1) begin
                ch=shadow[base+r*32+c];
                ch=(ch[5:0]<32) ? {2'b01,ch[5:0]} : {2'b00,ch[5:0]};
                row={row,ch};
            end
            $display("%s",row); all_text={all_text,row};
        end
        if(all_text.substr(0,23)!="EXTENDED COLOR BASIC 2.0") $fatal(1,"Native BASIC banner missing");
        if(shadow[base+5*32][5:0]!=6'h0f || shadow[base+5*32+1][5:0]!=6'h0b) $fatal(1,"Native BASIC OK prompt missing");
        if(!dut.cpu_firq_n) $fatal(1,"Unexpected FIRQ at idle");
        $display("NATIVE_CPU_BOOT_PASS"); $finish;
    end
endmodule
